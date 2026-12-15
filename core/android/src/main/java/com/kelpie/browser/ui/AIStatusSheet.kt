package com.kelpie.browser.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.kelpie.browser.ai.AIState
import com.kelpie.browser.ai.openai.OpenAIEndpoint
import com.kelpie.browser.ai.openai.OpenAIRuntime
import kotlinx.coroutines.flow.MutableStateFlow
import java.io.File

@Composable
internal fun AIStatusSheet(onDismiss: () -> Unit) {
    // Health polling runs while the sheet is open (and while the openai backend is active).
    DisposableEffect(Unit) {
        if (OpenAIRuntime.isInitialized) OpenAIRuntime.monitor.setSheetOpen(true)
        onDispose { if (OpenAIRuntime.isInitialized) OpenAIRuntime.monitor.setSheetOpen(false) }
    }
    val revisionFlow = remember { if (OpenAIRuntime.isInitialized) OpenAIRuntime.service.revision else MutableStateFlow(0L) }
    val revision by revisionFlow.collectAsState()
    val openAIEndpoint = if (revision >= 0 && AIState.backend == AIState.OPENAI_BACKEND) OpenAIRuntime.service.activeEndpoint() else null
    val ready =
        if (openAIEndpoint != null) {
            OpenAIRuntime.service.healthPublic(openAIEndpoint.id)["state"] == "ready"
        } else if (AIState.backend == AIState.PLATFORM_BACKEND) {
            AIState.isAvailable
        } else {
            AIState.activeModel != null
        }

    Column {
        SheetHeader("Local AI", onDone = onDismiss)
        AIStatusContent(ready, openAIEndpoint)
    }
}

@Composable
private fun AIStatusContent(
    ready: Boolean,
    openAIEndpoint: OpenAIEndpoint?,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = SheetGutter),
    ) {
        SheetInfoRow("Backend", backendLabel(AIState.backend))
        SheetInfoRow("Availability", if (ready) "Available" else "Unavailable")
        val activeModel =
            openAIEndpoint?.let {
                OpenAIRuntime.service.store
                    .active()
                    ?.model ?: it.model
            }
                ?: AIState.activeModel?.let { if (AIState.backend == "native") File(it).name else it }
                ?: if (AIState.isAvailable) "Platform AI" else "None"
        SheetInfoRow("Active Model", activeModel)
        SheetInfoRow(
            "Capabilities",
            if (AIState.isAvailable || AIState.activeModel != null || openAIEndpoint != null) "text" else "None",
        )
        AIState.ollamaEndpoint?.let { endpoint ->
            SheetInfoRow("Ollama", endpoint)
        }
        openAIEndpoint?.let { SheetInfoRow("Endpoint", it.name) }
        Spacer(Modifier.size(8.dp))
        Text(
            text =
                if (ready) {
                    "AI is available from the browser shell and the HTTP API."
                } else {
                    "Import a GGUF for on-device inference, or select a reachable LAN endpoint for a larger model."
                },
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        LocalModelSection()
        OpenAIEndpointsSection()
        Spacer(Modifier.size(24.dp))
    }
}

private fun backendLabel(backend: String): String =
    when (backend) {
        AIState.OLLAMA_BACKEND -> "Ollama"
        AIState.OPENAI_BACKEND -> "OpenAI-compatible"
        "native" -> "On-device GGUF"
        else -> "Platform"
    }
