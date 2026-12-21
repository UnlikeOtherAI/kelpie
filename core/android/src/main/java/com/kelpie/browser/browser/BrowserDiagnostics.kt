package com.kelpie.browser.browser

import org.json.JSONObject

internal data class DocumentResponse(
    val url: String,
    val status: Int,
    val mimeType: String?,
)

class BrowserDiagnostics {
    private val console = ArrayDeque<Map<String, Any?>>()
    private val network = ArrayDeque<Map<String, Any?>>()

    internal var documentResponse: DocumentResponse? = null

    @Volatile
    internal var navigationError: String? = null

    @Synchronized
    fun recordConsole(message: Map<String, Any?>) {
        console.addLast(message)
        if (console.size > MAX_CONSOLE_ENTRIES) console.removeFirst()
    }

    @Synchronized
    fun snapshotConsole(): List<Map<String, Any?>> = console.toList()

    @Synchronized
    fun clearConsole(): Int = console.size.also { console.clear() }

    fun recordNetwork(event: JSONObject) {
        recordNetworkEntry(
            mapOf(
                "type" to event.optString("type"),
                "url" to event.optString("url"),
                "started" to event.optDouble("started"),
                "statusCode" to event.optInt("statusCode"),
                "statusText" to event.optString("statusText"),
                "method" to event.optString("method"),
                "mimeType" to event.optString("contentType"),
                "duration" to event.optInt("duration"),
                "failure" to if (event.isNull("failure")) null else event.optString("failure"),
            ),
        )
    }

    @Synchronized
    internal fun recordNetworkEntry(entry: Map<String, Any?>) {
        network.addLast(entry)
        if (network.size > MAX_NETWORK_ENTRIES) network.removeFirst()
    }

    @Synchronized
    fun snapshotNetwork(): List<Map<String, Any?>> = network.toList()

    @Synchronized
    fun trimMemory() {
        while (console.size > TRIM_CONSOLE_ENTRIES) console.removeFirst()
        while (network.size > TRIM_NETWORK_ENTRIES) network.removeFirst()
    }

    @Synchronized
    fun clearAll() {
        console.clear()
        network.clear()
        documentResponse = null
        navigationError = null
    }

    companion object {
        private const val MAX_CONSOLE_ENTRIES = 1000
        private const val MAX_NETWORK_ENTRIES = 500
        private const val TRIM_CONSOLE_ENTRIES = 200
        private const val TRIM_NETWORK_ENTRIES = 100
    }
}
