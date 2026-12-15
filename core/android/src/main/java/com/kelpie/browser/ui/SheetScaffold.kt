package com.kelpie.browser.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

/** Horizontal inset shared by every panel's header and content. */
internal val SheetGutter = 20.dp

/**
 * The bottom panel every secondary screen uses. Its surface reaches the bottom edge of
 * the display, behind the navigation bar, while its content stays above that bar.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun KelpieSheet(
    onDismiss: () -> Unit,
    fullHeight: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    val statusBar = WindowInsets.statusBars.getTop(LocalDensity.current)
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = fullHeight),
        // No insets on the sheet's window: the dimming covers the status bar too, so no
        // bright strip is left above a dimmed page.
        windowInsets = WindowInsets(0, 0, 0, 0),
    ) {
        // A full-height panel keeps its height while its list is filtered or cleared,
        // so the header and the filter field do not move under the finger.
        Column(
            Modifier
                .shorterBy(statusBar)
                .then(if (fullHeight) Modifier.fillMaxHeight() else Modifier)
                .navigationBarsPadding(),
            content = content,
        )
    }
}

/**
 * Takes [pixels] off the tallest this content may be. The sheet anchors its bottom edge
 * to the display, so a content limit is what keeps its top edge below the status bar.
 * Padding the sheet instead pushes its bottom edge off the display by the same amount.
 */
private fun Modifier.shorterBy(pixels: Int): Modifier =
    layout { measurable, constraints ->
        val tallest = (constraints.maxHeight - pixels).coerceAtLeast(0)
        val placeable = measurable.measure(constraints.copy(minHeight = minOf(constraints.minHeight, tallest), maxHeight = tallest))
        layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    }

/** One header for every panel: the title, the panel's own actions, then Done. */
@Composable
internal fun SheetHeader(
    title: String,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
    doneTag: String = "browser.sheet.done",
    navigation: (@Composable RowScope.() -> Unit)? = null,
    actions: @Composable RowScope.() -> Unit = {},
) {
    Row(
        // A leading control brings its own touch margin, so the gutter shrinks to keep the title aligned.
        modifier.fillMaxWidth().padding(start = if (navigation == null) SheetGutter else 8.dp, end = 8.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        navigation?.invoke(this)
        Text(
            title,
            style = MaterialTheme.typography.titleLarge,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f).semantics { heading() },
        )
        actions()
        TextButton(onClick = onDone, modifier = Modifier.testTag(doneTag)) { Text("Done") }
    }
}

/** The label above a group of rows inside a panel. */
@Composable
internal fun SheetSectionTitle(
    title: String,
    modifier: Modifier = Modifier,
) {
    Text(
        title,
        style = MaterialTheme.typography.titleSmall,
        color = MaterialTheme.colorScheme.primary,
        modifier = modifier.padding(top = 20.dp, bottom = 8.dp).semantics { heading() },
    )
}

/** A fact inside a panel: its name on the left, its selectable value on the right. */
@Composable
internal fun SheetInfoRow(
    label: String,
    value: String,
) {
    Row(Modifier.fillMaxWidth().padding(vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(end = 16.dp))
        SelectionContainer(Modifier.weight(1f)) {
            Text(
                value,
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.End,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}

/** A full-width action inside a panel. Its label lines up with the text rows around it. */
@Composable
internal fun SheetAction(
    title: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    Text(
        title,
        style = MaterialTheme.typography.bodyLarge,
        color = if (enabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f),
        modifier =
            modifier
                .fillMaxWidth()
                .heightIn(min = 48.dp)
                .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
                .wrapContentHeight(Alignment.CenterVertically),
    )
}
