package com.kelpie.browser.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import com.kelpie.browser.browser.BrowserTab
import com.kelpie.browser.network.BrowserGatewayBinding
import kotlinx.coroutines.launch

@Composable
internal fun CompatibilitySettings(
    tab: BrowserTab,
    gateway: BrowserGatewayBinding,
) {
    val scope = rememberCoroutineScope()
    var pending by remember(tab) { mutableStateOf(false) }
    var error by remember(tab) { mutableStateOf<String?>(null) }
    val enabled = tab.compatibility.enabled

    fun change(value: Boolean?) {
        pending = true
        error = null
        scope.launch {
            try {
                val target = mapOf("tabId" to tab.id)
                val result =
                    if (value == null) {
                        gateway.legacyRequest("refresh-compatibility-mode", target)
                    } else {
                        gateway.legacyRequest("set-compatibility-mode", target + ("enabled" to value))
                    }.second
                if (result["success"] != true) {
                    error = (result["error"] as? Map<*, *>)?.get("message") as? String ?: "Could not change compatibility mode."
                }
            } finally {
                pending = false
            }
        }
    }

    SheetSectionTitle("This tab")
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text("Compatibility mode", style = MaterialTheme.typography.bodyLarge)
        Switch(
            checked = enabled,
            onCheckedChange = { change(it) },
            enabled = !pending,
            modifier = Modifier.testTag("settings.compatibility"),
        )
    }
    Text(
        when {
            pending -> "Waiting for browser details…"
            enabled -> "Using the saved browser identity. Reload the page or navigate to test it."
            else -> "Use the default browser’s user agent for this tab. First use opens that browser for local capture."
        },
        style = MaterialTheme.typography.bodySmall,
    )
    if (enabled) {
        TextButton(onClick = { change(null) }, enabled = !pending, modifier = Modifier.testTag("settings.compatibility.refresh")) {
            Text("Refresh browser identity")
        }
    }
    error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
}
