package com.kelpie.browser.browser

import java.text.DateFormat
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** When a page was visited, short enough for a list row. */
object VisitTime {
    /** The clock time for a visit today, the date and time for an earlier one. */
    fun label(
        iso8601: String,
        now: Date = Date(),
        zone: TimeZone = TimeZone.getDefault(),
        locale: Locale = Locale.getDefault(),
    ): String {
        val parser = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }
        val visited = runCatching { parser.parse(iso8601.take(19)) }.getOrNull() ?: return ""
        val time = DateFormat.getTimeInstance(DateFormat.SHORT, locale).apply { timeZone = zone }.format(visited)
        if (sameDay(visited, now, zone)) return time
        val date = DateFormat.getDateInstance(DateFormat.MEDIUM, locale).apply { timeZone = zone }.format(visited)
        return "$date, $time"
    }

    private fun sameDay(
        first: Date,
        second: Date,
        zone: TimeZone,
    ): Boolean {
        val a = Calendar.getInstance(zone).apply { time = first }
        val b = Calendar.getInstance(zone).apply { time = second }
        return a.get(Calendar.YEAR) == b.get(Calendar.YEAR) && a.get(Calendar.DAY_OF_YEAR) == b.get(Calendar.DAY_OF_YEAR)
    }
}
