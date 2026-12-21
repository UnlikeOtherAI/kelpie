package com.kelpie.browser.browser

import android.content.Context
import android.content.SharedPreferences
import com.kelpie.browser.KelpieEnvironment
import com.kelpie.browser.nativecore.NativeCore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.UUID

private fun nowIso8601Utc(): String = Instant.now().truncatedTo(ChronoUnit.SECONDS).toString()

data class TrafficEntry(
    val id: String = UUID.randomUUID().toString(),
    val method: String,
    val url: String,
    val statusCode: Int,
    val contentType: String,
    val requestHeaders: Map<String, String> = emptyMap(),
    val responseHeaders: Map<String, String> = emptyMap(),
    val requestBody: String? = null,
    val responseBody: String? = null,
    val startTime: String = nowIso8601Utc(),
    val duration: Int = 0,
    val size: Int = 0,
    val initiator: String = "browser", // "browser" or "js"
) {
    val category: String
        get() =
            when {
                contentType.contains("json") -> "JSON"
                contentType.contains("html") -> "HTML"
                contentType.contains("css") -> "CSS"
                contentType.contains("javascript") || contentType.contains("ecmascript") -> "JS"
                contentType.contains("image") -> "Image"
                contentType.contains("font") -> "Font"
                contentType.contains("xml") -> "XML"
                else -> "Other"
            }
}

private const val MAX_TRAFFIC_BODY_BYTES = 16 * 1024

internal fun boundTrafficBodyUtf8(
    body: String?,
    maxBytes: Int = MAX_TRAFFIC_BODY_BYTES,
): String? {
    if (body.isNullOrEmpty()) return null
    val utf8 = body.toByteArray(Charsets.UTF_8)
    if (utf8.size <= maxBytes) return body
    var end = maxBytes
    while (end > 0 && (utf8[end].toInt() and 0xC0) == 0x80) {
        end--
    }
    return String(utf8, 0, end, Charsets.UTF_8)
}

object NetworkTrafficStore {
    private const val PREFS_NAME = "kelpie_network_traffic"
    private const val DATA_KEY = "data"
    private const val MEMORY_TRIM_KEEP_RECENT_BODIES = 100

    private lateinit var prefs: SharedPreferences
    private lateinit var persistence: NetworkTrafficPersistence
    private val nativeHandle: Long by lazy { NativeCore.networkTrafficStoreCreate() }
    private val lock = Any()
    private val _entries = MutableStateFlow<List<TrafficEntry>>(emptyList())
    val entries: StateFlow<List<TrafficEntry>> = _entries.asStateFlow()

    private val _selectedIndex = MutableStateFlow<Int?>(null)
    val selectedIndex: StateFlow<Int?> = _selectedIndex.asStateFlow()

    val selectedEntry: TrafficEntry?
        get() {
            val idx = _selectedIndex.value ?: return null
            val list = _entries.value
            return if (idx in list.indices) list[idx] else null
        }

    internal fun init(context: Context) {
        synchronized(lock) {
            if (::persistence.isInitialized) return
            prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            persistence =
                NetworkTrafficPersistence(
                    File(context.noBackupFilesDir, "network/traffic.json"),
                    encode = { entries -> "[" + entries.joinToString(",", transform = ::trafficEntryToJson) + "]" },
                    migrated = { check(prefs.edit().remove(DATA_KEY).commit()) { "Legacy migration could not be saved" } },
                )
            val saved = persistence.load()
            val parsedSaved = saved?.let { runCatching { parseTrafficEntries(it) }.getOrNull() }
            val parsedLegacy =
                if (parsedSaved != null) {
                    null
                } else {
                    if (saved != null) persistence.preserveUnreadableFile()
                    prefs.getString(DATA_KEY, null)?.let { runCatching { parseTrafficEntries(it) }.getOrNull() }
                }
            val initialEntries = (parsedSaved ?: parsedLegacy).orEmpty().map(::normalizeEntry)
            val normalizedList = ArrayList<TrafficEntry>(initialEntries.size)
            for (item in initialEntries) {
                if (NativeCore.networkTrafficStoreAppendJson(nativeHandle, trafficEntryToJson(item))) {
                    normalizedList.add(item)
                }
            }
            val nativeCount = NativeCore.networkTrafficStoreCount(nativeHandle)
            _entries.value = if (normalizedList.size > nativeCount) normalizedList.takeLast(nativeCount) else normalizedList
            synchronizeSelection()
            if (prefs.contains(DATA_KEY) && (parsedSaved != null || parsedLegacy != null)) persistence.save(_entries.value)
        }
    }

