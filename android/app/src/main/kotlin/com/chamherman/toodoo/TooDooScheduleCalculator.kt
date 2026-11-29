package com.chamherman.toodoo

import java.time.Instant
import java.time.YearMonth
import java.time.ZoneId
import java.time.ZonedDateTime

/** Progression result for coalesced Fixed Clock occurrences and Quiet Hours skips. */
data class NativeSlotProgression(
    val missedCount: Int,
    val issuedCount: Int,
    val nextFutureMillis: Long?,
)

/** Native Kotlin port of Dart ScheduleCalculator ensuring parity across background receivers. */
object TooDooScheduleCalculator {
    private const val WEEKDAY_ALL_MASK = 0x7F

    fun computeNextTrigger(
        anchorMillis: Long,
        rule: NativeScheduleRuleRow,
        totalIssuedCount: Int,
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): Long? {
        if (rule.maxOccurrences != null && totalIssuedCount >= rule.maxOccurrences) {
            return null
        }
        val anchor = Instant.ofEpochMilli(anchorMillis).atZone(zoneId)
        val stepped = stepInterval(anchor, rule.intervalValue, rule.intervalUnit)
        val aligned = advanceIntoActiveWindow(stepped, rule) ?: return null
        val alignedMillis = aligned.toInstant().toEpochMilli()
        if (rule.endAtMillis != null && alignedMillis > rule.endAtMillis) {
            return null
        }
        return alignedMillis
    }

    /** Advances Fixed Clock slots past [nowMillis] (or skips Quiet Hours windows when provided). */
    fun advanceCoalescedSlots(
        startSlotMillis: Long,
        rule: NativeScheduleRuleRow,
        initialMissed: Int,
        initialIssued: Int,
        nowMillis: Long,
        quietHours: NativeQuietHoursConfig? = null,
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): NativeSlotProgression {
        if (rule.anchorMode != TooDooStorageKeys.ANCHOR_FIXED_CLOCK) {
            return NativeSlotProgression(initialMissed, initialIssued, null)
        }
        var cursor = startSlotMillis
        var missed = initialMissed
        var issued = initialIssued
        var nextFuture: Long? = null

        while (true) {
            val candidate = computeNextTrigger(cursor, rule, issued, zoneId) ?: break
            val blockedByQuiet = quietHours != null && quietHours.isActiveAt(candidate, zoneId)
            if (candidate <= nowMillis || blockedByQuiet) {
                if (quietHours == null) {
                    missed += 1
                }
                issued += 1
                cursor = candidate
                continue
            }
            nextFuture = candidate
            break
        }
        return NativeSlotProgression(missed, issued, nextFuture)
    }

    /** Steps across Quiet Hours windows for both `fixed_clock` and `after_completion` skips. */
    fun advancePastQuietHours(
        startSlotMillis: Long,
        rule: NativeScheduleRuleRow,
        initialIssued: Int,
        nowMillis: Long,
        quietHours: NativeQuietHoursConfig,
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): NativeSlotProgression {
        var cursor = startSlotMillis
        var issued = initialIssued
        var nextAwake: Long? = null

        while (true) {
            val candidate = computeNextTrigger(cursor, rule, issued, zoneId) ?: break
            if (candidate <= nowMillis || quietHours.isActiveAt(candidate, zoneId)) {
                issued += 1
                cursor = candidate
                continue
            }
            nextAwake = candidate
            break
        }
        return NativeSlotProgression(missedCount = 0, issuedCount = issued, nextFutureMillis = nextAwake)
    }

    private fun stepInterval(base: ZonedDateTime, value: Int, unit: String): ZonedDateTime =
        when (unit) {
            "minutes" -> base.plusMinutes(value.toLong())
            "hours" -> base.plusHours(value.toLong())
            "days" -> base.plusDays(value.toLong()).withSecond(0).withNano(0)
            "weeks" -> base.plusWeeks(value.toLong()).withSecond(0).withNano(0)
            "months" -> {
                val target = base.plusMonths(value.toLong())
                val maxDay = YearMonth.of(target.year, target.monthValue).lengthOfMonth()
                val clampedDay = minOf(base.dayOfMonth, maxDay)
                target.withDayOfMonth(clampedDay).withSecond(0).withNano(0)
            }
            else -> base.plusMinutes(value.toLong())
        }

    private fun allowsWeekday(mask: Int?, dayOfWeekValue: Int): Boolean {
        if (mask == null || (mask and WEEKDAY_ALL_MASK) == 0) return true
        return (mask and (1 shl (dayOfWeekValue - 1))) != 0
    }

    private fun advanceIntoActiveWindow(
        candidate: ZonedDateTime,
        rule: NativeScheduleRuleRow,
    ): ZonedDateTime? {
        var current = candidate
        val start = rule.activeHoursStart
        val end = rule.activeHoursEnd
        for (guard in 0 until 3660) {
            if (!allowsWeekday(rule.weekdaysMask, current.dayOfWeek.value)) {
                val minute = start ?: (current.hour * 60 + current.minute)
                current = current.plusDays(1).withHour(minute / 60).withMinute(minute % 60).withSecond(0).withNano(0)
                continue
            }
            if (start == null || end == null) return current
            val minuteOfDay = current.hour * 60 + current.minute
            if (start <= end) {
                if (minuteOfDay < start) {
                    current = current.withHour(start / 60).withMinute(start % 60).withSecond(0).withNano(0)
                    continue
                }
                if (minuteOfDay > end) {
                    current = current.plusDays(1).withHour(start / 60).withMinute(start % 60).withSecond(0).withNano(0)
                    continue
                }
                return current
            } else {
                if (minuteOfDay in (end + 1) until start) {
                    current = current.withHour(start / 60).withMinute(start % 60).withSecond(0).withNano(0)
                    continue
                }
                return current
            }
        }
        return null
    }
}
