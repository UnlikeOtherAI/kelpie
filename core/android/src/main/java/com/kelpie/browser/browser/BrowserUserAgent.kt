package com.kelpie.browser.browser

import android.content.Context
import android.content.SharedPreferences
import android.webkit.WebSettings
import com.kelpie.browser.KelpieEnvironment

internal object BrowserUserAgent {
    private const val KEY = "user_agent_override"

    private class State(
        val preferences: SharedPreferences,
        val activeOverride: String,
    )

    private val state by lazy {
        val preferences = KelpieEnvironment.app.getSharedPreferences("browser_identity", Context.MODE_PRIVATE)
        State(preferences, read(preferences))
    }

    val savedOverride: String
        get() = read(state.preferences)

    fun isValid(value: String): Boolean = value == value.trim(' ') && value.all { it in ' '..'~' }

    private fun read(preferences: SharedPreferences): String {
        val value = preferences.getString(KEY, "").orEmpty()
        return if (isValid(value)) value else ""
    }

    fun save(value: String) {
        require(isValid(value))
        state.preferences
            .edit()
            .putString(KEY, value)
            .apply()
    }

    fun applyTo(settings: WebSettings) {
        state.activeOverride.takeIf { it.isNotEmpty() }?.let { settings.userAgentString = it }
    }
}
