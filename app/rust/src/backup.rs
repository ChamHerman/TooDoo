//! JSON Backup v1: byte-compatible with the Flutter app's `BackupService`, so
//! files export and import in both directions without a conversion step.

use serde::{Deserialize, Serialize};

use crate::model::{
    AlertMode, AnchorMode, BuiltInChime, ByokConfig, ByokPreset, IntervalUnit, Occurrence,
    OccurrenceResolution, Preferences, QuietAlarmBehavior, QuietHours, QuietNormalAndNagBehavior,
    Reminder, ReminderKind, ReminderState, RetroPalette, ScheduleRule, TimezoneAnchor,
};
use crate::time::Millis;

pub const SCHEMA_VERSION: i32 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BackupError {
    InvalidJson(String),
    UnsupportedVersion(i32),
    InvalidField(String),
    UnknownReminder(String),
}

impl std::fmt::Display for BackupError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            BackupError::InvalidJson(why) => write!(f, "This file is not valid backup JSON: {why}"),
            BackupError::UnsupportedVersion(v) => {
                write!(f, "Unsupported backup schemaVersion: {v} (expected {SCHEMA_VERSION})")
            }
            BackupError::InvalidField(name) => write!(f, "Backup field '{name}' is missing or invalid"),
            BackupError::UnknownReminder(id) => {
                write!(f, "Backup occurrence refers to unknown reminder '{id}'")
            }
        }
    }
}

impl std::error::Error for BackupError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupSnapshot {
    pub exported_at: Millis,
    pub reminders: Vec<Reminder>,
    pub rules: Vec<ScheduleRule>,
    pub occurrences: Vec<Occurrence>,
    pub quiet_hours: QuietHours,
    pub preferences: Preferences,
    pub byok: Option<ByokConfig>,
}

impl BackupSnapshot {
    pub fn rule_for(&self, reminder_id: &str) -> Option<&ScheduleRule> {
        self.rules.iter().find(|rule| rule.reminder_id == reminder_id)
    }
}

#[derive(Serialize, Deserialize)]
struct RawBackup {
    #[serde(rename = "schemaVersion")]
    schema_version: i32,
    #[serde(rename = "exportedAt")]
    exported_at: BulkInt,
    reminders: Vec<RawReminder>,
    #[serde(rename = "scheduleRules")]
    schedule_rules: Vec<RawRule>,
    occurrences: Vec<RawOccurrence>,
    #[serde(rename = "quietHours")]
    quiet_hours: RawQuietHours,
    preferences: RawPreferences,
    #[serde(rename = "byokConfig", default, skip_serializing_if = "Option::is_none")]
    byok: Option<RawByok>,
}

/// Milliseconds arrive as JSON numbers; Flutter writes plain ints.
#[derive(Serialize, Deserialize)]
#[serde(transparent)]
struct BulkInt(i64);

#[derive(Serialize, Deserialize)]
struct RawReminder {
    id: String,
    title: String,
    #[serde(default)]
    notes: Option<String>,
    kind: ReminderKind,
    state: ReminderState,
    #[serde(rename = "alert_mode")]
    alert_mode: AlertMode,
    sticky: i32,
    #[serde(rename = "scheduled_at")]
    scheduled_at: BulkInt,
    #[serde(rename = "next_occurrence_at", default)]
    next_occurrence_at: Option<BulkInt>,
    #[serde(rename = "snoozed_until", default)]
    snoozed_until: Option<BulkInt>,
    #[serde(rename = "timezone_anchor")]
    timezone_anchor: TimezoneAnchor,
    #[serde(rename = "utc_offset_minutes")]
    utc_offset_minutes: i32,
    #[serde(rename = "missed_count", default)]
    missed_count: u32,
    #[serde(rename = "follow_up_nag_minutes", default)]
    follow_up_nag_minutes: Option<u32>,
    #[serde(rename = "follow_up_nag_max_count", default = "default_nag_max")]
    follow_up_nag_max_count: u32,
    #[serde(rename = "nags_sent_count", default)]
    nags_sent_count: u32,
    #[serde(rename = "next_nag_at", default)]
    next_nag_at: Option<BulkInt>,
    #[serde(rename = "alarm_ringing", default)]
    alarm_ringing: i32,
    #[serde(rename = "deleted_at", default)]
    deleted_at: Option<BulkInt>,
    #[serde(rename = "pre_delete_state", default)]
    pre_delete_state: Option<ReminderState>,
    #[serde(rename = "created_at")]
    created_at: BulkInt,
    #[serde(rename = "updated_at")]
    updated_at: BulkInt,
}

