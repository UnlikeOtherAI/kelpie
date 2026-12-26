package com.kelpie.browser.browser

import com.kelpie.browser.handlers.MobileTabHandler
import com.kelpie.browser.network.BrowserGatewayDispatch
import com.kelpie.browser.network.BrowserGatewayRetirement
import com.kelpie.browser.network.BrowserGatewayTabPolicy
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PopupTabControlTest {
    @Test
    fun regularAndPopupTabPayloadsFollowContract() {
        val regular =
            MobileTabHandler.formatTabInfo(
                id = "main-1",
                windowId = "main",
                url = "https://app.example/",
                title = "App",
                active = true,
                isLoading = false,
            )
        assertEquals("main-1", regular["id"])
        assertEquals("main", regular["windowId"])
        assertEquals(true, regular["active"])
        assertFalse(regular.containsKey("isPopup"))
        assertFalse(regular.containsKey("openerTabId"))
        assertFalse(regular.containsKey("partition"))

        val popupWindowId = WebPopupPresenter.popupWindowId("popup-1")
        assertEquals("popup-popup-1", popupWindowId)

        val popup =
            MobileTabHandler.formatTabInfo(
                id = "popup-1",
                windowId = popupWindowId,
                url = "https://idp.example/oauth",
                title = "Sign in",
                active = false,
                isLoading = false,
                partition = "work",
                isPopup = true,
                openerTabId = "main-1",
            )
        assertEquals("popup-1", popup["id"])
        assertEquals("popup-popup-1", popup["windowId"])
        assertEquals(false, popup["active"])
        assertEquals(true, popup["isPopup"])
        assertEquals("main-1", popup["openerTabId"])
        assertEquals("work", popup["partition"])
        assertEquals(true, popup["persistent"])

        val orphanPopup =
            MobileTabHandler.formatTabInfo(
                id = "popup-2",
                windowId = WebPopupPresenter.popupWindowId("popup-2"),
                url = "https://idp.example/",
                title = "",
                active = false,
                isLoading = true,
                isPopup = true,
                openerTabId = null,
            )
        assertEquals(true, orphanPopup["isPopup"])
        assertFalse(orphanPopup.containsKey("openerTabId"))
    }

    @Test
    fun gatewayPolicyAuthorizesPopupTabIdsForDirectSessionsAndBlocksPinnedCrossTab() {
        val controllable = setOf("main-1", "popup-1")
        assertTrue(
            BrowserGatewayTabPolicy.permits(
                request = mapOf("method" to "tab.snapshot", "tabId" to "popup-1"),
                mutates = false,
                allowActions = true,
                pinned = null,
                active = "main-1",
                existing = controllable,
            ),
        )
        assertTrue(
            BrowserGatewayTabPolicy.permits(
                request = mapOf("method" to "tab.click", "tabId" to "popup-1"),
                mutates = true,
                allowActions = true,
                pinned = null,
                active = "main-1",
                existing = controllable,
            ),
        )
        assertTrue(
            BrowserGatewayTabPolicy.permits(
                request = mapOf("method" to "kelpie_extension", "params" to mapOf("tabId" to "popup-1")),
                mutates = true,
                allowActions = true,
                pinned = null,
                active = "main-1",
                existing = controllable,
            ),
        )
        assertFalse(
            BrowserGatewayTabPolicy.permits(
                request = mapOf("method" to "tab.snapshot", "tabId" to "popup-1"),
                mutates = false,
                allowActions = false,
                pinned = "main-1",
                active = "main-1",
                existing = controllable,
            ),
        )
        assertFalse(
            BrowserGatewayTabPolicy.permits(
                request = mapOf("method" to "tab.snapshot", "tabId" to "popup-closed"),
                mutates = false,
                allowActions = true,
                pinned = null,
                active = "main-1",
                existing = controllable,
            ),
        )
    }

    @Test
    fun gatewayDispatchAndRetirementHandlePopupLifecycleCleanly() =
        runBlocking {
            val mainView = Any()
            val popupView = Any()
            val views = mutableMapOf("main-1" to mainView, "popup-1" to popupView)
            val boundary = BrowserGatewayDispatch({ "main-1" }, views::get)

            val ok =
                boundary.execute("evaluate", mapOf("tabId" to "popup-1"), null) { captured ->
                    assertTrue(captured === popupView)
                    mapOf("success" to true)
                }
            assertEquals(true, ok["success"])

            val retirement = BrowserGatewayRetirement()
            var cancelled = false
            retirement.start(popupView) { cancelled = true }
            val pending = retirement.waitForPending()
            assertTrue(pending != null)

            views.remove("popup-1")
            retirement.retireTarget(popupView)
            assertTrue(cancelled)
            pending!!.await()
            assertNull(retirement.waitForPending())

            val missing =
                boundary.execute("evaluate", mapOf("tabId" to "popup-1"), null) {
                    error("Closed popup must not dispatch")
                }
            assertEquals(false, missing["success"])
        }

    @Test
    fun popupDialogQueueingRequiresActiveAgentLeaseOrAutoHandler() {
        assertFalse(
            WebPopupPresenter.shouldQueueDialogForAgent(
                tabHasAgentLease = false,
                openerHasAgentLease = false,
                autoHandler = null,
            ),
        )
        assertTrue(
            WebPopupPresenter.shouldQueueDialogForAgent(
                tabHasAgentLease = true,
                openerHasAgentLease = false,
                autoHandler = null,
            ),
        )
        assertTrue(
            WebPopupPresenter.shouldQueueDialogForAgent(
                tabHasAgentLease = false,
                openerHasAgentLease = true,
                autoHandler = null,
            ),
        )
        assertTrue(
            WebPopupPresenter.shouldQueueDialogForAgent(
                tabHasAgentLease = false,
                openerHasAgentLease = false,
                autoHandler = "accept",
            ),
        )
        assertTrue(
            WebPopupPresenter.shouldQueueDialogForAgent(
                tabHasAgentLease = false,
                openerHasAgentLease = false,
                autoHandler = "dismiss",
            ),
        )
    }
}
