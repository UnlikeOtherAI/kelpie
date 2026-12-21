package com.kelpie.browser.ai

import android.app.ActivityManager
import android.content.Context
import android.net.Uri
import com.kelpie.browser.ai.openai.OpenAIRuntime
import com.kelpie.browser.nativecore.NativeCore
import com.kelpie.browser.network.errorResponse
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.DataInputStream
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Embedded CPU inference; importing a model never contacts a server.
 * Automatically unloads idle models after 5 minutes or on memory pressure / close.
 */
object LocalInference {
    private const val IDLE_UNLOAD_DELAY_MS = 5L * 60L * 1000L

    private val lifecycleScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val loadedState = AtomicBoolean(false)
    private val activeInferences = AtomicInteger(0)
    private val timerLock = Any()
    private var idleUnloadJob: Job? = null

    val isLoaded: Boolean
        get() = loadedState.get()

    suspend fun execute(
        operation: String,
        body: Map<String, Any?> = emptyMap(),
        request: InferenceRequest? = null,
    ): Map<String, Any?> =
        withContext(Dispatchers.IO) {
            if (operation == "infer") {
                activeInferences.incrementAndGet()
                cancelIdleUnload()
            } else if (operation == "load" || operation == "unload") {
                cancelIdleUnload()
            }
            val result =
                try {
                    val input = JSONObject(body).toString()
                    val raw =
                        if (request == null) {
                            NativeCore.localInference(operation, input)
                        } else {
                            NativeCore.localInferenceOwned(operation, input, request.handle)
                        }
                    AIHttpJson.parseJsonObject(raw)
                } finally {
                    if (operation == "infer") {
                        val remaining = activeInferences.decrementAndGet().coerceAtLeast(0)
                        if (remaining == 0 && loadedState.get()) scheduleIdleUnload()
                    }
                }
            when (operation) {
                "load" -> {
                    val loaded = (result["loaded"] as? Boolean) ?: (result["success"] == true)
                    loadedState.set(loaded)
                    if (loaded && activeInferences.get() == 0) scheduleIdleUnload()
                }
                "unload" -> loadedState.set(false)
                "status" -> (result["loaded"] as? Boolean)?.let(loadedState::set)
            }
            result
        }

    fun cancel() = NativeCore.cancelLocalInference()

    suspend fun load(
        context: Context,
        body: Map<String, Any?>,
    ): Map<String, Any?> {
        val path = body["model"] as? String ?: return errorResponse("MISSING_PARAM", "model is required")
        if (!File(path).isFile) return errorResponse("MODEL_NOT_FOUND", "Select an existing GGUF model file")
        val info = ActivityManager.MemoryInfo()
        (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getMemoryInfo(info)
        // Leave room for the WebView and OS as well as the GGUF evaluation buffers.
        if (File(path).length() * 3 / 2 + 256L * 1024 * 1024 > info.availMem) {
            return errorResponse("MODEL_MEMORY_LIMIT", "Use a smaller GGUF model or a LAN inference endpoint")
        }
        val result = execute("load", body)
        if (result["success"] == true) {
            OpenAIRuntime.service.clearSelection()
            OpenAIRuntime.monitor.refresh()
            AIState.backend = "native"
            AIState.activeModel = path
        }
        return result
    }

    /** Release native GGUF weights and KV cache if no inference is running. */
    suspend fun unloadIfIdle() {
        if (!loadedState.get() || activeInferences.get() > 0) return
        cancelIdleUnload()
        execute("unload")
        clearNativeUiState()
    }

    /** Cancel any in-flight local inference and release GGUF memory immediately. */
    suspend fun unloadImmediately() {
        cancelIdleUnload()
        if (!loadedState.get() && activeInferences.get() == 0) return
        cancel()
        execute("unload")
        clearNativeUiState()
    }

    private fun clearNativeUiState() {
        if (AIState.backend == "native") {
            AIState.backend = "platform"
            AIState.activeModel = null
        }
    }

    private fun scheduleIdleUnload() {
        synchronized(timerLock) {
            idleUnloadJob?.cancel()
            idleUnloadJob =
                lifecycleScope.launch {
                    delay(IDLE_UNLOAD_DELAY_MS)
                    unloadIfIdle()
                }
        }
    }

    private fun cancelIdleUnload() {
        synchronized(timerLock) {
            idleUnloadJob?.cancel()
            idleUnloadJob = null
        }
    }

    suspend fun importModel(
        context: Context,
        uri: Uri,
    ): String =
        withContext(Dispatchers.IO) {
            val directory = File(context.filesDir, "local-models").apply { mkdirs() }
            val file = File(directory, "${UUID.randomUUID()}.gguf")
            try {
                context.contentResolver.openInputStream(uri)?.use { input ->
                    file.outputStream().use { output -> input.copyTo(output) }
                } ?: error("Could not open the selected model")
                DataInputStream(file.inputStream()).use {
                    val magic = ByteArray(4)
                    it.readFully(magic)
                    require(String(magic, Charsets.US_ASCII) == "GGUF") { "Select a GGUF model file" }
                }
                file.absolutePath
            } catch (error: Exception) {
                file.delete()
                throw error
            }
        }
}