fn default_nag_max() -> u32 {
    crate::model::DEFAULT_FOLLOW_UP_NAG_MAX_COUNT
}

#[derive(Serialize, Deserialize)]
struct RawRule {
    #[serde(rename = "reminder_id")]
    reminder_id: String,
    #[serde(rename = "interval_value")]
    interval_value: u32,
    #[serde(rename = "interval_unit")]
    interval_unit: IntervalUnit,
    #[serde(rename = "anchor_mode")]
    anchor_mode: AnchorMode,
    #[serde(rename = "active_hours_start", default)]
    active_hours_start: Option<u32>,
    #[serde(rename = "active_hours_end", default)]
    active_hours_end: Option<u32>,
    #[serde(rename = "weekdays_mask", default)]
    weekdays_mask: Option<u32>,
    #[serde(rename = "end_at", default)]
    end_at: Option<BulkInt>,
    #[serde(rename = "max_occurrences", default)]
    max_occurrences: Option<u32>,
    #[serde(rename = "issued_occurrences", default)]
    issued_occurrences: u32,
}

#[derive(Serialize, Deserialize)]
struct RawOccurrence {
    id: String,
    #[serde(rename = "reminder_id")]
    reminder_id: String,
    #[serde(rename = "scheduled_for")]
    scheduled_for: BulkInt,
    #[serde(rename = "fired_at")]
    fired_at: BulkInt,
    #[serde(rename = "resolved_at", default)]
    resolved_at: Option<BulkInt>,
    #[serde(default)]
    resolution: Option<OccurrenceResolution>,
    #[serde(rename = "missed_count", default)]
    missed_count: u32,
}

#[derive(Serialize, Deserialize)]
struct RawQuietHours {
    enabled: bool,
    #[serde(rename = "startMinutes")]
    start_minutes: u32,
    #[serde(rename = "endMinutes")]
    end_minutes: u32,
    #[serde(rename = "alarmBehavior")]
    alarm_behavior: QuietAlarmBehavior,
    #[serde(rename = "normalAndNagBehavior")]
    normal_and_nag_behavior: QuietNormalAndNagBehavior,
}

#[derive(Serialize, Deserialize)]
struct RawPreferences {
    palette: RetroPalette,
    #[serde(rename = "defaultAlertMode")]
    default_alert_mode: AlertMode,
    #[serde(rename = "defaultStickyForNormal")]
    default_sticky_for_normal: bool,
    #[serde(rename = "defaultStickyForAlarm")]
    default_sticky_for_alarm: bool,
    #[serde(rename = "defaultFollowUpNagMaxCount")]
    default_follow_up_nag_max_count: u32,
    #[serde(rename = "selectedChime")]
    selected_chime: BuiltInChime,
    #[serde(rename = "vibrationOnly")]
    vibration_only: bool,
    #[serde(rename = "maskLockScreen")]
    mask_lock_screen: bool,
}

#[derive(Serialize, Deserialize)]
struct RawByok {
    preset: ByokPreset,
    #[serde(rename = "baseUrl")]
    base_url: String,
    model: String,
}

/// Encodes a snapshot as the indented JSON the Flutter app writes.
pub fn encode(snapshot: &BackupSnapshot) -> String {
    let raw = RawBackup {
        schema_version: SCHEMA_VERSION,
        exported_at: BulkInt(snapshot.exported_at),
        reminders: snapshot.reminders.iter().map(raw_reminder).collect(),
        schedule_rules: snapshot.rules.iter().map(raw_rule).collect(),
        occurrences: snapshot.occurrences.iter().map(raw_occurrence).collect(),
        quiet_hours: RawQuietHours {
            enabled: snapshot.quiet_hours.enabled,
            start_minutes: snapshot.quiet_hours.start_minutes,
            end_minutes: snapshot.quiet_hours.end_minutes,
            alarm_behavior: snapshot.quiet_hours.alarm_behavior,
            normal_and_nag_behavior: snapshot.quiet_hours.normal_and_nag_behavior,
        },
        preferences: RawPreferences {
            palette: snapshot.preferences.palette,
            default_alert_mode: snapshot.preferences.default_alert_mode,
            default_sticky_for_normal: snapshot.preferences.default_sticky_for_normal,
            default_sticky_for_alarm: snapshot.preferences.default_sticky_for_alarm,
            default_follow_up_nag_max_count: snapshot.preferences.default_follow_up_nag_max_count,
            selected_chime: snapshot.preferences.selected_chime,
            vibration_only: snapshot.preferences.vibration_only,
            mask_lock_screen: snapshot.preferences.mask_lock_screen,
        },
        byok: snapshot.byok.as_ref().filter(|byok| byok.has_any_value()).map(|byok| RawByok {
            preset: byok.preset,
            base_url: byok.base_url.clone(),
            model: byok.model.clone(),
        }),
    };
    serde_json::to_string_pretty(&raw).expect("backup encoding cannot fail on owned data")
}

