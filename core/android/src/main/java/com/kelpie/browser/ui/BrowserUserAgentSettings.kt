package com.kelpie.browser.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import com.kelpie.browser.browser.BrowserUserAgent

private enum class UserAgentChoice(
    val label: String,
    val value: String = "",
) {
    ENGINE("Engine default"),
    TEST("Kelpie test", "Kelpie-Test/1.0"),
    AUTOMATION("Kelpie automation", "Kelpie-Automation/1.0"),
    CUSTOM("Custom"),
}

@Composable
internal fun BrowserUserAgentSettings() {
    var saved by remember { mutableStateOf(BrowserUserAgent.savedOverride) }
    var choice by remember { mutableStateOf(UserAgentChoice.entries.firstOrNull { it.value == saved } ?: UserAgentChoice.CUSTOM) }
    var custom by remember { mutableStateOf(if (choice == UserAgentChoice.CUSTOM) saved else "") }
    var expanded by remember { mutableStateOf(false) }
    val value = if (choice == UserAgentChoice.CUSTOM) custom else choice.value
    val valid = BrowserUserAgent.isValid(value) && (choice != UserAgentChoice.CUSTOM || value.isNotEmpty())

    Box {
        TextButton(onClick = { expanded = true }) { Text("User agent: ${choice.label}") }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            UserAgentChoice.entries.forEach { option ->
                DropdownMenuItem(
                    text = { Text(option.label) },
                    onClick = {
                        choice = option
                        expanded = false
                    },
                )
            }
        }
    }

    if (choice == UserAgentChoice.CUSTOM) {
        TextField(
            value = custom,
            onValueChange = { custom = it },
            label = { Text("Custom user agent") },
            singleLine = true,
            isError = custom.isNotEmpty() && !valid,
            modifier = Modifier.fillMaxWidth(),
        )
        if (custom.isNotEmpty() && !valid) {
            Text("Use printable ASCII without leading or trailing spaces.", style = MaterialTheme.typography.bodySmall)
        }
    }

    TextButton(
        onClick = {
            BrowserUserAgent.save(value)
            saved = value
        },
        enabled = valid && value != saved,
    ) { Text("Save user agent") }
    Text("Applies to this browser profile after restarting Kelpie.", style = MaterialTheme.typography.bodySmall)
}
