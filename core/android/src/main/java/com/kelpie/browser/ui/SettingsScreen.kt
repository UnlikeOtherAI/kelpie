package com.kelpie.browser.ui

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.kelpie.browser.FeatureFlags
import com.kelpie.browser.ai.AIState
import com.kelpie.browser.device.DeviceInfo
import kotlinx.coroutines.delay

/** How often the open Settings panel re-reads the local server and discovery state. */
private const val STATUS_REFRESH_MS = 1_000L

@Composable
fun SettingsScreen(
    deviceInfo: DeviceInfo,
    isServerRunning: () -> Boolean,
    isMDNSAdvertising: () -> Boolean,
    onShowWelcome: () -> Unit,
    onDone: () -> Unit,
    onNavigate: (String) -> Unit = {},
    onShowPairedClients: () -> Unit = {},
    tabSettings: @Composable () -> Unit = {},
) {
    val context = LocalContext.current
    var enable3DInspector by remember { mutableStateOf(FeatureFlags.is3DInspectorEnabled(context)) }
    var showHfTokenDialog by remember { mutableStateOf(false) }
    var hfToken by remember { mutableStateOf(AIState.huggingFaceToken) }
    // The server and the advertiser start after the first frame and can stop later,
    // so their state is read while the panel is open instead of once at launch.
    val serverRunning by produceState(isServerRunning()) {
        while (true) {
            value = isServerRunning()
            delay(STATUS_REFRESH_MS)
        }
    }
    val advertising by produceState(isMDNSAdvertising()) {
        while (true) {
            value = isMDNSAdvertising()
            delay(STATUS_REFRESH_MS)
        }
    }

    Column {
        SheetHeader("Settings", onDone = onDone)
        Column(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = SheetGutter),
        ) {
            SheetSectionTitle("Nessie")
            com.kelpie.browser.connect
                .ConnectControls()

            SheetSectionTitle("Browser identity")
            BrowserUserAgentSettings()
            tabSettings()

            SheetSectionTitle("Device")
            SheetInfoRow("Name", deviceInfo.name)
            SheetInfoRow("Model", deviceInfo.model)
            SheetInfoRow("ID", deviceInfo.id)
            SheetInfoRow("Platform", "Android")
            SheetInfoRow("Resolution", "${deviceInfo.width} x ${deviceInfo.height}")

            SheetSectionTitle("Network")
            SheetInfoRow("IP Address", deviceInfo.ip)
            SheetInfoRow("Port", deviceInfo.port.toString())
            SheetInfoRow("HTTP Server", if (serverRunning) "Running" else "Stopped")
            SheetInfoRow("mDNS", if (advertising) "Advertising" else "Stopped")
            SheetAction("Paired Clients", onClick = onShowPairedClients)

            SheetSectionTitle("Connect")
            SheetInfoRow("Address", "http://${deviceInfo.ip}:${deviceInfo.port}")

            HuggingFaceSection(
                hasToken = hfToken.isNotEmpty(),
                onSetApiKey = { showHfTokenDialog = true },
                onOpenTokensPage = {
                    onNavigate("https://huggingface.co/settings/tokens")
                },
            )

            SheetSectionTitle("Experimental")
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("3D DOM Inspector", style = MaterialTheme.typography.bodyLarge)
                Switch(
                    checked = enable3DInspector,
                    onCheckedChange = {
                        enable3DInspector = it
                        FeatureFlags.set3DInspectorEnabled(context, it)
                    },
                )
            }

            SheetSectionTitle("Help")
            SheetAction("Show Welcome Screen", onClick = onShowWelcome)
            SheetAction("Open Kelpie Website") {
                openHelpURL(context, "https://unlikeotherai.github.io/kelpie")
            }
            SheetAction("Open GitHub Repository") {
                openHelpURL(context, "https://github.com/UnlikeOtherAI/kelpie")
            }
            SheetAction("Open UnlikeOtherAI") {
                openHelpURL(context, "https://unlikeotherai.com")
            }
            SheetAction("Privacy Policy") {
                openHelpURL(context, "https://unlikeotherai.github.io/kelpie/privacy/")
            }

            SheetSectionTitle("App")
            SheetInfoRow("Version", deviceInfo.version)
            SheetInfoRow("Build", deviceInfo.build)
            Spacer(Modifier.height(24.dp))
        }
    }

    if (showHfTokenDialog) {
        HuggingFaceTokenDialog(
            currentToken = hfToken,
            onDismiss = { showHfTokenDialog = false },
            onSave = { newToken ->
                AIState.huggingFaceToken = newToken
                hfToken = newToken
                showHfTokenDialog = false
            },
        )
    }
}

@Composable
private fun HuggingFaceSection(
    hasToken: Boolean,
    onSetApiKey: () -> Unit,
    onOpenTokensPage: () -> Unit,
) {
    SheetSectionTitle("HuggingFace")
    SheetInfoRow("API Key", if (hasToken) "Set" else "Not set")
    SheetAction("Set API Key", onClick = onSetApiKey)
    SheetAction("Open HuggingFace Tokens Page", onClick = onOpenTokensPage)
}

@Composable
private fun HuggingFaceTokenDialog(
    currentToken: String,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
) {
    var tokenInput by remember { mutableStateOf(currentToken) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("HuggingFace API Key") },
        text = {
            TextField(
                value = tokenInput,
                onValueChange = { tokenInput = it },
                label = { Text("API Key") },
                visualTransformation = PasswordVisualTransformation(),
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            TextButton(onClick = { onSave(tokenInput.trim()) }) {
                Text("Save")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

internal fun openHelpURL(
    context: android.content.Context,
    value: String,
) {
    val intent =
        Intent(Intent.ACTION_VIEW, Uri.parse(value)).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
    context.startActivity(intent)
}
