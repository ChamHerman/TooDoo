package com.chamherman.toodoo

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import java.io.Closeable
import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.UUID

/** Injectable millisecond clock shared across native Android receivers and scheduling logic. */
object TooDooClockProvider {
    @Volatile
    var nowMillisOverride: (() -> Long)? = null

    fun nowMillis(): Long = nowMillisOverride?.invoke() ?: System.currentTimeMillis()
}

/** SQLite `reminders` row projection matching Flutter AppDatabase v5. */
data class NativeReminderRow(
    val id: String,
    val title: String,
    val notes: String?,
    val kind: String,
    val state: String,
    val alertMode: String,
    val sticky: Boolean,
    val scheduledAtMillis: Long,
    val nextOccurrenceAtMillis: Long?,
    val snoozedUntilMillis: Long?,
    val timezoneAnchor: String,
    val utcOffsetMinutes: Int,
    val missedCount: Int,
    val followUpNagMinutes: Int?,
    val followUpNagMaxCount: Int,
    val nagsSentCount: Int,
    val nextNagAtMillis: Long?,
    val alarmRinging: Boolean,
    val deletedAtMillis: Long?,
    val preDeleteState: String?,
    val createdAtMillis: Long,
    val updatedAtMillis: Long,
) {
    val nextTriggerAtMillis: Long
        get() {
            if (state == TooDooStorageKeys.STATE_SNOOZED && snoozedUntilMillis != null) {
                return snoozedUntilMillis
            }
            if (state == TooDooStorageKeys.STATE_DUE) {
                if (nextOccurrenceAtMillis != null && nextNagAtMillis != null) {
                    return minOf(nextOccurrenceAtMillis, nextNagAtMillis)
                }
                return nextOccurrenceAtMillis ?: nextNagAtMillis ?: scheduledAtMillis
            }
            return scheduledAtMillis
        }
}

/** SQLite `schedule_rules` row matching Flutter AppDatabase v5. */
data class NativeScheduleRuleRow(
    val reminderId: String,
    val intervalValue: Int,
    val intervalUnit: String,
    val anchorMode: String,
    val activeHoursStart: Int?,
    val activeHoursEnd: Int?,
    val weekdaysMask: Int?,
    val endAtMillis: Long?,
    val maxOccurrences: Int?,
    val issuedOccurrences: Int,
)

/** SQLite `quiet_hours_config` singleton row matching Flutter QuietHoursConfig. */
data class NativeQuietHoursConfig(
    val enabled: Boolean = false,
    val startMinutes: Int = 23 * 60,
    val endMinutes: Int = 7 * 60 + 30,
    val alarmBehavior: String = TooDooStorageKeys.QUIET_ALARM_DOWNGRADE,
    val normalAndNagBehavior: String = TooDooStorageKeys.QUIET_NORMAL_POST_SILENT_PAUSE,
) {
    fun isActiveAt(epochMillis: Long, zoneId: ZoneId = ZoneId.systemDefault()): Boolean {
        if (!enabled || startMinutes == endMinutes) {
            return false
        }
        val local = Instant.ofEpochMilli(epochMillis).atZone(zoneId)
        val minute = local.hour * 60 + local.minute
        return if (startMinutes < endMinutes) {
            minute in startMinutes until endMinutes
        } else {
            minute >= startMinutes || minute < endMinutes
        }
    }

    fun nextEndAfter(epochMillis: Long, zoneId: ZoneId = ZoneId.systemDefault()): Long {
        val local = Instant.ofEpochMilli(epochMillis).atZone(zoneId)
        val endHour = endMinutes / 60
        val endMinute = endMinutes % 60
        val sameDay = ZonedDateTime.of(
            local.year,
            local.monthValue,
            local.dayOfMonth,
            endHour,
            endMinute,
            0,
            0,
            zoneId,
        )
        val target = if (sameDay.toInstant().toEpochMilli() > epochMillis) {
            sameDay
        } else {
            sameDay.plusDays(1)
        }
        return target.toInstant().toEpochMilli()
    }
}

/** SQLite `app_preferences` singleton projection matching AppPreferences. */
data class NativePreferences(
    val selectedChime: String = "classic_beep",
    val vibrationOnly: Boolean = false,
    val maskLockScreen: Boolean = false,
)

/** SQLite `occurrences` row matching Flutter AppDatabase v5. */
data class NativeOccurrenceRow(
    val id: String,
    val reminderId: String,
    val scheduledForMillis: Long,
    val firedAtMillis: Long,
    val resolvedAtMillis: Long?,
    val resolution: String?,
    val missedCount: Int,
)

