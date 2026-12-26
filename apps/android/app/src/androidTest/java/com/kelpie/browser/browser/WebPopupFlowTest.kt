package com.kelpie.browser.browser

import android.content.ContextWrapper
import android.content.SharedPreferences
import android.view.View
import android.view.ViewGroup
import android.view.accessibility.AccessibilityNodeInfo
import android.webkit.WebView
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performTextInput
import androidx.test.platform.app.InstrumentationRegistry
import com.kelpie.browser.MainActivity
import com.kelpie.browser.handlers.BrowserManagementHandler
import com.kelpie.browser.handlers.ConsoleHandler
import com.kelpie.browser.handlers.EvaluateHandler
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.network.BrowserGatewayBinding
import com.kelpie.browser.network.Router
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class WebPopupFlowTest {
    @get:Rule
    val ui = createAndroidComposeRule<MainActivity>()

    @Test
    fun popupKeepsOpenerAndClosesAfterPostingResult() {
        val webView = ensureShownBrowserView()
        ui.runOnIdle {
            webView.loadDataWithBaseURL(
                "https://popup.test/",
                """
                <title>Original page</title>
                <button onclick="window.postMessage('open', '*')">Sign in</button>
                <script>
                window.addEventListener('message', event => {
                    if (event.data === 'open') window.child = window.open('about:blank', 'sign-in', 'width=480,height=640');
                    else document.title = event.data;
                });
                </script>
                """.trimIndent(),
                "text/html",
                "utf-8",
                null,
            )
        }
        ui.waitUntil(5000) { evaluate(webView, "document.title") == "\"Original page\"" }
        ui.waitUntil(5000) { ui.runOnIdle { webView.hasWindowFocus() } }
        evaluate(webView, "document.querySelector('button').click()")
        ui.waitUntil(5000) { ui.runOnIdle { !webView.hasWindowFocus() } }
        assertEquals("true", evaluate(webView, "!!window.child && !window.child.closed"))
        assertEquals("\"Original page\"", evaluate(webView, "document.title"))
        evaluate(webView, "window.child.eval(\"setTimeout(() => { opener.postMessage('Signed in', '*'); close(); }, 0)\")")
        ui.waitUntil(5000) { evaluate(webView, "document.title") == "\"Signed in\"" }
        ui.waitUntil(5000) { evaluate(webView, "window.child.closed") == "true" }
        ui.waitUntil(5000) { ui.runOnIdle { webView.hasWindowFocus() } }
    }

    @Test
    fun newWindowLinkOpensSelectedTabAndKeepsOpenerPage() {
        val webView = ensureShownBrowserView()
        ui.runOnIdle {
            webView.loadDataWithBaseURL(
                "https://popup.test/",
                """
                <title>Workspaces</title>
                <button onclick="window.child = window.open('about:blank')">Open</button>
                """.trimIndent(),
                "text/html",
                "utf-8",
                null,
            )
        }
        ui.waitUntil(5000) { evaluate(webView, "document.title") == "\"Workspaces\"" }
        evaluate(webView, "document.querySelector('button').click()")
        ui.waitUntil(5000) { shownBrowserView() !== webView }
        val tab = shownBrowserView()
        assertEquals("true", evaluate(webView, "!!window.child && !window.child.closed"))
        assertEquals("true", evaluate(tab, "window.opener !== null"))
        assertEquals("\"Workspaces\"", evaluate(webView, "document.title"))
        evaluate(webView, "window.child.close()")
        ui.waitUntil(5000) { shownBrowserView() === webView }
    }

    @Test
    fun popupIsExposedAndControllableThroughGatewayAndTabHandlers() =
        runBlocking {
            val testId = "popup-control-${UUID.randomUUID()}"
            val isolatedContext =
                object : ContextWrapper(ui.activity) {
                    override fun getSharedPreferences(
                        name: String,
                        mode: Int,
                    ): SharedPreferences = ui.activity.getSharedPreferences("$testId-$name", mode)
                }
            val handlerContext = HandlerContext()
            val router = Router()
            val tabStore =
                withContext(Dispatchers.Main) {
                    HistoryStore.init(isolatedContext)
                    TabStore(isolatedContext, handlerContext, BrowserState()).also { store ->
                        handlerContext.tabStore = store
                        handlerContext.webView = store.activeTab?.webView
                        EvaluateHandler(handlerContext).register(router)
                        ConsoleHandler(handlerContext).register(router)
                        BrowserManagementHandler(handlerContext, isolatedContext).register(router)
                        BrowserGatewayBinding(router, handlerContext).register()
                    }
                }
            val mainTab = requireNotNull(tabStore.activeTab)
            try {
                withContext(Dispatchers.Main) {
                    ui.activity.addContentView(
                        mainTab.webView,
                        ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
                    )
                    mainTab.webView.loadDataWithBaseURL(
                        "https://opener.test/",
                        """
                        <title>Opener Page</title>
                        <button id="login" onclick="window.child = window.open('about:blank', 'oauth', 'width=480,height=640')">Sign in</button>
                        """.trimIndent(),
                        "text/html",
                        "utf-8",
                        null,
                    )
                }
                ui.waitUntil(5000) { evaluate(mainTab.webView, "document.title") == "\"Opener Page\"" }
                evaluate(mainTab.webView, "document.getElementById('login').click()")
                ui.waitUntil(5000) { tabStore.popupEntries().size == 1 }

                val popupEntry = tabStore.popupEntries().single()
                val popupId = popupEntry.tab.id
                assertEquals(1, tabStore.tabs.value.size)
                assertEquals(mainTab.id, popupEntry.openerTabId)
                assertEquals("popup-$popupId", popupEntry.windowId)

                val (_, tabsResult) = router.handle("get-tabs", emptyMap())
                assertEquals(true, tabsResult["success"])
                assertEquals(mainTab.id, tabsResult["activeTab"])
                val listedTabs = (tabsResult["tabs"] as List<*>).map { it as Map<*, *> }
                assertEquals(2, listedTabs.size)
                val mainPayload = listedTabs.first { it["id"] == mainTab.id }
                assertEquals("main", mainPayload["windowId"])
                assertEquals(true, mainPayload["active"])
                assertFalse(mainPayload.containsKey("isPopup"))
                val popupPayload = listedTabs.first { it["id"] == popupId }
                assertEquals(true, popupPayload["isPopup"])
                assertEquals(mainTab.id, popupPayload["openerTabId"])
                assertEquals("popup-$popupId", popupPayload["windowId"])
                assertEquals(false, popupPayload["active"])

                val (_, evalResult) =
                    router.handle(
                        "evaluate",
                        mapOf(
                            "tabId" to popupId,
                            "expression" to "(document.title = 'OAuth Popup', document.title)",
                        ),
                    )
                assertEquals(true, evalResult["success"])
                assertEquals("OAuth Popup", evalResult["result"])

                val (_, gatewayList) =
                    router.handle(
                        "browser-control",
                        mapOf("version" to 1, "method" to "tabs.list", "params" to emptyMap<String, Any?>()),
                    )
                assertEquals(true, gatewayList["ok"])
                val gatewayTabs = (gatewayList["value"] as List<*>).map { it as Map<*, *> }
                assertTrue(gatewayTabs.any { it["id"] == popupId })

                val (_, consoleResult) = router.handle("get-console-messages", mapOf("tabId" to popupId))
                assertEquals(true, consoleResult["success"])

                val (_, certResult) = router.handle("get-certificate-warning", mapOf("tabId" to popupId))
                assertEquals(true, certResult["success"])
                assertEquals(false, certResult["showing"])

                val (_, cookieResult) = router.handle("get-cookies", mapOf("tabId" to popupId))
                assertEquals(true, cookieResult["success"])

                val (_, switchResult) = router.handle("switch-tab", mapOf("tabId" to popupId))
                assertEquals(true, switchResult["success"])
                assertEquals("popup-$popupId", switchResult["windowId"])
                assertNotNull(switchResult["tab"])

                val (_, closeResult) = router.handle("close-tab", mapOf("tabId" to popupId))
                assertEquals(true, closeResult["success"])
                assertEquals(popupId, closeResult["closed"])
                assertEquals("popup-$popupId", closeResult["windowId"])
                assertEquals(1, closeResult["tabCount"])
                assertTrue(tabStore.popupEntries().isEmpty())
                assertEquals(1, tabStore.tabs.value.size)

                val (_, afterClose) = router.handle("get-tabs", emptyMap())
                assertEquals(1, (afterClose["tabs"] as List<*>).size)
            } finally {
                withContext(Dispatchers.Main) {
                    (mainTab.webView.parent as? ViewGroup)?.removeView(mainTab.webView)
                    tabStore.destroyAllTabs()
                    SessionStore.clear(isolatedContext)
                }
            }
        }

    @Test
    fun popupDialogsGateOnAgentLeaseAndAutoHandler() =
        runBlocking {
            val testId = "popup-dialog-gate-${UUID.randomUUID()}"
            val isolatedContext =
                object : ContextWrapper(ui.activity) {
                    override fun getSharedPreferences(
                        name: String,
                        mode: Int,
                    ): SharedPreferences = ui.activity.getSharedPreferences("$testId-$name", mode)
                }
            val handlerContext = HandlerContext()
            val router = Router()
            val tabStore =
                withContext(Dispatchers.Main) {
                    HistoryStore.init(isolatedContext)
                    TabStore(isolatedContext, handlerContext, BrowserState()).also { store ->
                        handlerContext.tabStore = store
                        handlerContext.webView = store.activeTab?.webView
                        EvaluateHandler(handlerContext).register(router)
                        BrowserManagementHandler(handlerContext, isolatedContext).register(router)
                        BrowserGatewayBinding(router, handlerContext).register()
                    }
                }
            val mainTab = requireNotNull(tabStore.activeTab)
            try {
                withContext(Dispatchers.Main) {
                    ui.activity.addContentView(
                        mainTab.webView,
                        ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT),
                    )
                    mainTab.webView.loadDataWithBaseURL(
                        "https://dialog-opener.test/",
                        """
                        <title>Dialog Opener</title>
                        <button id="open" onclick="window.child = window.open('about:blank', 'oauth-dialog', 'width=480,height=640')">Open</button>
                        """.trimIndent(),
                        "text/html",
                        "utf-8",
                        null,
                    )
                }
                ui.waitUntil(5000) { evaluate(mainTab.webView, "document.title") == "\"Dialog Opener\"" }
                evaluate(mainTab.webView, "document.getElementById('open').click()")
                ui.waitUntil(5000) { tabStore.popupEntries().size == 1 }

                val popupEntry = tabStore.popupEntries().single()
                val popupView = popupEntry.tab.webView
                val popupId = popupEntry.tab.id
                mainTab.lastAgentActivityAtMs = null
                popupEntry.tab.lastAgentActivityAtMs = null
                handlerContext.dialogState.autoHandler = null

                // Human/unleased branch: WebChromeClient returns false so WebView shows its own native
                // dialog and nothing is queued into DialogState.
                InstrumentationRegistry.getInstrumentation().runOnMainSync {
                    popupView.evaluateJavascript("setTimeout(() => { window.humanConfirm = confirm('Human confirm?'); }, 0);", null)
                }
                ui.waitUntil(5000) { findAccessibilityNodeByText("Human confirm?") != null }
                assertNull(handlerContext.dialogState.current)
                val cancelButton = requireNotNull(findAccessibilityNodeByText("Cancel")) { "Native confirm Cancel button not shown" }
                assertTrue(cancelButton.performAction(AccessibilityNodeInfo.ACTION_CLICK))
                ui.waitUntil(5000) { evaluate(popupView, "window.humanConfirm") == "false" }
                assertNull(handlerContext.dialogState.current)

                // Agent-leased branch (via opener lease): dialog queues into DialogState and resolves via MCP handlers.
                mainTab.markAgentActivity()
                InstrumentationRegistry.getInstrumentation().runOnMainSync {
                    popupView.evaluateJavascript("setTimeout(() => { window.agentConfirm = confirm('Agent confirm?'); }, 0);", null)
                }
                ui.waitUntil(5000) { handlerContext.dialogState.current?.message == "Agent confirm?" }
                val (_, getDialog) = router.handle("get-dialog", mapOf("tabId" to popupId))
                assertEquals(true, getDialog["showing"])
                val (_, handleDialog) = router.handle("handle-dialog", mapOf("tabId" to popupId, "action" to "accept"))
                assertEquals(true, handleDialog["success"])
                ui.waitUntil(5000) { evaluate(popupView, "window.agentConfirm") == "true" }

                // Auto-handler branch without an active agent lease: resolves automatically via DialogState.
                mainTab.lastAgentActivityAtMs = null
                popupEntry.tab.lastAgentActivityAtMs = null
                handlerContext.dialogState.autoHandler = "accept"
                handlerContext.dialogState.autoPromptText = "otp-789"
                InstrumentationRegistry.getInstrumentation().runOnMainSync {
                    popupView.evaluateJavascript("setTimeout(() => { window.autoPrompt = prompt('OTP?', '000'); }, 0);", null)
                }
                ui.waitUntil(5000) { evaluate(popupView, "window.autoPrompt") == "\"otp-789\"" }
                assertNull(handlerContext.dialogState.current)

                // Page-initiated window.close() posts teardown safely off WebChromeClient.onCloseWindow.
                InstrumentationRegistry.getInstrumentation().runOnMainSync {
                    popupView.evaluateJavascript("setTimeout(() => window.close(), 0);", null)
                }
                ui.waitUntil(5000) { tabStore.popupEntries().isEmpty() }
            } finally {
                withContext(Dispatchers.Main) {
                    (mainTab.webView.parent as? ViewGroup)?.removeView(mainTab.webView)
                    tabStore.destroyAllTabs()
                    SessionStore.clear(isolatedContext)
                }
            }
        }

    private fun ensureShownBrowserView(): WebView {
        if (ui.onAllNodesWithText("Get Started").fetchSemanticsNodes().isNotEmpty()) {
            ui.onNodeWithText("Get Started").performClick()
        }
        val existing =
            ui.runOnIdle {
                val decor = ui.activity.window.decorView
                decor.browserView()
            }
        if (existing != null) return existing
        // Main's lazy Start Page keeps the initial tab without a WebView until first navigation.
        ui.onNode(hasSetTextAction()).performClick()
        ui.onNode(hasSetTextAction()).performTextInput("about:blank")
        ui.onNode(hasSetTextAction()).performImeAction()
        ui.waitUntil(5000) {
            ui.runOnIdle {
                val decor = ui.activity.window.decorView
                decor.browserView() != null
            }
        }
        return shownBrowserView()
    }

    private fun findAccessibilityNodeByText(target: String): AccessibilityNodeInfo? {
        val automation = InstrumentationRegistry.getInstrumentation().uiAutomation
        val roots =
            buildList {
                automation.rootInActiveWindow?.let(::add)
                automation.windows.forEach { window -> window.root?.let(::add) }
            }
        for (root in roots) {
            val matches = root.findAccessibilityNodeInfosByText(target)
            val match = matches.firstOrNull { it.text?.toString()?.contains(target, ignoreCase = true) == true }
            if (match != null) return match
        }
        return null
    }

    private fun shownBrowserView(): WebView {
        val decor = ui.runOnIdle { ui.activity.window.decorView }
        return ui.runOnIdle { requireNotNull(decor.browserView()) }
    }

    private fun evaluate(
        webView: WebView,
        script: String,
    ): String? {
        val complete = CountDownLatch(1)
        var result: String? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            webView.evaluateJavascript(script) {
                result = it
                complete.countDown()
            }
        }
        check(complete.await(5, TimeUnit.SECONDS)) { "WebView evaluation timed out" }
        return result
    }

    private fun View.browserView(): WebView? {
        if (this is WebView) return this
        if (this is ViewGroup) {
            for (index in 0 until childCount) getChildAt(index).browserView()?.let { return it }
        }
        return null
    }
}
