package com.kelpie.browser.browser

import android.net.Uri
import org.json.JSONObject

internal data class TypedAddresses(
    val clearedAt: Long = 0,
    val urls: Map<String, Long> = emptyMap(),
) {
    fun mergedWith(other: TypedAddresses): TypedAddresses {
        val cutoff = maxOf(clearedAt, other.clearedAt)
        val merged =
            (urls.keys + other.urls.keys)
                .associateWith { maxOf(urls[it] ?: 0, other.urls[it] ?: 0) }
                .filter { (url, time) -> time > cutoff && cloudAddress(url) == url }
                .entries
                .sortedWith(compareByDescending<Map.Entry<String, Long>> { it.value }.thenBy { it.key })
                .take(200)
                .associate { it.toPair() }
        return TypedAddresses(cutoff, merged)
    }

    fun encode(): String =
        JSONObject()
            .put("format", FORMAT)
            .put("clearedAt", clearedAt)
            .put("urls", JSONObject(urls))
            .toString()

    companion object {
        const val FILE_NAME = "Kelpie Android Addresses.json"
        const val MAX_BYTES = 1_048_576
        private const val FORMAT = "kelpie-android-addresses-1"

        fun decode(data: String): TypedAddresses {
            val json = JSONObject(data)
            require(json.getString("format") == FORMAT)
            val urls = json.getJSONObject("urls")
            return TypedAddresses(json.getLong("clearedAt"), urls.keys().asSequence().associateWith { urls.getLong(it) })
        }

        fun cloudAddress(value: String): String? {
            if (value.toByteArray().size > 2048 || value.any { it.isWhitespace() || it.isISOControl() }) return null
            val uri = Uri.parse(value)
            if (uri.scheme?.lowercase() !in setOf("http", "https") || uri.host.isNullOrEmpty() || uri.userInfo != null) return null
            return uri
                .buildUpon()
                .clearQuery()
                .fragment(null)
                .build()
                .toString()
        }
    }
}
