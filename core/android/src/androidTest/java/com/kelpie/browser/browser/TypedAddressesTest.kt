package com.kelpie.browser.browser

import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class TypedAddressesTest {
    @Test
    fun mergesDifferentDevicesAndKeepsTheNewestClear() {
        val first = TypedAddresses(urls = mapOf("https://example.org/first" to 10L))
        val second = TypedAddresses(urls = mapOf("https://example.org/second" to 20L))
        val merged = first.mergedWith(second)
        assertEquals(first.urls + second.urls, merged.urls)
        assertEquals(merged, TypedAddresses.decode(merged.encode()))
        val cleared = merged.mergedWith(TypedAddresses(clearedAt = 15))
        assertEquals(second.urls, cleared.urls)
        assertEquals(cleared, cleared.mergedWith(first))
    }

    @Test
    fun stripsUrlParametersAndRejectsCredentials() {
        assertEquals("https://example.org/path", TypedAddresses.cloudAddress("https://example.org/path?token=secret#anchor"))
        assertNull(TypedAddresses.cloudAddress("https://user:password@example.org/private"))
        assertNull(TypedAddresses.cloudAddress("data:text/plain,private"))
    }
}