/// Parses and fully validates a Backup v1 document before anything is written.
pub fn decode(raw_json: &str) -> Result<BackupSnapshot, BackupError> {
    let raw: RawBackup =
        serde_json::from_str(raw_json).map_err(|error| BackupError::InvalidJson(error.to_string()))?;
    if raw.schema_version != SCHEMA_VERSION {
        return Err(BackupError::UnsupportedVersion(raw.schema_version));
    }
    let reminders: Vec<Reminder> = raw.reminders.into_iter().map(reminder_from).collect();
    let rules: Vec<ScheduleRule> = raw.schedule_rules.into_iter().map(rule_from).collect();
    for rule in &rules {
        rule.validate().map_err(|_| BackupError::InvalidField("scheduleRules".into()))?;
    }
    let ids: std::collections::BTreeSet<&str> = reminders.iter().map(|r| r.id.as_str()).collect();
    if ids.len() != reminders.len() {
        return Err(BackupError::InvalidField("reminders.id (duplicate)".into()));
    }
    for reminder in &reminders {
        if !Reminder::title_is_valid(&reminder.title) {
            return Err(BackupError::InvalidField("reminders.title".into()));
        }
    }
    let mut ruled = std::collections::BTreeSet::new();
    for rule in &rules {
        if !ruled.insert(rule.reminder_id.as_str()) {
            return Err(BackupError::InvalidField(
                "scheduleRules (two rules for one reminder)".into(),
            ));
        }
        if !ids.contains(rule.reminder_id.as_str()) {
            return Err(BackupError::UnknownReminder(rule.reminder_id.clone()));
        }
    }
    let occurrences: Vec<Occurrence> /* keep type explicit for readers */ = raw
        .occurrences
        .into_iter()
        .map(|occurrence| occurrence_from(occurrence, &ids))
        .collect::<Result<_, _>>()?;
    let mut occurrence_ids = std::collections::BTreeSet::new();
    for occurrence in &occurrences {
        if !occurrence_ids.insert(occurrence.id.as_str()) {
            return Err(BackupError::InvalidField(
                "occurrences.id (duplicate)".into(),
            ));
        }
    }
    let quiet_hours = QuietHours {
        enabled: raw.quiet_hours.enabled,
        start_minutes: raw.quiet_hours.start_minutes,
        end_minutes: raw.quiet_hours.end_minutes,
        alarm_behavior: raw.quiet_hours.alarm_behavior,
        normal_and_nag_behavior: raw.quiet_hours.normal_and_nag_behavior,
    };
    if quiet_hours.start_minutes >= 24 * 60 || quiet_hours.end_minutes > 24 * 60 {
        return Err(BackupError::InvalidField("quietHours".into()));
    }
    let preferences = Preferences {
        palette: raw.preferences.palette,
        default_alert_mode: raw.preferences.default_alert_mode,
        default_sticky_for_normal: raw.preferences.default_sticky_for_normal,
        default_sticky_for_alarm: raw.preferences.default_sticky_for_alarm,
        default_follow_up_nag_max_count: raw.preferences.default_follow_up_nag_max_count,
        selected_chime: raw.preferences.selected_chime,
        vibration_only: raw.preferences.vibration_only,
        mask_lock_screen: raw.preferences.mask_lock_screen,
    };
    preferences.validate().map_err(|_| BackupError::InvalidField("preferences".into()))?;
    let byok = raw.byok.map(|byok| ByokConfig {
        preset: byok.preset,
        base_url: byok.base_url,
        model: byok.model,
    });
    Ok(BackupSnapshot {
        exported_at: raw.exported_at.0,
        reminders,
        rules,
        occurrences,
        quiet_hours,
        preferences,
        byok,
    })
}

