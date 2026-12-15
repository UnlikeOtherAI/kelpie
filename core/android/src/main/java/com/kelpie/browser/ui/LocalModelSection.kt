package com.kelpie.browser.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import com.kelpie.browser.ai.AIState
import com.kelpie.browser.ai.LocalInference
import kotlinx.coroutines.launch
import java.io.File

@Composable
internal fun LocalModelSection() {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { context.getSharedPreferences("local-model", 0) }
    var path by remember { mutableStateOf(prefs.getString("path", null)) }
    var busy by remember { mutableStateOf(false) }
    var loading by remember { mutableStateOf(false) }
    var message by remember { mutableStateOf("Import a small instruction GGUF for offline text inference. Use a LAN endpoint below for larger models.") }

    fun load(selected: String) {
        busy = true
        loading = true
        message = "Loading on this device…"
        scope.launch {
            try {
                val result = LocalInference.load(context, mapOf("model" to selected))
                if (result["success"] == true) {
                    path = selected
                    prefs.edit().putString("path", selected).apply()
                    message = "On-device model ready"
                } else {
                    message = (result["error"] as? Map<*, *>)?.get("message") as? String ?: "Could not load model"
                }
            } finally {
                busy = false
                loading = false
            }
        }
    }
    val importer =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            if (uri != null) {
                busy = true
                message = "Importing model…"
                scope.launch {
                    try {
                        val selected = LocalInference.importModel(context, uri)
                        path = selected
                        prefs.edit().putString("path", selected).apply()
                        load(selected)
                    } catch (error: Exception) {
                        message = error.message ?: "Could not import model"
                        busy = false
                    }
                }
            }
        }
    Column {
        SheetSectionTitle("On-device model")
        Text(message, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        SheetAction("Import GGUF model", enabled = !busy) { importer.launch(arrayOf("*/*")) }
        path?.takeIf { File(it).isFile }?.let { selected ->
            SheetAction("Use imported model", enabled = !busy) { load(selected) }
        }
        if (AIState.backend == "native") {
            SheetAction("Unload on-device model", enabled = !busy) {
                busy = true
                scope.launch {
                    LocalInference.execute("unload")
                    AIState.backend = AIState.PLATFORM_BACKEND
                    AIState.activeModel = null
                    message = "On-device model unloaded"
                    busy = false
                }
            }
        }
        if (loading) SheetAction("Cancel") { LocalInference.cancel() }
    }
}
