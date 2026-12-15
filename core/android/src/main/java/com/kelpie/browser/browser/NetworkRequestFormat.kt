package com.kelpie.browser.browser

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import java.net.URLDecoder
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

/**
 * How a recorded request is worded in the network inspector. The rules match the
 * other platforms so the same request reads the same everywhere. Pure, so the
 * JVM tests cover it without an Android runtime.
 */
object NetworkRequestFormat {
    /** Shown where a value was never recorded, such as the status of a page load. */
    const val MISSING = "—"

    private val prettyJson = Json { prettyPrint = true }
    private val reasons =
        mapOf(
            200 to "OK",
            201 to "Created",
            202 to "Accepted",
            204 to "No Content",
            206 to "Partial Content",
            301 to "Moved Permanently",
            302 to "Found",
            303 to "See Other",
            304 to "Not Modified",
            307 to "Temporary Redirect",
            308 to "Permanent Redirect",
            400 to "Bad Request",
            401 to "Unauthorized",
            403 to "Forbidden",
            404 to "Not Found",
            405 to "Method Not Allowed",
            408 to "Request Timeout",
            409 to "Conflict",
            410 to "Gone",
            422 to "Unprocessable Content",
            429 to "Too Many Requests",
            500 to "Internal Server Error",
            501 to "Not Implemented",
            502 to "Bad Gateway",
            503 to "Service Unavailable",
            504 to "Gateway Timeout",
        )

    /** The last path segment with its query, or the host when the path is empty. */
    fun name(url: String): String {
        val scheme = url.indexOf("://")
        if (scheme < 0) return url
        val rest = url.substring(scheme + 3)
        val pathStart = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
        if (pathStart < 0) return rest
        val host = rest.substring(0, pathStart)
        val path = rest.substring(pathStart).substringBefore('#')
        val search = if ('?' in path) "?" + path.substringAfter('?') else ""
        val last = path.substringBefore('?').trimEnd('/').substringAfterLast('/')
        return (last.ifEmpty { host }) + search
    }

    /** The host, with its port when the address names one. */
    fun host(url: String): String {
        val scheme = url.indexOf("://")
        if (scheme < 0) return ""
        val authority = url.substring(scheme + 3).takeWhile { it != '/' && it != '?' && it != '#' }
        return authority.substringAfterLast('@')
    }

    /** Decimal units: "512 B", "1.6 kB", "2.4 MB". */
    fun bytes(bytes: Long): String {
        if (bytes < 1000) return "${bytes.coerceAtLeast(0)} B"
        return if (bytes < 1_000_000) decimal(bytes / 1000.0, "kB") else decimal(bytes / 1_000_000.0, "MB")
    }

    /** "57 ms" below a second, "1.24 s" from there. */
    fun duration(milliseconds: Long): String =
        if (milliseconds < 1000) {
            "${milliseconds.coerceAtLeast(0)} ms"
        } else {
            String.format(Locale.US, "%.2f s", milliseconds / 1000.0)
        }

    /** "200 OK"; a status the page never reported is [MISSING]. */
    fun status(code: Int): String =
        when {
            code <= 0 -> MISSING
            else -> reasons[code]?.let { "$code $it" } ?: code.toString()
        }

    /** Decoded query pairs in the order the address lists them. */
    fun queryParameters(url: String): List<Pair<String, String>> {
        val query = url.substringBefore('#').substringAfter('?', "")
        if (query.isEmpty()) return emptyList()
        return query.split('&').filter { it.isNotEmpty() }.map { pair ->
            decode(pair.substringBefore('=')) to decode(pair.substringAfter('=', ""))
        }
    }

    /** The local clock time a request started at, from its ISO 8601 UTC stamp. */
    fun startedAt(
        iso8601: String,
        zone: TimeZone = TimeZone.getDefault(),
    ): String {
        val parser = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        val date = runCatching { parser.parse(iso8601.take(19)) }.getOrNull() ?: return iso8601
        return SimpleDateFormat("HH:mm:ss", Locale.US).apply { timeZone = zone }.format(date)
    }

    /** JSON is indented for reading; anything else is returned as recorded. */
    fun body(text: String): String {
        val trimmed = text.trim()
        if (!(trimmed.startsWith("{") || trimmed.startsWith("["))) return text
        return runCatching { prettyJson.encodeToString(JsonElement.serializer(), Json.parseToJsonElement(trimmed)) }.getOrDefault(text)
    }

    private fun decimal(
        value: Double,
        unit: String,
    ): String = String.format(Locale.US, if (value < 10.0) "%.1f %s" else "%.0f %s", value, unit)

    private fun decode(value: String): String = runCatching { URLDecoder.decode(value, "UTF-8") }.getOrDefault(value)
}
