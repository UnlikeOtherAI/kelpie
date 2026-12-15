package com.kelpie.browser.browser

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.os.SystemClock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream

internal object AddressSync {
    private const val PERMISSIONS = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    private const val DRIVE_PROVIDER = "com.google.android.apps.docs.storage"
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var prefs: SharedPreferences
    private lateinit var resolver: ContentResolver
    private var document: Uri? = null
    private var local = TypedAddresses()
    private var downloaded = TypedAddresses()
    private var busy = false
    private var pending = false
    private var lastRefresh: Long? = null

    private val _suggestions = MutableStateFlow(TypedAddresses())
    val suggestions = _suggestions.asStateFlow()
    private val _connected = MutableStateFlow(false)
    val connected = _connected.asStateFlow()
    private val _failed = MutableStateFlow(false)
    val failed = _failed.asStateFlow()

    fun init(context: Context) {
        val storage = context.getSharedPreferences("kelpie_address_sync", Context.MODE_PRIVATE)
        scope.launch {
            if (::prefs.isInitialized && prefs === storage) return@launch
            prefs = storage
            resolver = context.contentResolver
            document = prefs.getString("document", null)?.let(Uri::parse)
            local = prefs.getString("addresses", null)?.let { runCatching { TypedAddresses.decode(it) }.getOrNull() } ?: TypedAddresses()
            downloaded = TypedAddresses()
            lastRefresh = null
            _connected.value = document != null
            _failed.value = false
            publishSuggestions()
        }
    }

    fun connect(uri: Uri) {
        if (uri.authority != DRIVE_PROVIDER ||
            runCatching { resolver.takePersistableUriPermission(uri, PERMISSIONS) }.isFailure
        ) {
            _failed.value = true
            return
        }
        if (document != uri) {
            releaseDocument()
            document = uri
            downloaded = TypedAddresses()
            prefs.edit().putString("document", uri.toString()).apply()
            publishSuggestions()
        }
        _connected.value = true
        requestSync(force = true)
    }

    fun disconnect() {
        releaseDocument()
        document = null
        prefs.edit().remove("document").apply()
        _connected.value = false
        _failed.value = false
        downloaded = TypedAddresses()
        publishSuggestions()
    }

    fun record(
        input: String,
        resolved: String,
    ) {
        if (input.isEmpty() || (resolved != input && resolved != "https://$input")) return
        val address = TypedAddresses.cloudAddress(resolved) ?: return
        local = local.mergedWith(TypedAddresses(urls = mapOf(address to System.currentTimeMillis())))
        didChangeLocal()
    }

    fun clear() {
        scope.launch {
            // A clear sent through the browser API also clears synced suggestions.
            local = TypedAddresses(clearedAt = maxOf(local.clearedAt, System.currentTimeMillis()))
            downloaded = TypedAddresses()
            didChangeLocal()
        }
    }

    fun requestSync(force: Boolean = false) {
        val uri = document ?: return
        val now = SystemClock.elapsedRealtime()
        if (!force && lastRefresh?.let { now - it < 5_000 } == true) return
        if (busy) {
            pending = pending || force
            return
        }
        val snapshot = local
        val provider = resolver
        busy = true
        lastRefresh = now
        scope.launch {
            val result =
                withContext(Dispatchers.IO) {
                    runCatching { synchronize(provider, uri, snapshot) }
                }
            busy = false
            if (uri == document && provider === resolver) {
                result.getOrNull()?.let {
                    downloaded = it
                    publishSuggestions()
                }
                _failed.value = result.isFailure
            }
            if (pending) {
                pending = false
                requestSync(force = true)
            }
        }
    }

    private fun didChangeLocal() {
        if (!::prefs.isInitialized) return
        prefs.edit().putString("addresses", local.encode()).apply()
        publishSuggestions()
        requestSync(force = true)
    }

    private fun publishSuggestions() {
        _suggestions.value = downloaded.mergedWith(local)
    }

    private fun releaseDocument() {
        document?.let { runCatching { resolver.releasePersistableUriPermission(it, PERMISSIONS) } }
    }

    private fun synchronize(
        provider: ContentResolver,
        uri: Uri,
        local: TypedAddresses,
    ): TypedAddresses {
        val data =
            requireNotNull(provider.openInputStream(uri)).use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (true) {
                    val count = input.read(buffer)
                    if (count == -1) break
                    require(output.size() + count <= TypedAddresses.MAX_BYTES)
                    output.write(buffer, 0, count)
                }
                output.toString(Charsets.UTF_8.name())
            }
        val previous = if (data.isEmpty()) TypedAddresses() else TypedAddresses.decode(data)
        val merged = previous.mergedWith(local)
        if (merged != previous || data.isEmpty()) {
            requireNotNull(provider.openOutputStream(uri, "wt")).use { it.write(merged.encode().toByteArray()) }
        }
        return merged
    }
}
