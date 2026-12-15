package com.kelpie.browser.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.kelpie.browser.browser.NetworkRequestFormat
import com.kelpie.browser.browser.TrafficEntry

/** Bodies longer than this are cut for display; Copy still takes the whole body. */
private const val BODY_PREVIEW_LIMIT = 20_000

/** Everything recorded about one request, in the order a person debugging reads it. */
@Composable
internal fun NetworkRequestDetail(
    entry: TrafficEntry,
    onBack: () -> Unit,
    onDone: () -> Unit,
) {
    Column {
        SheetHeader(
            NetworkRequestFormat.name(entry.url),
            onDone = onDone,
            navigation = {
                IconButton(onClick = onBack, modifier = Modifier.testTag("browser.network.back")) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back to requests")
                }
            },
        )
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = SheetGutter)
                .testTag("browser.network.detail"),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(entry.method, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.Bold, color = methodColor(entry.method))
                Spacer(Modifier.width(10.dp))
                Text(
                    NetworkRequestFormat.status(entry.statusCode),
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.Bold,
                    color = statusColor(entry.statusCode),
                )
            }
            CopyableBlock("Address", entry.url)

            SheetSectionTitle("General")
            DetailRow("Type", entry.contentType.ifEmpty { NetworkRequestFormat.MISSING })
            DetailRow("Size", if (entry.size > 0) NetworkRequestFormat.bytes(entry.size.toLong()) else NetworkRequestFormat.MISSING)
            DetailRow("Time", if (entry.duration > 0) NetworkRequestFormat.duration(entry.duration.toLong()) else NetworkRequestFormat.MISSING)
            DetailRow("Started", NetworkRequestFormat.startedAt(entry.startTime))
            DetailRow("Source", if (entry.initiator == "js") "Script (fetch or XHR)" else "Page")

            val query = NetworkRequestFormat.queryParameters(entry.url)
            if (query.isNotEmpty()) {
                SheetSectionTitle("Query parameters")
                query.forEach { (name, value) -> NamedValue(name, value) }
            }
            HeaderSection("Request headers", entry.requestHeaders)
            entry.requestBody?.takeIf { it.isNotEmpty() }?.let { CopyableBlock("Request body", NetworkRequestFormat.body(it), section = true) }
            HeaderSection("Response headers", entry.responseHeaders)
            entry.responseBody?.takeIf { it.isNotEmpty() }?.let { CopyableBlock("Response body", NetworkRequestFormat.body(it), section = true) }
            Spacer(Modifier.height(24.dp))
        }
    }
}

@Composable
private fun HeaderSection(
    title: String,
    headers: Map<String, String>,
) {
    SheetSectionTitle(if (headers.isEmpty()) title else "$title (${headers.size})")
    if (headers.isEmpty()) {
        Text("None recorded.", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
    } else {
        headers.entries.sortedBy { it.key.lowercase() }.forEach { NamedValue(it.key, it.value) }
    }
}

/** A name on the left and its value, selectable and wrapping, on the right. */
@Composable
private fun DetailRow(
    label: String,
    value: String,
) {
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Text(
            label,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.weight(0.38f).padding(end = 12.dp),
        )
        SelectionContainer(Modifier.weight(0.62f)) {
            Text(value, style = MaterialTheme.typography.bodyMedium)
        }
    }
}

/**
 * A header or query parameter: the name above its value. Names such as
 * `access-control-allow-credentials` do not fit a column beside the value on a phone.
 */
@Composable
private fun NamedValue(
    name: String,
    value: String,
) {
    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Text(name, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        SelectionContainer {
            Text(value.ifEmpty { NetworkRequestFormat.MISSING }, style = MaterialTheme.typography.bodyMedium)
        }
    }
}

/** A long value (address or body) in a monospaced block with a Copy control. */
@Composable
private fun CopyableBlock(
    title: String,
    text: String,
    section: Boolean = false,
) {
    val clipboard = LocalClipboardManager.current
    val shown = if (text.length > BODY_PREVIEW_LIMIT) text.take(BODY_PREVIEW_LIMIT) + "\n… (${text.length - BODY_PREVIEW_LIMIT} more characters; Copy takes all of it)" else text
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (section) {
            SheetSectionTitle(title, Modifier.weight(1f))
        } else {
            Text(
                title,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.weight(1f).padding(top = 12.dp),
            )
        }
        IconButton(onClick = { clipboard.setText(AnnotatedString(text)) }, modifier = Modifier.padding(top = if (section) 12.dp else 4.dp)) {
            Icon(
                Icons.Default.ContentCopy,
                contentDescription = "Copy ${title.lowercase()}",
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(20.dp),
            )
        }
    }
    SelectionContainer {
        Text(
            shown,
            style = MaterialTheme.typography.bodySmall,
            fontFamily = FontFamily.Monospace,
            modifier =
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(8.dp))
                    .background(MaterialTheme.colorScheme.surfaceVariant)
                    .then(if (section) Modifier.horizontalScroll(rememberScrollState()) else Modifier)
                    .padding(12.dp),
        )
    }
}