fn raw_reminder(reminder: &Reminder) -> RawReminder {
    RawReminder {
        id: reminder.id.clone(),
        title: reminder.title.clone(),
        notes: reminder.notes.clone(),
        kind: reminder.kind,
        state: reminder.state,
        alert_mode: reminder.alert_mode,
        sticky: reminder.sticky as i32,
        scheduled_at: BulkInt(reminder.scheduled_at),
        next_occurrence_at: reminder.next_occurrence_at.map(BulkInt),
        snoozed_until: reminder.snoozed_until.map(BulkInt),
        timezone_anchor: reminder.timezone_anchor,
        utc_offset_minutes: reminder.utc_offset_minutes,
        missed_count: reminder.missed_count,
        follow_up_nag_minutes: reminder.follow_up_nag_minutes,
        follow_up_nag_max_count: reminder.follow_up_nag_max_count,
        nags_sent_count: reminder.nags_sent_count,
        next_nag_at: reminder.next_nag_at.map(BulkInt),
        alarm_ringing: reminder.alarm_ringing as i32,
        deleted_at: reminder.deleted_at.map(BulkInt),
        pre_delete_state: reminder.pre_delete_state,
        created_at: BulkInt(reminder.created_at),
        updated_at: BulkInt(reminder.updated_at),
    }
}

fn reminder_from(raw: RawReminder) -> Reminder {
    Reminder {
        id: raw.id,
        title: raw.title,
        notes: raw.notes,
        kind: raw.kind,
        state: raw.state,
        alert_mode: raw.alert_mode,
        sticky: raw.sticky != 0,
        scheduled_at: raw.scheduled_at.0,
        next_occurrence_at: raw.next_occurrence_at.map(|v| v.0),
        snoozed_until: raw.snoozed_until.map(|v| v.0),
        timezone_anchor: raw.timezone_anchor,
        utc_offset_minutes: raw.utc_offset_minutes,
        missed_count: raw.missed_count,
        follow_up_nag_minutes: raw.follow_up_nag_minutes,
        follow_up_nag_max_count: raw.follow_up_nag_max_count,
        nags_sent_count: raw.nags_sent_count,
        next_nag_at: raw.next_nag_at.map(|v| v.0),
        alarm_ringing: raw.alarm_ringing != 0,
        deleted_at: raw.deleted_at.map(|v| v.0),
        pre_delete_state: raw.pre_delete_state,
        created_at: raw.created_at.0,
        updated_at: raw.updated_at.0,
    }
}

fn raw_rule(rule: &ScheduleRule) -> RawRule {
    RawRule {
        reminder_id: rule.reminder_id.clone(),
        interval_value: rule.interval_value,
        interval_unit: rule.interval_unit,
        anchor_mode: rule.anchor_mode,
        active_hours_start: rule.active_hours_start,
        active_hours_end: rule.active_hours_end,
        weekdays_mask: rule.weekdays_mask,
        end_at: rule.end_at.map(BulkInt),
        max_occurrences: rule.max_occurrences,
        issued_occurrences: rule.issued_occurrences,
    }
}

fn rule_from(raw: RawRule) -> ScheduleRule {
    ScheduleRule {
        reminder_id: raw.reminder_id,
        interval_value: raw.interval_value,
        interval_unit: raw.interval_unit,
        anchor_mode: raw.anchor_mode,
        active_hours_start: raw.active_hours_start,
        active_hours_end: raw.active_hours_end,
        weekdays_mask: raw.weekdays_mask,
        end_at: raw.end_at.map(|v| v.0),
        max_occurrences: raw.max_occurrences,
        issued_occurrences: raw.issued_occurrences,
    }
}

fn raw_occurrence(occurrence: &Occurrence) -> RawOccurrence {
    RawOccurrence {
        id: occurrence.id.clone(),
        reminder_id: occurrence.reminder_id.clone(),
        scheduled_for: BulkInt(occurrence.scheduled_for),
        fired_at: BulkInt(occurrence.fired_at),
        resolved_at: occurrence.resolved_at.map(BulkInt),
        resolution: occurrence.resolution,
        missed_count: occurrence.missed_count,
    }
}

