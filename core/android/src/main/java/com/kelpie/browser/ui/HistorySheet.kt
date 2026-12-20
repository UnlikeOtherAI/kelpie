package com.kelpie.browser.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.kelpie.browser.browser.AddressSync
import com.kelpie.browser.browser.HistoryEntry
import com.kelpie.browser.browser.HistoryStore
import com.kelpie.browser.browser.VisitTime

@Composable
fun HistorySheet(
    onNavigate: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val entries by HistoryStore.entries.collectAsState()
    val typedAddresses by AddressSync.suggestions.collectAsState()

    Column(Modifier.fillMaxSize()) {
        SheetHeader("History", onDone = onDismiss) {
            TextButton(
                onClick = { HistoryStore.clear() },
                enabled = entries.isNotEmpty() || typedAddresses.urls.isNotEmpty(),
                modifier = Modifier.testTag("browser.history.clear"),
            ) {
                Text("Clear")
            }
        }
        if (entries.isEmpty()) {
            Text(
                "No history yet. Pages you visit appear here.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.weight(1f).padding(horizontal = SheetGutter, vertical = 24.dp),
            )
        } else {
            val reversedEntries = remember(entries) { entries.asReversed() }
            LazyColumn(Modifier.weight(1f)) {
                items(reversedEntries, key = { it.id }) { entry ->
                    HistoryRow(entry) {
                        onNavigate(entry.url)
                        onDismiss()
                    }
                    HorizontalDivider(Modifier.padding(start = SheetGutter))
                }
            }
        }
        HorizontalDivider()
        // Address sync stays at the bottom edge, as on iOS. Its button brings 12dp of
        // its own inset, so 8dp more lines its label up with the rows above.
        Box(Modifier.padding(horizontal = SheetGutter - 12.dp, vertical = 4.dp)) { AddressSyncControls() }
    }
}

@Composable
private fun HistoryRow(
    entry: HistoryEntry,
    onClick: () -> Unit,
) {
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 60.dp)
            .clickable(onClick = onClick)
            .padding(horizontal = SheetGutter, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(entry.title.ifEmpty { entry.url }, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(
                entry.url,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Text(VisitTime.label(entry.timestamp), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
    }
}