    fun append(entry: TrafficEntry) {
        synchronized(lock) {
            ensureInitialized()
            val normalized = normalizeEntry(entry)
            if (!NativeCore.networkTrafficStoreAppendJson(nativeHandle, trafficEntryToJson(normalized))) return
            _entries.value = (_entries.value + normalized).takeLast(NativeCore.networkTrafficStoreCount(nativeHandle))
            synchronizeSelection()
            persistence.save(_entries.value)
        }
    }

    /** Release retained request/response bodies on older non-selected entries under memory pressure. */
    fun trimMemory() {
        synchronized(lock) {
            if (!::persistence.isInitialized) return
            NativeCore.networkTrafficStoreTrimOldBodies(nativeHandle, MEMORY_TRIM_KEEP_RECENT_BODIES)
            val current = _entries.value
            val keepFrom = (current.size - MEMORY_TRIM_KEEP_RECENT_BODIES).coerceAtLeast(0)
            if (keepFrom == 0) return
            val selected = _selectedIndex.value
            var changed = false
            val updated =
                current.mapIndexed { idx, item ->
                    if (idx < keepFrom && idx != selected && (item.requestBody != null || item.responseBody != null)) {
                        changed = true
                        item.copy(requestBody = null, responseBody = null)
                    } else {
                        item
                    }
                }
            if (changed) {
                _entries.value = updated
                persistence.flush()
            }
        }
    }

    private fun normalizeEntry(entry: TrafficEntry): TrafficEntry =
        entry.copy(
            id = entry.id.ifEmpty { UUID.randomUUID().toString() },
            method = entry.method.map { if (it in 'a'..'z') it.uppercaseChar() else it }.joinToString(""),
            requestHeaders = entry.requestHeaders.toMap(),
            responseHeaders = entry.responseHeaders.toMap(),
            requestBody = boundedBody(entry.requestBody),
            responseBody = boundedBody(entry.responseBody),
            startTime = entry.startTime.ifEmpty { nowIso8601Utc() },
            duration = entry.duration.coerceAtLeast(0),
            size = entry.size.coerceAtLeast(0),
        )

    internal fun boundedBody(body: String?): String? = boundTrafficBodyUtf8(body)

    fun appendDocumentNavigation(
        url: String,
        statusCode: Int,
        contentType: String,
        responseHeaders: Map<String, String> = emptyMap(),
        size: Int = 0,
    ) {
        append(
            TrafficEntry(
                method = "GET",
                url = url,
                statusCode = statusCode,
                contentType = contentType,
                responseHeaders = responseHeaders,
                size = size,
            ),
        )
    }

    fun clear() {
        synchronized(lock) {
            ensureInitialized()
            NativeCore.networkTrafficStoreClear(nativeHandle)
            _entries.value = emptyList()
            synchronizeSelection()
            persistence.save(emptyList())
            persistence.flush()
        }
    }

    fun select(index: Int) {
        synchronized(lock) {
            ensureInitialized()
            NativeCore.networkTrafficStoreSelect(nativeHandle, index)
            synchronizeSelection()
        }
    }

    fun entryToMap(entry: TrafficEntry): Map<String, Any?> =
        mapOf(
            "id" to entry.id,
            "method" to entry.method,
            "url" to entry.url,
            "statusCode" to entry.statusCode,
            "contentType" to entry.contentType,
            "category" to entry.category,
            "initiator" to entry.initiator,
            "requestHeaders" to entry.requestHeaders,
            "responseHeaders" to entry.responseHeaders,
            "requestBody" to (entry.requestBody ?: ""),
            "responseBody" to (entry.responseBody ?: ""),
            "startTime" to entry.startTime,
            "duration" to entry.duration,
            "size" to entry.size,
        )

    fun toSummaryList(
        method: String? = null,
        category: String? = null,
        statusRange: String? = null,
        urlPattern: String? = null,
    ): List<Map<String, Any?>> =
        synchronized(lock) {
            ensureInitialized()
            parseSummaryList(
                NativeCore.networkTrafficStoreToSummaryJson(
                    handle = nativeHandle,
                    method = method,
                    category = category,
                    statusRange = statusRange,
                    urlPattern = urlPattern,
                ),
            )
        }

