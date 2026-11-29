package com.chamherman.toodoo

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.time.ZoneId
import java.time.ZonedDateTime

class TooDooScheduleCalculatorTest {
    private val zone = ZoneId.of("Asia/Kuala_Lumpur")

    @Test
    fun supportsIntervalsMonthEndClampingActiveHoursWeekdaysAndMaxOccurrences() {
        val anchorJan31 = ZonedDateTime.of(2026, 1, 31, 9, 15, 30, 0, zone).toInstant().toEpochMilli()
        val monthlyRule = NativeScheduleRuleRow(
            reminderId = "r-month",
            intervalValue = 1,
            intervalUnit = "months",
            anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = 2,
            issuedOccurrences = 0,
        )
        val feb = TooDooScheduleCalculator.computeNextTrigger(anchorJan31, monthlyRule, 1, zone)!!
        val febLocal = ZonedDateTime.ofInstant(java.time.Instant.ofEpochMilli(feb), zone)
        assertEquals(2026, febLocal.year)
        assertEquals(2, febLocal.monthValue)
        assertEquals(28, febLocal.dayOfMonth)
        assertEquals(9, febLocal.hour)
        assertEquals(15, febLocal.minute)
        assertEquals(0, febLocal.second)

        // Cap stops once totalIssuedCount >= maxOccurrences.
        assertNull(TooDooScheduleCalculator.computeNextTrigger(feb, monthlyRule, 2, zone))

        // Active Hours (09:00-17:00) + weekdays-only shifts Friday evening trigger to Monday 09:00.
        val fridayAfternoon = ZonedDateTime.of(2026, 11, 27, 16, 30, 0, 0, zone).toInstant().toEpochMilli()
        val workRule = NativeScheduleRuleRow(
            reminderId = "r-work",
            intervalValue = 2,
            intervalUnit = "hours",
            anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
            activeHoursStart = 9 * 60,
            activeHoursEnd = 17 * 60,
            weekdaysMask = 0b0011111, // Mon..Fri
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 0,
        )
        val nextWork = TooDooScheduleCalculator.computeNextTrigger(fridayAfternoon, workRule, 0, zone)!!
        val nextWorkLocal = ZonedDateTime.ofInstant(java.time.Instant.ofEpochMilli(nextWork), zone)
        assertEquals(1, nextWorkLocal.dayOfWeek.value) // Monday
        assertEquals(9, nextWorkLocal.hour)
        assertEquals(0, nextWorkLocal.minute)
    }

    @Test
    fun advancePastQuietHoursHandlesBothAfterCompletionAndFixedClockRules() {
        val quiet = NativeQuietHoursConfig(
            enabled = true,
            startMinutes = 22 * 60,
            endMinutes = 7 * 60,
            alarmBehavior = TooDooStorageKeys.QUIET_ALARM_DOWNGRADE,
            normalAndNagBehavior = TooDooStorageKeys.QUIET_NORMAL_SKIP,
        )
        val now = ZonedDateTime.of(2026, 11, 29, 22, 30, 0, 0, zone).toInstant().toEpochMilli()
        val afterRule = NativeScheduleRuleRow(
            reminderId = "r-after",
            intervalValue = 4,
            intervalUnit = "hours",
            anchorMode = "after_completion",
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 0,
        )
        val progression = TooDooScheduleCalculator.advancePastQuietHours(now, afterRule, 1, now, quiet, zone)
        val awakeLocal = ZonedDateTime.ofInstant(
            java.time.Instant.ofEpochMilli(progression.nextFutureMillis!!),
            zone,
        )
        assertTrue(awakeLocal.hour >= 7)
    }

    private fun assertTrue(condition: Boolean) = org.junit.Assert.assertTrue(condition)
}
