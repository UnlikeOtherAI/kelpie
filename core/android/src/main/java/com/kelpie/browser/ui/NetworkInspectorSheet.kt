package com.kelpie.browser.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.kelpie.browser.browser.NetworkRequestFormat
import com.kelpie.browser.browser.NetworkTrafficStore
import com.kelpie.browser.browser.TrafficEntry

private data class NetworkFilter(
    val text: String = "",
    val method: String? = null,
    val category: String? = null,
    val initiator: String? = null,
) {
    fun matches(entry: TrafficEntry): Boolean =
        (method == null || entry.method == method) &&
            (category == null || entry.category == category) &&
            (initiator == null || entry.initiator == initiator) &&
            (text.isBlank() || entry.url.contains(text.trim(), ignoreCase = true))
}

@Composable
fun NetworkInspectorSheet(onDismiss: () -> Unit) {
    val entries by NetworkTrafficStore.entries.collectAsState()
    var filter by remember { mutableStateOf(NetworkFilter()) }
    var selectedId by remember { mutableStateOf<String?>(null) }
    val selected = entries.firstOrNull { it.id == selectedId }

    if (selected != null) {
        NetworkRequestDetail(entry = selected, onBack = { selectedId = null }, onDone = onDismiss)
        return
    }
    val filtered = remember(entries, filter) { entries.filter(filter::matches) }
    Column {
        SheetHeader("Network", onDone = onDismiss) {
            TextButton(onClick = NetworkTrafficStore::clear, enabled = entries.isNotEmpty()) { Text("Clear") }
        }
        NetworkFilterBar(filter) { filter = it }
        Text(
            networkSummary(filtered, entries.size),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = SheetGutter, vertical = 8.dp),
        )
        HorizontalDivider()
        if (filtered.isEmpty()) {
            Text(
                if (entries.isEmpty()) "No requests yet. Load a page and its requests appear here." else "No requests match these filters.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = SheetGutter, vertical = 24.dp),
            )
        } else {
            LazyColumn(Modifier.testTag("browser.network.list")) {
                items(filtered, key = { it.id }) { entry ->
                    NetworkRow(entry) {
                        selectedId = entry.id
                        NetworkTrafficStore.select(entries.indexOf(entry))
                    }
                    HorizontalDivider(Modifier.padding(start = SheetGutter))
                }
            }
        }
    }
}

private fun networkSummary(
    shown: List<TrafficEntry>,
    total: Int,
): String {
    val count = if (shown.size == total) "$total" else "${shown.size} of $total"
    val noun = if (total == 1) "request" else "requests"
    return "$count $noun · ${NetworkRequestFormat.bytes(shown.sumOf { it.size.toLong() })} transferred"
}

@Composable
private fun NetworkRow(
    entry: TrafficEntry,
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
        Text(
            entry.method,
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.Bold,
            color = methodColor(entry.method),
            maxLines = 1,
            modifier = Modifier.width(52.dp),
        )
        Column(Modifier.weight(1f)) {
            Text(NetworkRequestFormat.name(entry.url), style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(
                listOf(NetworkRequestFormat.host(entry.url), entry.category).filter { it.isNotEmpty() }.joinToString(" · "),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Column(horizontalAlignment = Alignment.End) {
            Text(
                if (entry.statusCode > 0) entry.statusCode.toString() else NetworkRequestFormat.MISSING,
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.Bold,
                color = statusColor(entry.statusCode),
            )
            Text(networkCost(entry), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
        }
    }
}

/** Time and size of a request; a value the page never reported is left out. */
private fun networkCost(entry: TrafficEntry): String =
    listOfNotNull(
        entry.duration.takeIf { it > 0 }?.let { NetworkRequestFormat.duration(it.toLong()) },
        entry.size.takeIf { it > 0 }?.let { NetworkRequestFormat.bytes(it.toLong()) },
    ).joinToString(" · ")

@Composable
private fun NetworkFilterBar(
    filter: NetworkFilter,
    onChange: (NetworkFilter) -> Unit,
) {
    OutlinedTextField(
        value = filter.text,
        onValueChange = { onChange(filter.copy(text = it)) },
        placeholder = { Text("Filter by address") },
        leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
        singleLine = true,
        modifier = Modifier.fillMaxWidth().padding(horizontal = SheetGutter).testTag("browser.network.filter"),
    )
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = SheetGutter, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        FilterMenu("Method", filter.method, listOf("GET", "POST", "PUT", "PATCH", "DELETE").map { it to it }) { onChange(filter.copy(method = it)) }
        FilterMenu(
            "Type",
            filter.category,
            listOf("HTML", "JSON", "JS", "CSS", "Image", "Font", "XML", "Other").map { it to it },
        ) { onChange(filter.copy(category = it)) }
        FilterMenu("Source", filter.initiator, listOf("browser" to "Page", "js" to "Script")) { onChange(filter.copy(initiator = it)) }
    }
}

/** A chip that names its filter, shows the chosen value and opens the choices. */
@Composable
private fun FilterMenu(
    label: String,
    selected: String?,
    options: List<Pair<String, String>>,
    onSelect: (String?) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    Box {
        FilterChip(
            selected = selected != null,
            onClick = { expanded = true },
            label = { Text(options.firstOrNull { it.first == selected }?.second ?: label) },
            trailingIcon = { Icon(Icons.Default.ArrowDropDown, contentDescription = null) },
        )
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            (listOf<Pair<String?, String>>(null to "Any ${label.lowercase()}") + options).forEach { (value, text) ->
                DropdownMenuItem(
                    text = { Text(text) },
                    onClick = {
                        onSelect(value)
                        expanded = false
                    },
                )
            }
        }
    }
}

internal fun methodColor(method: String): Color =
    when (method) {
        "GET" -> Color(0xFF2196F3)
        "POST" -> Color(0xFF4CAF50)
        "PUT", "PATCH" -> Color(0xFFFF9800)
        "DELETE" -> Color(0xFFF44336)
        "OPTIONS" -> Color(0xFF9C27B0)
        else -> Color.Gray
    }

internal fun statusColor(code: Int): Color =
    when (code) {
        in 200..299 -> Color(0xFF4CAF50)
        in 300..399 -> Color(0xFFFF9800)
        in 400..599 -> Color(0xFFF44336)
        else -> Color.Gray
    }
