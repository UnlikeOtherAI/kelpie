package com.kelpie.browser.browser

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CertificateWarningTest {
    @After
    fun tearDown() {
        CertificateTrustStore.clearAll()
    }

    @Test
    fun trustStoreScopesByPartitionHostPortAndFingerprint() {
        CertificateTrustStore.clearAll()

        assertFalse(CertificateTrustStore.isAllowed(null, "192.168.1.105", 443, "aabbcc"))
        CertificateTrustStore.allow(null, "192.168.1.105", 443, "aabbcc")

        assertTrue(CertificateTrustStore.isAllowed(null, "192.168.1.105", 443, "AABBCC"))
        assertFalse(CertificateTrustStore.isAllowed(null, "192.168.1.105", 8443, "AABBCC"))
        assertFalse(CertificateTrustStore.isAllowed(null, "192.168.1.105", 443, "DDEEFF"))
        assertFalse(CertificateTrustStore.isAllowed("work", "192.168.1.105", 443, "AABBCC"))

        CertificateTrustStore.allow("work", "Local.Host", 8443, "112233")
        assertTrue(CertificateTrustStore.isAllowed("work", "local.host", 8443, "112233"))

        CertificateTrustStore.clearPartition("work")
        assertFalse(CertificateTrustStore.isAllowed("work", "local.host", 8443, "112233"))
        assertTrue(CertificateTrustStore.isAllowed(null, "192.168.1.105", 443, "AABBCC"))
    }

    @Test
    fun warningApiShapeAndNavigationMatching() {
        val warning =
            CertificateWarning(
                url = "https://192.168.1.105/",
                host = "192.168.1.105",
                port = 443,
                reason = "untrusted_root",
                reasons = listOf("untrusted_root", "hostname_mismatch"),
                message = "Self-signed certificate",
                subject = "CN=localhost",
                issuer = "CN=localhost",
                fingerprint = "9E7971C0",
            )

        assertEquals("192.168.1.105", warning.displayHost)
        assertEquals("192.168.1.105", warning.toApiMap()["host"])
        assertTrue(warning.navigationErrorMessage().contains("kelpie_handle_certificate_warning"))
        assertTrue(warning.matchesNavigation("https://192.168.1.105/login", null))
        assertFalse(warning.matchesNavigation("https://example.com/", null))
        assertFalse(warning.matchesNavigation("https://192.168.1.105:8443/", null))

        val errorPayload = warning.warningErrorResponse()
        assertEquals(false, errorPayload["success"])
        @Suppress("UNCHECKED_CAST")
        val error = errorPayload["error"] as Map<String, Any>
        assertEquals("CERTIFICATE_WARNING", error["code"])
    }
}
