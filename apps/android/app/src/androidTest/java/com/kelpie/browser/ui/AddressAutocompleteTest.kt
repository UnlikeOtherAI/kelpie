package com.kelpie.browser.ui

import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.text.AnnotatedString
import com.kelpie.browser.MainActivity
import com.kelpie.browser.browser.HistoryStore
import org.junit.Rule
import org.junit.Test

class AddressAutocompleteTest {
    @get:Rule
    val ui = createAndroidComposeRule<MainActivity>()

    @Test
    fun firstTapReplacesTheAddressAndGoAcceptsTheHistoryCompletion() {
        val url = "https://www.example.com/"
        ui.runOnIdle { HistoryStore.record(url, "Example Domain") }
        if (ui.onAllNodesWithText("Get Started").fetchSemanticsNodes().isNotEmpty()) {
            ui.onNodeWithText("Get Started").performClick()
        }

        val address = ui.onNodeWithTag("browser.url.field")
        address.performTouchInput { click(center) }
        address.performTextInput("examp")
        address.assert(SemanticsMatcher.expectValue(SemanticsProperties.EditableText, AnnotatedString("examp")))
        address.performImeAction()
        ui.waitUntil(15_000) {
            address.fetchSemanticsNode().config[SemanticsProperties.EditableText].text == url
        }

        address.performTouchInput { click(center) }
        address.performTextInput("replacement")
        address.assert(SemanticsMatcher.expectValue(SemanticsProperties.EditableText, AnnotatedString("replacement")))
    }
}