/** Native SQLite accessor aligned cleanly with Flutter AppDatabase schema v5 (`toodoo.db`). */
class TooDooNativeStore private constructor(private val db: SQLiteDatabase) : Closeable {
    override fun close() {
        db.close()
    }

    fun <T> runInTransaction(block: () -> T): T {
        if (db.inTransaction()) {
            return block()
        }
        db.beginTransaction()
        return try {
            val result = block()
            db.setTransactionSuccessful()
            result
        } finally {
            db.endTransaction()
        }
    }

    fun loadReminder(reminderId: String): NativeReminderRow? {
        db.rawQuery(
            "SELECT * FROM reminders WHERE id = ? LIMIT 1",
            arrayOf(reminderId),
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return readReminder(cursor)
        }
    }

    fun listRecoverableReminders(): List<NativeReminderRow> {
        val result = mutableListOf<NativeReminderRow>()
        db.rawQuery(
            "SELECT * FROM reminders WHERE state IN (?, ?, ?) ORDER BY scheduled_at ASC",
            arrayOf(
                TooDooStorageKeys.STATE_SCHEDULED,
                TooDooStorageKeys.STATE_DUE,
                TooDooStorageKeys.STATE_SNOOZED,
            ),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(readReminder(cursor))
            }
        }
        return result
    }

    fun clearStaleAlarmRinging(nowMillis: Long) {
        val values = ContentValues().apply {
            put("alarm_ringing", 0)
            put("updated_at", nowMillis)
        }
        db.update(
            "reminders",
            values,
            "state = ? AND alarm_ringing = 1",
            arrayOf(TooDooStorageKeys.STATE_DUE),
        )
    }

    fun loadScheduleRule(reminderId: String): NativeScheduleRuleRow? {
        db.rawQuery(
            "SELECT * FROM schedule_rules WHERE reminder_id = ? LIMIT 1",
            arrayOf(reminderId),
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return NativeScheduleRuleRow(
                reminderId = cursor.getString(cursor.getColumnIndexOrThrow("reminder_id")),
                intervalValue = cursor.getInt(cursor.getColumnIndexOrThrow("interval_value")),
                intervalUnit = cursor.getString(cursor.getColumnIndexOrThrow("interval_unit")),
                anchorMode = cursor.getString(cursor.getColumnIndexOrThrow("anchor_mode")),
                activeHoursStart = cursor.nullableInt("active_hours_start"),
                activeHoursEnd = cursor.nullableInt("active_hours_end"),
                weekdaysMask = cursor.nullableInt("weekdays_mask"),
                endAtMillis = cursor.nullableLong("end_at"),
                maxOccurrences = cursor.nullableInt("max_occurrences"),
                issuedOccurrences = cursor.getInt(cursor.getColumnIndexOrThrow("issued_occurrences")),
            )
        }
    }

    fun upsertReminder(row: NativeReminderRow, scheduleRule: NativeScheduleRuleRow? = null) {
        runInTransaction {
            val values = ContentValues().apply {
                put("id", row.id)
                put("title", row.title)
                put("notes", row.notes)
                put("kind", row.kind)
                put("state", row.state)
                put("alert_mode", row.alertMode)
                put("sticky", if (row.sticky) 1 else 0)
                put("scheduled_at", row.scheduledAtMillis)
                putNullableLong("next_occurrence_at", row.nextOccurrenceAtMillis)
                putNullableLong("snoozed_until", row.snoozedUntilMillis)
                put("timezone_anchor", row.timezoneAnchor)
                put("utc_offset_minutes", row.utcOffsetMinutes)
                put("missed_count", row.missedCount)
                putNullableInt("follow_up_nag_minutes", row.followUpNagMinutes)
                put("follow_up_nag_max_count", row.followUpNagMaxCount)
                put("nags_sent_count", row.nagsSentCount)
                putNullableLong("next_nag_at", row.nextNagAtMillis)
                put("alarm_ringing", if (row.alarmRinging) 1 else 0)
                putNullableLong("deleted_at", row.deletedAtMillis)
                put("pre_delete_state", row.preDeleteState)
                put("created_at", row.createdAtMillis)
                put("updated_at", row.updatedAtMillis)
            }
            updateOrInsert("reminders", values, "id = ?", row.id)
            if (scheduleRule != null) {
                upsertScheduleRule(scheduleRule)
            }
        }
    }

    fun upsertScheduleRule(rule: NativeScheduleRuleRow) {
        val values = ContentValues().apply {
            put("reminder_id", rule.reminderId)
            put("interval_value", rule.intervalValue)
            put("interval_unit", rule.intervalUnit)
            put("anchor_mode", rule.anchorMode)
            putNullableInt("active_hours_start", rule.activeHoursStart)
            putNullableInt("active_hours_end", rule.activeHoursEnd)
            putNullableInt("weekdays_mask", rule.weekdaysMask)
            putNullableLong("end_at", rule.endAtMillis)
            putNullableInt("max_occurrences", rule.maxOccurrences)
            put("issued_occurrences", rule.issuedOccurrences)
        }
        updateOrInsert("schedule_rules", values, "reminder_id = ?", rule.reminderId)
    }

    fun findOpenOccurrence(reminderId: String): NativeOccurrenceRow? {
        db.rawQuery(
            "SELECT * FROM occurrences WHERE reminder_id = ? AND resolved_at IS NULL ORDER BY fired_at DESC LIMIT 1",
            arrayOf(reminderId),
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return NativeOccurrenceRow(
                id = cursor.getString(cursor.getColumnIndexOrThrow("id")),
                reminderId = cursor.getString(cursor.getColumnIndexOrThrow("reminder_id")),
                scheduledForMillis = cursor.getLong(cursor.getColumnIndexOrThrow("scheduled_for")),
                firedAtMillis = cursor.getLong(cursor.getColumnIndexOrThrow("fired_at")),
                resolvedAtMillis = cursor.nullableLong("resolved_at"),
                resolution = cursor.nullableString("resolution"),
                missedCount = cursor.getInt(cursor.getColumnIndexOrThrow("missed_count")),
            )
        }
    }

    fun listOccurrences(reminderId: String): List<NativeOccurrenceRow> {
        val result = mutableListOf<NativeOccurrenceRow>()
        db.rawQuery(
            "SELECT * FROM occurrences WHERE reminder_id = ? ORDER BY fired_at ASC",
            arrayOf(reminderId),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                result.add(
                    NativeOccurrenceRow(
                        id = cursor.getString(cursor.getColumnIndexOrThrow("id")),
                        reminderId = cursor.getString(cursor.getColumnIndexOrThrow("reminder_id")),
                        scheduledForMillis = cursor.getLong(cursor.getColumnIndexOrThrow("scheduled_for")),
                        firedAtMillis = cursor.getLong(cursor.getColumnIndexOrThrow("fired_at")),
                        resolvedAtMillis = cursor.nullableLong("resolved_at"),
                        resolution = cursor.nullableString("resolution"),
                        missedCount = cursor.getInt(cursor.getColumnIndexOrThrow("missed_count")),
                    ),
                )
            }
        }
        return result
    }

    fun upsertOccurrence(occ: NativeOccurrenceRow) {
        val values = ContentValues().apply {
            put("id", occ.id)
            put("reminder_id", occ.reminderId)
            put("scheduled_for", occ.scheduledForMillis)
            put("fired_at", occ.firedAtMillis)
            putNullableLong("resolved_at", occ.resolvedAtMillis)
            put("resolution", occ.resolution)
            put("missed_count", occ.missedCount)
        }
        updateOrInsert("occurrences", values, "id = ?", occ.id)
    }

    fun recordOccurrenceFired(
        reminderId: String,
        scheduledForMillis: Long,
        firedAtMillis: Long,
        missedCount: Int,
    ) {
        upsertOccurrence(
            NativeOccurrenceRow(
                id = UUID.randomUUID().toString(),
                reminderId = reminderId,
                scheduledForMillis = scheduledForMillis,
                firedAtMillis = firedAtMillis,
                resolvedAtMillis = null,
                resolution = null,
                missedCount = missedCount,
            ),
        )
    }

    fun loadQuietHours(): NativeQuietHoursConfig {
        if (!hasTable("quiet_hours_config")) return NativeQuietHoursConfig()
        db.rawQuery("SELECT * FROM quiet_hours_config WHERE id = 1 LIMIT 1", null).use { cursor ->
            if (!cursor.moveToFirst()) return NativeQuietHoursConfig()
            return NativeQuietHoursConfig(
                enabled = cursor.getInt(cursor.getColumnIndexOrThrow("enabled")) == 1,
                startMinutes = cursor.getInt(cursor.getColumnIndexOrThrow("start_minutes")),
                endMinutes = cursor.getInt(cursor.getColumnIndexOrThrow("end_minutes")),
                alarmBehavior = cursor.getString(cursor.getColumnIndexOrThrow("alarm_behavior")),
                normalAndNagBehavior =
                    cursor.getString(cursor.getColumnIndexOrThrow("normal_and_nag_behavior")),
            )
        }
    }

    fun upsertQuietHours(config: NativeQuietHoursConfig) {
        val values = ContentValues().apply {
            put("id", 1)
            put("enabled", if (config.enabled) 1 else 0)
            put("start_minutes", config.startMinutes)
            put("end_minutes", config.endMinutes)
            put("alarm_behavior", config.alarmBehavior)
            put("normal_and_nag_behavior", config.normalAndNagBehavior)
        }
        db.insertWithOnConflict("quiet_hours_config", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    fun loadPreferences(): NativePreferences {
        if (!hasTable("app_preferences")) return NativePreferences()
        db.rawQuery("SELECT * FROM app_preferences WHERE id = 1 LIMIT 1", null).use { cursor ->
            if (!cursor.moveToFirst()) return NativePreferences()
            return NativePreferences(
                selectedChime = cursor.getString(cursor.getColumnIndexOrThrow("selected_chime")),
                vibrationOnly = cursor.getInt(cursor.getColumnIndexOrThrow("vibration_only")) == 1,
                maskLockScreen = cursor.getInt(cursor.getColumnIndexOrThrow("mask_lock_screen")) == 1,
            )
        }
    }

    fun upsertPreferences(
        selectedChime: String = "classic_beep",
        vibrationOnly: Boolean = false,
        maskLockScreen: Boolean = false,
    ) {
        val values = ContentValues().apply {
            put("id", 1)
            put("palette", "muted_amber")
            put("default_alert_mode", TooDooStorageKeys.ALERT_NORMAL)
            put("default_sticky_normal", 0)
            put("default_sticky_alarm", 0)
            put("default_follow_up_nag_max_count", 10)
            put("selected_chime", selectedChime)
            put("vibration_only", if (vibrationOnly) 1 else 0)
            put("mask_lock_screen", if (maskLockScreen) 1 else 0)
        }
        db.insertWithOnConflict("app_preferences", null, values, SQLiteDatabase.CONFLICT_REPLACE)
    }

    private fun updateOrInsert(
        table: String,
        values: ContentValues,
        whereClause: String,
        key: String,
    ) {
        val updated = db.update(table, values, whereClause, arrayOf(key))
        if (updated == 0) {
            db.insertOrThrow(table, null, values)
        }
    }

    private fun hasTable(name: String): Boolean {
        db.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
            arrayOf(name),
        ).use { cursor ->
            return cursor.moveToFirst()
        }
    }

    private fun readReminder(c: Cursor): NativeReminderRow = NativeReminderRow(
        id = c.getString(c.getColumnIndexOrThrow("id")),
        title = c.getString(c.getColumnIndexOrThrow("title")),
        notes = c.nullableString("notes"),
        kind = c.getString(c.getColumnIndexOrThrow("kind")),
        state = c.getString(c.getColumnIndexOrThrow("state")),
        alertMode = c.getString(c.getColumnIndexOrThrow("alert_mode")),
        sticky = c.getInt(c.getColumnIndexOrThrow("sticky")) == 1,
        scheduledAtMillis = c.getLong(c.getColumnIndexOrThrow("scheduled_at")),
        nextOccurrenceAtMillis = c.nullableLong("next_occurrence_at"),
        snoozedUntilMillis = c.nullableLong("snoozed_until"),
        timezoneAnchor = c.nullableString("timezone_anchor") ?: TooDooStorageKeys.TZ_WALL_CLOCK,
        utcOffsetMinutes = c.nullableInt("utc_offset_minutes") ?: 0,
        missedCount = c.nullableInt("missed_count") ?: 0,
        followUpNagMinutes = c.nullableInt("follow_up_nag_minutes"),
        followUpNagMaxCount = c.nullableInt("follow_up_nag_max_count") ?: 10,
        nagsSentCount = c.nullableInt("nags_sent_count") ?: 0,
        nextNagAtMillis = c.nullableLong("next_nag_at"),
        alarmRinging = (c.nullableInt("alarm_ringing") ?: 0) == 1,
        deletedAtMillis = c.nullableLong("deleted_at"),
        preDeleteState = c.nullableString("pre_delete_state"),
        createdAtMillis = c.getLong(c.getColumnIndexOrThrow("created_at")),
        updatedAtMillis = c.getLong(c.getColumnIndexOrThrow("updated_at")),
    )

    companion object {
        const val DATABASE_NAME = "toodoo.db"

        fun openIfExists(context: Context): TooDooNativeStore? {
            val dbFile = context.getDatabasePath(DATABASE_NAME)
            if (!dbFile.exists()) return null
            val db = SQLiteDatabase.openDatabase(
                dbFile.absolutePath,
                null,
                SQLiteDatabase.OPEN_READWRITE,
            )
            configureDatabase(db)
            return TooDooNativeStore(db)
        }

        fun openOrCreateForTesting(context: Context): TooDooNativeStore {
            val dbFile = context.getDatabasePath(DATABASE_NAME)
            dbFile.parentFile?.mkdirs()
            val db = SQLiteDatabase.openOrCreateDatabase(dbFile, null)
            configureDatabase(db)
            createV5SchemaIfMissing(db)
            return TooDooNativeStore(db)
        }

        private fun configureDatabase(db: SQLiteDatabase) {
            db.setForeignKeyConstraintsEnabled(true)
            db.rawQuery("PRAGMA busy_timeout = 3000", null).use { it.moveToFirst() }
        }

        private fun createV5SchemaIfMissing(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS reminders (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    notes TEXT,
                    kind TEXT NOT NULL,
                    state TEXT NOT NULL,
                    alert_mode TEXT NOT NULL,
                    sticky INTEGER NOT NULL,
                    scheduled_at INTEGER NOT NULL,
                    next_occurrence_at INTEGER,
                    snoozed_until INTEGER,
                    timezone_anchor TEXT NOT NULL DEFAULT 'wall_clock',
                    utc_offset_minutes INTEGER NOT NULL DEFAULT 0,
                    missed_count INTEGER NOT NULL DEFAULT 0,
                    follow_up_nag_minutes INTEGER,
                    follow_up_nag_max_count INTEGER NOT NULL DEFAULT 10,
                    nags_sent_count INTEGER NOT NULL DEFAULT 0,
                    next_nag_at INTEGER,
                    alarm_ringing INTEGER NOT NULL DEFAULT 0,
                    deleted_at INTEGER,
                    pre_delete_state TEXT,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                )
                """.trimIndent(),
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_reminders_state_scheduled ON reminders (state, scheduled_at)",
            )
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS schedule_rules (
                    reminder_id TEXT PRIMARY KEY,
                    interval_value INTEGER NOT NULL,
                    interval_unit TEXT NOT NULL,
                    anchor_mode TEXT NOT NULL,
                    active_hours_start INTEGER,
                    active_hours_end INTEGER,
                    weekdays_mask INTEGER,
                    end_at INTEGER,
                    max_occurrences INTEGER,
                    issued_occurrences INTEGER NOT NULL DEFAULT 0,
                    FOREIGN KEY (reminder_id) REFERENCES reminders(id) ON DELETE CASCADE
                )
                """.trimIndent(),
            )
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS occurrences (
                    id TEXT PRIMARY KEY,
                    reminder_id TEXT NOT NULL,
                    scheduled_for INTEGER NOT NULL,
                    fired_at INTEGER NOT NULL,
                    resolved_at INTEGER,
                    resolution TEXT,
                    missed_count INTEGER NOT NULL DEFAULT 1,
                    FOREIGN KEY (reminder_id) REFERENCES reminders(id) ON DELETE CASCADE
                )
                """.trimIndent(),
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_occurrences_reminder ON occurrences (reminder_id, fired_at)",
            )
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS quiet_hours_config (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    enabled INTEGER NOT NULL,
                    start_minutes INTEGER NOT NULL,
                    end_minutes INTEGER NOT NULL,
                    alarm_behavior TEXT NOT NULL,
                    normal_and_nag_behavior TEXT NOT NULL
                )
                """.trimIndent(),
            )
            db.execSQL(
                """
                CREATE TABLE IF NOT EXISTS app_preferences (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    palette TEXT NOT NULL,
                    default_alert_mode TEXT NOT NULL,
                    default_sticky_normal INTEGER NOT NULL,
                    default_sticky_alarm INTEGER NOT NULL,
                    default_follow_up_nag_max_count INTEGER NOT NULL,
                    selected_chime TEXT NOT NULL,
                    vibration_only INTEGER NOT NULL,
                    mask_lock_screen INTEGER NOT NULL
                )
                """.trimIndent(),
            )
        }
    }
}

private fun Cursor.nullableString(col: String): String? {
    val idx = getColumnIndexOrThrow(col)
    return if (isNull(idx)) null else getString(idx)
}

private fun Cursor.nullableInt(col: String): Int? {
    val idx = getColumnIndexOrThrow(col)
    return if (isNull(idx)) null else getInt(idx)
}

private fun Cursor.nullableLong(col: String): Long? {
    val idx = getColumnIndexOrThrow(col)
    return if (isNull(idx)) null else getLong(idx)
}

private fun ContentValues.putNullableInt(key: String, value: Int?) {
    if (value == null) putNull(key) else put(key, value)
}

private fun ContentValues.putNullableLong(key: String, value: Long?) {
    if (value == null) putNull(key) else put(key, value)
}