    private fun ensureInitialized() {
        if (!::prefs.isInitialized) {
            init(KelpieEnvironment.app)
        }
    }

    fun flush() {
        synchronized(lock) { if (::persistence.isInitialized) persistence.flush() }
    }

    private fun synchronizeSelection() {
        _selectedIndex.value = NativeCore.networkTrafficStoreSelectedIndex(nativeHandle).takeIf { it >= 0 }
    }

    private fun parseTrafficEntries(json: String?): List<TrafficEntry> {
        if (json.isNullOrBlank()) {
            return emptyList()
        }

        val arr = JSONArray(json)
        val list = mutableListOf<TrafficEntry>()
        for (i in 0 until arr.length()) {
            list += arr.getJSONObject(i).toTrafficEntry()
        }
        return list
    }

    private fun parseSummaryList(json: String?): List<Map<String, Any?>> {
        if (json.isNullOrBlank()) {
            return emptyList()
        }

        val arr = JSONArray(json)
        val list = ArrayList<Map<String, Any?>>(arr.length())
        for (i in 0 until arr.length()) {
            val obj = arr.getJSONObject(i)
            list +=
                mapOf(
                    "index" to obj.optInt("index"),
                    "method" to obj.optString("method"),
                    "url" to obj.optString("url"),
                    "statusCode" to optInt(obj, "status_code", "statusCode"),
                    "contentType" to optString(obj, "content_type", "contentType"),
                    "category" to obj.optString("category"),
                    "duration" to obj.optInt("duration"),
                    "size" to obj.optInt("size"),
                )
        }
        return list
    }

    private fun JSONObject.toTrafficEntry(): TrafficEntry =
        TrafficEntry(
            id = getString("id"),
            method = optString("method", "GET"),
            url = optString("url", ""),
            statusCode = optInt(this, "status_code", "statusCode"),
            contentType = optString(this, "content_type", optString("contentType", "")),
            requestHeaders = optStringMap(this, "request_headers", "requestHeaders"),
            responseHeaders = optStringMap(this, "response_headers", "responseHeaders"),
            requestBody = optNullableString(this, "request_body", "requestBody"),
            responseBody = optNullableString(this, "response_body", "responseBody"),
            startTime = optString(this, "start_time", optString("startTime", "")),
            duration = optInt("duration"),
            size = optInt("size"),
            initiator = optString("initiator", "browser"),
        )

    private fun trafficEntryToJson(entry: TrafficEntry): String =
        JSONObject()
            .apply {
                put("id", entry.id)
                put("method", entry.method)
                put("url", entry.url)
                put("statusCode", entry.statusCode)
                put("contentType", entry.contentType)
                put("initiator", entry.initiator)
                put("requestHeaders", JSONObject(entry.requestHeaders))
                put("responseHeaders", JSONObject(entry.responseHeaders))
                put("requestBody", entry.requestBody ?: "")
                put("responseBody", entry.responseBody ?: "")
                put("startTime", entry.startTime)
                put("duration", entry.duration)
                put("size", entry.size)
            }.toString()

    private fun optInt(
        obj: JSONObject,
        snakeCase: String,
        camelCase: String,
    ): Int = if (obj.has(snakeCase)) obj.optInt(snakeCase) else obj.optInt(camelCase)

    private fun optString(
        obj: JSONObject,
        key: String,
        fallback: String,
    ): String = if (obj.has(key)) obj.optString(key, fallback) else fallback

    private fun optStringMap(
        obj: JSONObject,
        snakeCase: String,
        camelCase: String,
    ): Map<String, String> {
        val source =
            when {
                obj.has(snakeCase) -> obj.optJSONObject(snakeCase)
                else -> obj.optJSONObject(camelCase)
            } ?: return emptyMap()

        val values = LinkedHashMap<String, String>(source.length())
        for (key in source.keys()) {
            values[key] = source.optString(key, "")
        }
        return values
    }

    private fun optNullableString(
        obj: JSONObject,
        snakeCase: String,
        camelCase: String,
    ): String? {
        val key =
            when {
                obj.has(snakeCase) -> snakeCase
                obj.has(camelCase) -> camelCase
                else -> return null
            }
        return obj.optString(key).takeIf { it.isNotEmpty() }
    }
}
