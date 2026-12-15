package com.kelpie.browser.ui

import android.content.Context
import android.content.Intent
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Bookmarks
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.FilterNone
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Smartphone
import androidx.compose.material.icons.filled.SwapVert
import androidx.compose.material.icons.filled.ViewInAr
import androidx.compose.material.icons.filled.WavingHand
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics

@Composable
internal fun BrowserMoreMenu(
    onDismiss: () -> Unit,
    onShowTabs: () -> Unit,
    onAddTab: () -> Unit,
    tabCount: Int,
    onShare: () -> Unit,
    onWelcome: () -> Unit,
    onSettings: () -> Unit,
    onBookmarks: () -> Unit,
    onHistory: () -> Unit,
    onNetworkInspector: () -> Unit,
    onAI: () -> Unit,
    onSnapshot3D: (() -> Unit)?,
    is3DInspectorActive: Boolean,
    showMobileViewportToggle: Boolean,
    mobileViewportPresets: List<TabletViewportPreset>,
    selectedMobileViewportPresetId: String?,
    onSelectMobileViewportPreset: (String) -> Unit,
) {
    @Composable fun item(
        label: String,
        icon: ImageVector,
        modifier: Modifier = Modifier,
        action: () -> Unit,
    ) {
        DropdownMenuItem(
            text = { Text(label) },
            leadingIcon = { Icon(icon, contentDescription = null) },
            onClick = {
                onDismiss()
                action()
            },
            modifier = modifier,
        )
    }
    item("Tabs ($tabCount)", Icons.Default.FilterNone, action = onShowTabs)
    item("New tab", Icons.Default.Add, action = onAddTab)
    item("Bookmarks", Icons.Default.Bookmarks, action = onBookmarks)
    item("Share page", Icons.Default.Share, action = onShare)
    HorizontalDivider()
    item("History", Icons.Default.History, action = onHistory)
    item("AI", Icons.Default.AutoAwesome, action = onAI)
    if (onSnapshot3D != null) {
        item(
            "3D inspector",
            Icons.Default.ViewInAr,
            modifier = Modifier.testTag("browser.snapshot-3d.menu").semantics { selected = is3DInspectorActive },
            action = onSnapshot3D,
        )
    }
    item("Network inspector", Icons.Default.SwapVert, action = onNetworkInspector)
    if (showMobileViewportToggle) {
        HorizontalDivider()
        mobileViewportPresets.forEach { preset ->
            val chosen = preset.id == selectedMobileViewportPresetId
            item(preset.menuLabel, if (chosen) Icons.Default.Check else Icons.Default.Smartphone) { onSelectMobileViewportPreset(preset.id) }
        }
    }
    HorizontalDivider()
    item("Settings", Icons.Default.Settings, action = onSettings)
    item("Show welcome screen", Icons.Default.WavingHand, action = onWelcome)
}

internal fun sharePage(
    context: Context,
    url: String,
) {
    if (url.isBlank()) return
    context.startActivity(
        Intent.createChooser(
            Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, url)
            },
            "Share page",
        ),
    )
}
