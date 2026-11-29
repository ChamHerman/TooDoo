package com.chamherman.toodoo

import java.time.Instant
import java.time.YearMonth
import java.time.ZoneId
import java.time.ZonedDateTime

/** Progression result for coalesced Fixed Clock occurrences. */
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

    fun advanceCoalescedSlots(
        startSlotMillis: Long,
        rule: NativeScheduleRuleRow,
        initialMissed: Int,
        initialIssued: Int,
        nowMillis: Long,
        quietHours: NativeQuietHoursConfig? = null,
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): NativeSlotProgression {
        if (rule.anchorMode != "fixed_clock") {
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

    private fun stepInterval(base: ZonedDateTime, value: Int, unit: String): ZonedDateTime =
        when (unit) {
            "minutes" -> base.plusMinutes(value.toLong())
            "hours" -> base.plusHours(value.toLong())
            "days" -> base.plusDays(value.toLong())
            "weeks" -> base.plusWeeks(value.toLong())
            "months" -> {
                val target = base.plusMonths(value.toLong())
                val maxDay = YearMonth.of(target.year, target.monthValue).lengthOfMonth()
                val clampedDay = minOf(base.dayOfMonth, maxDay)
                target.withDayOfMonth(clampedDay)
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
