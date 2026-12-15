package com.kelpie.browser.ui

import android.app.Activity
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.statusBars
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.core.view.WindowCompat
import com.kelpie.browser.browser.ChromePalette

/**
 * Keeps the status and navigation bar icons readable over what the browser draws behind
 * them. A host that keeps the browser clear of a system bar reports no inset for it, and
 * that bar is left as the host set it.
 */
@Composable
internal fun SystemBarIcons(
    activity: Activity,
    statusBarArea: Color,
    navigationBarArea: Color,
) {
    val density = LocalDensity.current
    val behindStatusBar = WindowInsets.statusBars.getTop(density) > 0
    val behindNavigationBar = WindowInsets.navigationBars.getBottom(density) > 0
    val darkStatusIcons = ChromePalette.foreground(statusBarArea.toArgb()) == ChromePalette.INK
    val darkNavigationIcons = ChromePalette.foreground(navigationBarArea.toArgb()) == ChromePalette.INK
    SideEffect {
        val controller = WindowCompat.getInsetsController(activity.window, activity.window.decorView)
        if (behindStatusBar) controller.isAppearanceLightStatusBars = darkStatusIcons
        if (behindNavigationBar) controller.isAppearanceLightNavigationBars = darkNavigationIcons
    }
}
