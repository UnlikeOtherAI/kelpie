package com.kelpie.browser.browser

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Date
import java.util.Locale
import java.util.TimeZone

class NetworkRequestFormatTest {
    @Test fun nameIsTheLastPathSegmentWithItsQuery() {
        assertEquals("posts", NetworkRequestFormat.name("https://api.example.com/v1/posts"))
        assertEquals("load.php?lang=en&modules=a", NetworkRequestFormat.name("https://en.wikipedia.org/w/load.php?lang=en&modules=a#top"))
        assertEquals("Kelpie", NetworkRequestFormat.name("https://en.wikipedia.org/wiki/Kelpie/"))
    }

    @Test fun nameFallsBackToTheHostForAnEmptyPath() {
        assertEquals("example.com", NetworkRequestFormat.name("https://example.com/"))
        assertEquals("example.com", NetworkRequestFormat.name("https://example.com"))
        assertEquals("example.com?q=1", NetworkRequestFormat.name("https://example.com/?q=1"))
        assertEquals("data:text/plain,hi", NetworkRequestFormat.name("data:text/plain,hi"))
    }

    @Test fun hostKeepsThePortAndDropsCredentials() {
        assertEquals("localhost:8420", NetworkRequestFormat.host("http://localhost:8420/v1/status"))
        assertEquals("example.com", NetworkRequestFormat.host("https://user:secret@example.com/path"))
        assertEquals("", NetworkRequestFormat.host("data:text/plain,hi"))
    }

    @Test fun bytesUseDecimalUnits() {
        assertEquals("0 B", NetworkRequestFormat.bytes(0))
        assertEquals("0 B", NetworkRequestFormat.bytes(-5))
        assertEquals("512 B", NetworkRequestFormat.bytes(512))
        assertEquals("1.6 kB", NetworkRequestFormat.bytes(1_600))
        assertEquals("22 kB", NetworkRequestFormat.bytes(22_400))
        assertEquals("2.4 MB", NetworkRequestFormat.bytes(2_400_000))
    }

    @Test fun durationSwitchesToSecondsAtOneSecond() {
        assertEquals("0 ms", NetworkRequestFormat.duration(-1))
        assertEquals("57 ms", NetworkRequestFormat.duration(57))
        assertEquals("1.24 s", NetworkRequestFormat.duration(1_240))
    }

    @Test fun statusNamesTheReasonAndMarksAMissingOne() {
        assertEquals("200 OK", NetworkRequestFormat.status(200))
        assertEquals("404 Not Found", NetworkRequestFormat.status(404))
        assertEquals("299", NetworkRequestFormat.status(299))
        assertEquals(NetworkRequestFormat.MISSING, NetworkRequestFormat.status(0))
    }

    @Test fun queryParametersAreDecodedInOrder() {
        assertEquals(
            listOf("q" to "kelpie horse", "lang" to "en", "flag" to ""),
            NetworkRequestFormat.queryParameters("https://example.com/search?q=kelpie+horse&lang=en&flag#results"),
        )
        assertTrue(NetworkRequestFormat.queryParameters("https://example.com/search").isEmpty())
    }

    @Test fun startedAtIsLocalClockTime() {
        val prague = TimeZone.getTimeZone("Europe/Prague")
        assertEquals("11:05:30", NetworkRequestFormat.startedAt("2026-11-09T10:05:30Z", prague))
        assertEquals("not a date", NetworkRequestFormat.startedAt("not a date", prague))
    }

    @Test fun jsonBodiesAreIndentedAndOthersKept() {
        val pretty = NetworkRequestFormat.body("{\"title\":\"kelpie\",\"ids\":[1,2]}")
        assertTrue(pretty.contains("\n"))
        assertTrue(pretty.contains("\"title\": \"kelpie\""))
        assertEquals("name=kelpie", NetworkRequestFormat.body("name=kelpie"))
        assertEquals("{broken", NetworkRequestFormat.body("{broken"))
    }

    @Test fun visitTimeShowsTheDateOnlyForEarlierDays() {
        val prague = TimeZone.getTimeZone("Europe/Prague")
        val now = Date(1_794_218_730_000L) // 2026-11-09T10:05:30Z
        val today = VisitTime.label("2026-11-09T08:15:00Z", now, prague, Locale.UK)
        val earlier = VisitTime.label("2026-11-07T08:15:00Z", now, prague, Locale.UK)
        assertEquals("09:15", today)
        assertTrue(earlier, earlier.endsWith("09:15"))
        assertTrue(earlier, earlier.contains("7 Nov 2026"))
        assertEquals("", VisitTime.label("garbage", now, prague, Locale.UK))
    }

    @Test fun anyRealDocumentEndsTheStartPage() {
        assertTrue(StartPage.endedBy("https://example.com/"))
        assertTrue(StartPage.endedBy("data:text/html,hi"))
        assertFalse(StartPage.endedBy("about:blank"))
        assertFalse(StartPage.endedBy(""))
    }
}
