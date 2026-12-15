package com.kelpie.browser.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.kelpie.browser.browser.AddressSync
import com.kelpie.browser.browser.HistoryStore
import com.kelpie.browser.nativecore.NativeCore

@Composable
fun HistoryAutocompleteField(
    currentUrl: String,
    placeholder: String,
    onNavigate: (String) -> Unit,
    modifier: Modifier = Modifier,
    shape: Shape = CircleShape,
    textStyle: TextStyle = TextStyle.Default,
    onEditingChanged: (Boolean) -> Unit = {},
    trailingIcon: @Composable (() -> Unit)? = null,
) {
    val historyEntries by HistoryStore.entries.collectAsState()
    val typedAddresses by AddressSync.suggestions.collectAsState()
    var address by remember { mutableStateOf(TextFieldValue(currentUrl)) }
    var isFocused by remember { mutableStateOf(false) }
    var selectingOnFocus by remember { mutableStateOf(false) }

    LaunchedEffect(currentUrl, isFocused) {
        if (!isFocused) {
            address = TextFieldValue(currentUrl)
        } else if (selectingOnFocus) {
            // BasicTextField places a caret after requesting focus on the first tap.
            address = address.copy(selection = TextRange(0, address.text.length))
            selectingOnFocus = false
        }
    }

    val urlText = address.text
    val canComplete =
        isFocused && urlText != currentUrl && address.composition == null && address.selection == TextRange(urlText.length)
    val completion =
        remember(urlText, historyEntries, typedAddresses, canComplete) {
            if (!canComplete) {
                null
            } else {
                val local = HistoryStore.bestUrlCompletion(urlText)
                local?.takeIf { inlineCompletionDisplay(urlText, it) != null }
                    ?: typedAddresses.urls.keys.firstOrNull { inlineCompletionDisplay(urlText, it) != null }
            }
        }
    val completionSuffix = inlineCompletionDisplay(urlText, completion)?.substring(urlText.length)

    BasicTextField(
        value = address,
        onValueChange = { change ->
            if (!selectingOnFocus || change.text != address.text) {
                selectingOnFocus = false
                address = change
            }
        },
        singleLine = true,
        textStyle = textStyle.copy(color = if (isFocused) MaterialTheme.colorScheme.onSurface else Color.Transparent),
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrect = false, imeAction = ImeAction.Go),
        keyboardActions =
            KeyboardActions(onGo = {
                val input = urlText.trim()
                val url = completion ?: NativeCore.resolveAddressInput(input)
                if (url != null) {
                    AddressSync.record(input, url)
                    onNavigate(url)
                }
            }),
        decorationBox = { inner ->
            Row(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant, shape).padding(start = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f).clipToBounds(), contentAlignment = Alignment.CenterStart) {
                    if (!isFocused) Text(if (currentUrl.isEmpty()) placeholder else domainFromUrl(currentUrl), style = textStyle, maxLines = 1)
                    if (completionSuffix != null) {
                        Text(
                            text =
                                buildAnnotatedString {
                                    withStyle(SpanStyle(color = Color.Transparent)) { append(urlText) }
                                    append(completionSuffix)
                                },
                            style = textStyle,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            softWrap = false,
                            modifier = Modifier.clearAndSetSemantics {},
                        )
                    }
                    inner()
                }
                trailingIcon?.invoke()
            }
        },
        modifier =
            modifier
                .testTag("browser.url.field")
                .onFocusChanged {
                    if (isFocused != it.isFocused) {
                        isFocused = it.isFocused
                        selectingOnFocus = isFocused
                        if (isFocused) {
                            address = TextFieldValue(currentUrl, TextRange(0, currentUrl.length))
                            AddressSync.requestSync()
                        }
                        onEditingChanged(isFocused)
                    }
                },
    )
}

private fun inlineCompletionDisplay(
    input: String,
    fullCompletion: String?,
): String? {
    if (input.isEmpty() || fullCompletion.isNullOrBlank()) {
        return null
    }

    return completionDisplayCandidates(fullCompletion = fullCompletion, input = input)
        .firstOrNull { candidate ->
            candidate.length > input.length && candidate.startsWith(input, ignoreCase = true)
        }
}

private fun completionDisplayCandidates(
    fullCompletion: String,
    input: String,
): List<String> {
    if (startsWithScheme(input)) {
        return listOf(fullCompletion)
    }

    val noScheme = stripScheme(fullCompletion)
    if (fullCompletion != noScheme && NativeCore.resolveAddressInput(noScheme) != "https://$noScheme") return emptyList()
    val noWww = stripLeadingWww(noScheme)
    return listOf(noWww, noScheme, fullCompletion).distinct()
}

private fun startsWithScheme(value: String): Boolean = value.startsWith("http://", ignoreCase = true) || value.startsWith("https://", ignoreCase = true)

private fun stripScheme(value: String): String {
    val schemeIndex = value.indexOf("://")
    return if (schemeIndex == -1) value else value.substring(schemeIndex + 3)
}

private fun stripLeadingWww(value: String): String = if (value.startsWith("www.", ignoreCase = true)) value.substring(4) else value
