package com.kelpie.browser.handlers

import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import com.kelpie.browser.network.Router
import com.kelpie.browser.network.errorResponse
import com.kelpie.browser.network.successResponse
import java.io.ByteArrayOutputStream
import java.util.Base64
import kotlin.coroutines.resume
import kotlin.coroutines.suspendCoroutine
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

private val screenshotMainHandler = Handler(Looper.getMainLooper())

/**
 * Hard upper bound on the captured full-page height in device pixels. A tall
 * page (e.g. an infinite-scroll feed reporting 60000+ CSS pixels) would
 * otherwise allocate hundreds of MB in a single `Bitmap`, throwing
 * `OutOfMemoryError`. The page is captured up to this height and truncated past
 * it; the truncation is surfaced via the response metadata.
 */
private const val MAX_FULL_PAGE_PX = 16384

enum class ScreenshotResolution(
    val wireValue: String,
) {
    NATIVE("native"),
    VIEWPORT("viewport"),
    ;

    companion object {
        fun parse(raw: Any?): ScreenshotResolution? =
            when (raw) {
                null -> NATIVE
                is String -> entries.firstOrNull { it.wireValue == raw }
                else -> null
            }
    }
}

data class ScreenshotViewportMetrics(
    val viewportWidth: Int,
    val viewportHeight: Int,
    val devicePixelRatio: Double,
) {
    fun metadata(
        imageWidth: Int,
        imageHeight: Int,
        format: String,
        resolution: ScreenshotResolution,
    ): Map<String, Any> {
        val scaleX = if (viewportWidth > 0) imageWidth.toDouble() / viewportWidth.toDouble() else 1.0
        val scaleY = if (viewportHeight > 0) imageHeight.toDouble() / viewportHeight.toDouble() else 1.0
        return mapOf(
            "width" to imageWidth,
            "height" to imageHeight,
            "format" to format,
            "resolution" to resolution.wireValue,
            "coordinateSpace" to "viewport-css-pixels",
            "viewportWidth" to viewportWidth,
            "viewportHeight" to viewportHeight,
            "devicePixelRatio" to devicePixelRatio,
            "imageScaleX" to scaleX,
            "imageScaleY" to scaleY,
        )
    }
}

/** A full-page capture: the stitched bitmap plus the CSS height it spans. */
private class FullContentCapture(
    val bitmap: Bitmap,
    val contentHeightCss: Int,
    val truncated: Boolean,
)