fn occurrence_from(
    raw: RawOccurrence,
    known: &std::collections::BTreeSet<&str>,
) -> Result<Occurrence, BackupError> {
    if !known.contains(raw.reminder_id.as_str()) {
        return Err(BackupError::UnknownReminder(raw.reminder_id));
    }
    Ok(Occurrence {
        id: raw.id,
        reminder_id: raw.reminder_id,
        scheduled_for: raw.scheduled_for.0,
        fired_at: raw.fired_at.0,
        resolved_at: raw.resolved_at.map(|v| v.0),
        resolution: raw.resolution,
        missed_count: raw.missed_count,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const NINE: Millis = 9 * crate::time::MINUTE_MS;

    fn snapshot() -> BackupSnapshot {
        let mut reminder = Reminder::new_one_shot("r1", "Take pills", NINE, 480, NINE).unwrap();
        reminder.notes = Some("With water".into());
        reminder.alert_mode = AlertMode::Alarm;
        reminder.sticky = true;
        reminder.missed_count = 2;
        BackupSnapshot {
            exported_at: NINE,
            reminders: vec![reminder],
            rules: vec![ScheduleRule {
                reminder_id: "r1".into(),
                interval_value: 2,
                interval_unit: IntervalUnit::Days,
                anchor_mode: AnchorMode::FixedClock,
                active_hours_start: Some(480),
                active_hours_end: Some(1260),
                weekdays_mask: Some(0b1_1111),
                end_at: None,
                max_occurrences: Some(10),
                issued_occurrences: 3,
            }],
            occurrences: vec![Occurrence {
                id: "o1".into(),
                reminder_id: "r1".into(),
                scheduled_for: NINE,
                fired_at: NINE + 1000,
                resolved_at: None,
                resolution: None,
                missed_count: 1,
            }],
            quiet_hours: QuietHours {
                enabled: true,
                start_minutes: 23 * 60,
                end_minutes: 7 * 60,
                ..QuietHours::default()
            },
            preferences: Preferences::default(),
            byok: Some(ByokConfig {
                preset: ByokPreset::Openai,
                base_url: "https://api.openai.com/v1".into(),
                model: "gpt-4o-mini".into(),
            }),
        }
    }

    #[test]
    fn round_trips_every_field() {
        let original = snapshot();
        let decoded = decode(&encode(&original)).unwrap();
        assert_eq!(decoded, original);
    }

    #[test]
    fn writes_the_flutter_key_names() {
        let json = encode(&snapshot());
        for key in [
            "\"schemaVersion\": 1",
            "\"exportedAt\"",
            "\"scheduleRules\"",
            "\"quietHours\"",
            "\"alarm_ringing\"",
            "\"follow_up_nag_max_count\"",
            "\"defaultFollowUpNagMaxCount\"",
            "\"normalAndNagBehavior\"",
        ] {
            assert!(json.contains(key), "missing {key} in {json}");
        }
    }

    #[test]
    fn reads_a_flutter_written_document() {
        let json = r#"{
          "schemaVersion": 1,
          "exportedAt": 1000,
          "reminders": [{
            "id": "r1", "title": "Walk", "notes": null, "kind": "one_shot_datetime",
            "state": "scheduled", "alert_mode": "normal", "sticky": 0,
            "scheduled_at": 540000, "next_occurrence_at": 540000, "snoozed_until": null,
            "timezone_anchor": "wall_clock", "utc_offset_minutes": 480, "missed_count": 0,
            "follow_up_nag_minutes": null, "follow_up_nag_max_count": 10, "nags_sent_count": 0,
            "next_nag_at": null, "alarm_ringing": 0, "deleted_at": null,
            "pre_delete_state": null, "created_at": 1, "updated_at": 2
          }],
          "scheduleRules": [],
          "occurrences": [],
          "quietHours": {"enabled": false, "startMinutes": 1380, "endMinutes": 450, "alarmBehavior": "downgrade_to_silent", "normalAndNagBehavior": "post_silently_and_pause_nags"},
          "preferences": {"palette": "muted_amber", "defaultAlertMode": "normal", "defaultStickyForNormal": false, "defaultStickyForAlarm": false, "defaultFollowUpNagMaxCount": 10, "selectedChime": "classic_beep", "vibrationOnly": false, "maskLockScreen": false}
        }"#;
        let decoded = decode(json).unwrap();
        assert_eq!(decoded.reminders[0].title, "Walk");
        assert_eq!(decoded.reminders[0].utc_offset_minutes, 480);
        assert_eq!(decoded.quiet_hours.end_minutes, 450);
    }

    #[test]
    fn rejects_other_schema_versions() {
        let json = encode(&snapshot()).replace("\"schemaVersion\": 1", "\"schemaVersion\": 2");
        assert_eq!(decode(&json), Err(BackupError::UnsupportedVersion(2)));
    }

    #[test]
    fn rejects_occurrences_without_a_reminder() {
        let mut original = snapshot();
        original.occurrences[0].reminder_id = "ghost".into();
        assert_eq!(decode(&encode(&original)), Err(BackupError::UnknownReminder("ghost".into())));
    }

    #[test]
    fn rejects_malformed_json_without_panicking() {
        assert!(matches!(decode("{"), Err(BackupError::InvalidJson(_))));
        assert!(matches!(decode("[]"), Err(BackupError::InvalidJson(_))));
    }

    #[test]
    fn omits_byok_when_empty() {
        let mut original = snapshot();
        original.byok = None;
        assert!(!encode(&original).contains("byokConfig"));
    }
}
