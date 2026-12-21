package com.kelpie.browser.browser

import android.content.Context
import android.content.SharedPreferences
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
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

private fun historyNowIso8601Utc(): String = Instant.now().truncatedTo(ChronoUnit.SECONDS).toString()

data class HistoryEntry(
    val id: String = UUID.randomUUID().toString(),
    val url: String,
    val title: String,
    val timestamp: String = historyNowIso8601Utc(),
)

object HistoryStore {
    private const val PREFS_NAME = "kelpie_history"
    private const val DATA_KEY = "data"
    private const val PERSIST_DEBOUNCE_MS = 250L

    private lateinit var prefs: SharedPreferences
    private var historyFile: File? = null
    private val nativeHandle = NativeCore.historyStoreCreate()
    private val lock = Any()
    private val persistExecutor =
        Executors.newSingleThreadScheduledExecutor { runnable ->
            Thread(runnable, "kelpie-history-io").apply { isDaemon = true }
        }
    private var pendingPersist: ScheduledFuture<*>? = null

    @Volatile
    var clearGeneration: Int = 0
        private set
    private val _entries = MutableStateFlow<List<HistoryEntry>>(emptyList())
    val entries: StateFlow<List<HistoryEntry>> = _entries.asStateFlow()

    fun init(context: Context) {
        AddressSync.init(context)
        synchronized(lock) {
            prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val file = File(context.noBackupFilesDir, "history/history.json")
            historyFile = file
            val savedFromFile = runCatching { file.takeIf(File::isFile)?.readText(Charsets.UTF_8) }.getOrNull()
            val legacy = if (savedFromFile == null) prefs.getString(DATA_KEY, null) else null
            NativeCore.historyStoreLoadJson(nativeHandle, savedFromFile ?: legacy)
            refreshFromNative(save = false)
            if (legacy != null) {
                writeHistoryFile(_entries.value)
                prefs.edit().remove(DATA_KEY).apply()
            }
        }
    }

    fun record(
        url: String,
        title: String,
    ) {
        synchronized(lock) {
            NativeCore.historyStoreRecord(nativeHandle, url, title)
            refreshFromNative(save = true)
        }
    }

    fun clear() {
        synchronized(lock) {
            NativeCore.historyStoreClear(nativeHandle)
            clearGeneration += 1
            _entries.value = emptyList()
            schedulePersist(immediate = true)
        }
        AddressSync.clear()
    }

    fun updateLatestTitle(
        url: String,
        title: String,
    ) {
        val trimmedUrl = url.trim()
        val trimmedTitle = title.trim()
        if (trimmedUrl.isEmpty() || trimmedTitle.isEmpty()) return
        synchronized(lock) {
            NativeCore.historyStoreUpdateLatestTitle(nativeHandle, url, title)
            val current = _entries.value
            val index = current.indexOfLast { it.url == trimmedUrl }
            if (index >= 0) {
                if (current[index].title != trimmedTitle) {
                    val updated = current.toMutableList()
                    updated[index] = current[index].copy(title = trimmedTitle)
                    _entries.value = updated
                    schedulePersist(immediate = false)
                }
                return
            }
            refreshFromNative(save = true)
        }
    }

    fun bestUrlCompletion(query: String): String? {
        val trimmed = query.trim()
        if (trimmed.isEmpty()) {
            return null
        }
        synchronized(lock) {
            return NativeCore.historyStoreBestUrlCompletion(nativeHandle, trimmed)?.takeIf { it.isNotBlank() }
        }
    }

    fun toJSON(): List<Map<String, Any>> =
        _entries.value.asReversed().map { e ->
            mapOf("id" to e.id, "url" to e.url, "title" to e.title, "timestamp" to e.timestamp)
        }

    fun flush() {
        synchronized(lock) {
            pendingPersist?.cancel(false)
            pendingPersist = null
            writeHistoryFile(_entries.value)
        }
    }

    private fun refreshFromNative(save: Boolean) {
        val newestFirst = parseHistoryEntries(NativeCore.historyStoreToJson(nativeHandle))
        _entries.value = newestFirst.asReversed()
        if (save) {
            schedulePersist(immediate = false)
        }
    }

    private fun schedulePersist(immediate: Boolean) {
        val snapshot = _entries.value
        pendingPersist?.cancel(false)
        if (immediate) {
            pendingPersist = null
            writeHistoryFile(snapshot)
            return
        }
        pendingPersist =
            persistExecutor.schedule(
                { writeHistoryFile(snapshot) },
                PERSIST_DEBOUNCE_MS,
                TimeUnit.MILLISECONDS,
            )
    }

    private fun writeHistoryFile(entries: List<HistoryEntry>) {
        val file = historyFile ?: return
        runCatching {
            file.parentFile?.mkdirs()
            val arr = JSONArray()
            entries.forEach { e ->
                arr.put(
                    JSONObject().apply {
                        put("id", e.id)
                        put("url", e.url)
                        put("title", e.title)
                        put("timestamp", e.timestamp)
                    },
                )
            }
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(arr.toString(), Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(arr.toString(), Charsets.UTF_8)
                tmp.delete()
            }
        }
    }

    private fun parseHistoryEntries(json: String?): List<HistoryEntry> {
        if (json.isNullOrBlank()) {
            return emptyList()
        }

        val arr = JSONArray(json)
        val list = ArrayList<HistoryEntry>(arr.length())
        for (i in 0 until arr.length()) {
            val obj = arr.getJSONObject(i)
            list.add(
                HistoryEntry(
                    id = obj.getString("id"),
                    url = obj.getString("url"),
                    title = obj.getString("title"),
                    timestamp = obj.optString("timestamp", ""),
                ),
            )
        }
        return list
    }
}