class ScreenshotHandler(
    private val ctx: HandlerContext,
) {
    fun register(router: Router) {
        router.register("screenshot") { screenshot(it) }
    }

    private suspend fun screenshot(body: Map<String, Any?>): Map<String, Any?> {
        val fullPage = body["fullPage"] as? Boolean ?: false
        val format = body["format"] as? String ?: "png"
        val quality = (body["quality"] as? Int) ?: 80
        val resolution =
            ScreenshotResolution.parse(body["resolution"])
                ?: return errorResponse("INVALID_PARAMS", "resolution must be 'native' or 'viewport'")

        val payload =
            if (fullPage) {
                captureFullPagePayload(format, quality, resolution)
            } else {
                ctx.captureScreenshotPayload(format, quality, resolution)
            } ?: return errorResponse("SCREENSHOT_FAILED", "Failed to capture screenshot")
        return successResponse(payload)
    }

    /**
     * Captures the full scrollable document, not just the viewport.
     *
     * The Android System WebView is not CDP-driven, so the document is captured
     * by scrolling viewport-by-viewport and compositing each tile into a single
     * target bitmap. This bounds peak memory to the target bitmap plus one
     * viewport draw, and — unlike a single oversized `WebView.draw` — guarantees
     * off-screen content is actually painted. Resolution scaling, encoding, and
     * the response metadata block mirror the viewport path in
     * [HandlerContext.captureScreenshotPayload].
     */
    suspend fun captureFullPagePayload(
        format: String,
        quality: Int,
        resolution: ScreenshotResolution,
    ): Map<String, Any?>? {
        val wv = ctx.webView ?: return null
        val normalizedFormat = if (format == "jpeg") "jpeg" else "png"
        val viewport = ctx.viewportMetrics()
        val drawScale =
            if (resolution == ScreenshotResolution.VIEWPORT) {
                (1.0 / max(viewport.devicePixelRatio, 1.0)).toFloat()
            } else {
                1f
            }
        val capture = drawFullContent(wv, drawScale = drawScale, opaque = normalizedFormat == "jpeg") ?: return null
        val rendered = capture.bitmap

        return try {
            val stream = ByteArrayOutputStream()
            val compressFormat =
                if (normalizedFormat == "jpeg") {
                    Bitmap.CompressFormat.JPEG
                } else {
                    Bitmap.CompressFormat.PNG
                }
            rendered.compress(compressFormat, quality, stream)
            val width = rendered.width
            val height = rendered.height
            rendered.recycle()
            val baseMetadata =
                viewport.metadata(
                    imageWidth = width,
                    imageHeight = height,
                    format = normalizedFormat,
                    resolution = resolution,
                )
            val imageScaleY =
                if (capture.contentHeightCss > 0) {
                    height.toDouble() / capture.contentHeightCss.toDouble()
                } else {
                    1.0
                }
            val fullPageMetadata =
                baseMetadata +
                    mapOf(
                        "contentHeight" to capture.contentHeightCss,
                        "imageScaleY" to imageScaleY,
                        "truncated" to capture.truncated,
                    )
            mapOf("image" to Base64.getEncoder().encodeToString(stream.toByteArray())) + fullPageMetadata
        } finally {
            if (!rendered.isRecycled) {
                rendered.recycle()
            }
        }
    }

    private suspend fun drawFullContent(
        wv: WebView,
        drawScale: Float,
        opaque: Boolean,
    ): FullContentCapture? =
        suspendCoroutine { cont ->
            screenshotMainHandler.post {
                var bmp: Bitmap? = null
                val originalScrollY = wv.scrollY
                val originalScrollX = wv.scrollX
                try {
                    val density = wv.resources.displayMetrics.density
                    val width = max(wv.width, 1)
                    val viewportHeight = max(wv.height, 1)
                    val contentHeightPx = (wv.contentHeight * density).roundToInt()
                    val desiredHeight = max(contentHeightPx, viewportHeight).coerceAtLeast(1)
                    val targetWidth = max((width * drawScale).roundToInt(), 1)
                    val bytesPerPixel = if (opaque) 2L else 4L
                    val maxTargetHeight = heapBoundedCap(targetWidth, bytesPerPixel)
                    val maxSourceHeight = max((maxTargetHeight / drawScale).roundToInt(), viewportHeight)
                    val fullHeight = min(desiredHeight, min(maxSourceHeight, MAX_FULL_PAGE_PX))
                    val truncated = fullHeight < desiredHeight
                    val targetHeight = max((fullHeight * drawScale).roundToInt(), 1)

                    val config = if (opaque) Bitmap.Config.RGB_565 else Bitmap.Config.ARGB_8888
                    bmp = Bitmap.createBitmap(targetWidth, targetHeight, config)
                    val canvas = Canvas(bmp)
                    if (drawScale != 1f) {
                        canvas.scale(drawScale, drawScale)
                    }
                    stitchViewportTiles(wv, canvas, fullHeight, viewportHeight)

                    val contentHeightCss = max((fullHeight / density).roundToInt(), 1)
                    cont.resume(FullContentCapture(bmp, contentHeightCss, truncated))
                } catch (_: Throwable) {
                    bmp?.recycle()
                    cont.resume(null)
                } finally {
                    wv.scrollTo(originalScrollX, originalScrollY)
                }
            }
        }

    private fun stitchViewportTiles(
        wv: WebView,
        canvas: Canvas,
        fullHeight: Int,
        viewportHeight: Int,
    ) {
        val maxScrollY = max(fullHeight - viewportHeight, 0)
        var top = 0
        while (top < fullHeight) {
            val scrollY = min(top, maxScrollY)
            wv.scrollTo(wv.scrollX, scrollY)
            val save = canvas.save()
            canvas.translate(0f, scrollY.toFloat())
            wv.draw(canvas)
            canvas.restoreToCount(save)
            if (scrollY >= maxScrollY) break
            top += viewportHeight
        }
    }

    private fun heapBoundedCap(
        width: Int,
        bytesPerPixel: Long = 4L,
    ): Int {
        val maxHeapBytes = Runtime.getRuntime().maxMemory()
        val budgetBytes = maxHeapBytes / 4
        val bytesPerRow = max(width, 1).toLong() * bytesPerPixel
        val heapCap = (budgetBytes / bytesPerRow).toInt().coerceAtLeast(1)
        return min(heapCap, MAX_FULL_PAGE_PX)
    }
}
