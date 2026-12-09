package com.kelpie.browser.browser

import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class DialogCloseTest {
    @Test
    fun onlyTheOwningTabDismissesAPendingConfirmation() {
        val state = DialogState()
        val confirmation = DialogState.PendingDialog("first", "confirm", "Continue?", null, null, null)
        state.enqueue(confirmation)

        state.dismissPending("second")
        assertSame(confirmation, state.current)
        state.dismissPending("first")
        assertNull(state.handle("accept"))
    }
}
