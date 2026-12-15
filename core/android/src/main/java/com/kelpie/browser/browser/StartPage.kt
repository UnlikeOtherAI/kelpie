package com.kelpie.browser.browser

/** The empty page a new tab opens on. */
object StartPage {
    /** Whether a document starting to load at this address replaces the start page. */
    fun endedBy(url: String): Boolean = url.isNotBlank() && url != "about:blank"
}
