//! The reminder domain, with storage keys shared with the Flutter app so a
//! Backup v1 file written by either side imports on the other.

use serde::{Deserialize, Serialize};

use crate::time::Millis;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReminderKind {
    OneShotDatetime,
    Countdown,
    Recurring,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReminderState {
    Scheduled,
    Due,
    Snoozed,
    Completed,
    Archived,
    Deleted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AlertMode {
    Normal,
    Alarm,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TimezoneAnchor {
    WallClock,
    UtcInstant,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IntervalUnit {
    Minutes,
    Hours,
    Days,
    Weeks,
    Months,
}

impl IntervalUnit {
    pub fn step_millis(self, value: u32) -> Option<Millis> {
        let unit = match self {
            IntervalUnit::Minutes => crate::time::MINUTE_MS,
            IntervalUnit::Hours => crate::time::HOUR_MS,
            IntervalUnit::Days => crate::time::DAY_MS,
            IntervalUnit::Weeks => 7 * crate::time::DAY_MS,
            IntervalUnit::Months => return None,
        };
        Some(unit * value as i64)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AnchorMode {
    FixedClock,
    AfterCompletion,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OccurrenceResolution {
    Completed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RetroPalette {
    MutedAmber,
    SagePhosphor,
    SlateIce,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BuiltInChime {
    ClassicBeep,
    SoftPulse,
    PhosphorBell,
    RetroRadar,
}

/// Bitmask helpers matching `DateTime.weekday` (1 = Monday .. 7 = Sunday).
pub fn weekday_bit(weekday: u32) -> u32 {
    1 << (weekday.clamp(1, 7) - 1)
}

pub fn mask_contains(mask: u32, weekday: u32) -> bool {
    mask & weekday_bit(weekday) != 0
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Reminder {
    pub id: String,
    pub title: String,
    pub notes: Option<String>,
    pub kind: ReminderKind,
    pub state: ReminderState,
    pub alert_mode: AlertMode,
    pub sticky: bool,
    pub scheduled_at: Millis,
    pub next_occurrence_at: Option<Millis>,
    pub snoozed_until: Option<Millis>,
    pub timezone_anchor: TimezoneAnchor,
    pub utc_offset_minutes: i32,
    pub missed_count: u32,
    pub follow_up_nag_minutes: Option<u32>,
    pub follow_up_nag_max_count: u32,
    pub nags_sent_count: u32,
    pub next_nag_at: Option<Millis>,
    pub alarm_ringing: bool,
    pub deleted_at: Option<Millis>,
    pub pre_delete_state: Option<ReminderState>,
    pub created_at: Millis,
    pub updated_at: Millis,
}

pub const DEFAULT_FOLLOW_UP_NAG_MAX_COUNT: u32 = 10;

impl Reminder {
    pub fn title_is_valid(title: &str) -> bool {
        !title.trim().is_empty() && title.chars().count() <= 200
    }

    pub fn new_one_shot(
        id: impl Into<String>,
        title: impl Into<String>,
        trigger_at: Millis,
        utc_offset_minutes: i32,
        now: Millis,
    ) -> Result<Self, ModelError> {
        let title = title.into();
        if !Self::title_is_valid(&title) {
            return Err(ModelError::InvalidTitle);
        }
        Ok(Self {
            id: id.into(),
            title: title.trim().to_string(),
            notes: None,
            kind: ReminderKind::OneShotDatetime,
            state: ReminderState::Scheduled,
            alert_mode: AlertMode::Normal,
            sticky: false,
            scheduled_at: trigger_at,
            next_occurrence_at: Some(trigger_at),
            snoozed_until: None,
            timezone_anchor: TimezoneAnchor::WallClock,
            utc_offset_minutes,
            missed_count: 0,
            follow_up_nag_minutes: None,
            follow_up_nag_max_count: DEFAULT_FOLLOW_UP_NAG_MAX_COUNT,
            nags_sent_count: 0,
            next_nag_at: None,
            alarm_ringing: false,
            deleted_at: None,
            pre_delete_state: None,
            created_at: now,
            updated_at: now,
        })
    }

    pub fn new_countdown(
        id: impl Into<String>,
        title: impl Into<String>,
        duration_minutes: u32,
        now: Millis,
        utc_offset_minutes: i32,
    ) -> Result<Self, ModelError> {
        if duration_minutes == 0 {
            return Err(ModelError::InvalidCountdown);
        }
        let mut reminder = Self::new_one_shot(id, title, now + duration_minutes as i64 * 60_000, utc_offset_minutes, now)?;
        reminder.kind = ReminderKind::Countdown;
        Ok(reminder)
    }

    pub fn is_live(&self) -> bool {
        self.deleted_at.is_none()
            && !matches!(self.state, ReminderState::Deleted | ReminderState::Archived)
    }

    pub fn snooze(&mut self, until: Millis, now: Millis) -> Result<(), ModelError> {
        if until <= now {
            return Err(ModelError::SnoozeInThePast);
        }
        self.state = ReminderState::Snoozed;
        self.snoozed_until = Some(until);
        self.next_occurrence_at = Some(until);
        self.updated_at = now;
        Ok(())
    }

    pub fn complete(&mut self, now: Millis) {
        self.state = ReminderState::Completed;
        self.alarm_ringing = false;
        self.next_nag_at = None;
        self.snoozed_until = None;
        self.updated_at = now;
    }

    pub fn archive(&mut self, now: Millis) {
        self.state = ReminderState::Archived;
        self.alarm_ringing = false;
        self.next_nag_at = None;
        self.updated_at = now;
    }

    pub fn soft_delete(&mut self, now: Millis) {
        if self.deleted_at.is_none() {
            self.pre_delete_state = Some(self.state);
        }
        self.state = ReminderState::Deleted;
        self.deleted_at = Some(now);
        self.updated_at = now;
    }

    pub fn restore(&mut self, now: Millis) {
        self.state = self.pre_delete_state.unwrap_or(ReminderState::Scheduled);
        self.deleted_at = None;
        self.pre_delete_state = None;
        self.updated_at = now;
    }

    /// The instant this reminder should alert, honouring snooze.
    pub fn due_at(&self) -> Option<Millis> {
        self.snoozed_until.or(self.next_occurrence_at).or(Some(self.scheduled_at))
    }

    /// True when the reminder is due at or before `now` and has not been resolved.
    pub fn is_due(&self, now: Millis) -> bool {
        matches!(self.state, ReminderState::Scheduled | ReminderState::Snoozed | ReminderState::Due)
            && self.due_at().is_some_and(|at| at <= now)
    }

    /// Sticky reminders keep their alarm ringing until dismissed.
    pub fn keeps_ringing(&self, now: Millis) -> bool {
        self.sticky && self.alarm_ringing && self.is_due(now)
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ScheduleRule {
    pub reminder_id: String,
    pub interval_value: u32,
    pub interval_unit: IntervalUnit,
    pub anchor_mode: AnchorMode,
    pub active_hours_start: Option<u32>,
    pub active_hours_end: Option<u32>,
    pub weekdays_mask: Option<u32>,
    pub end_at: Option<Millis>,
    pub max_occurrences: Option<u32>,
    pub issued_occurrences: u32,
}

impl ScheduleRule {
    pub fn validate(&self) -> Result<(), ModelError> {
        if self.interval_value == 0 {
            return Err(ModelError::InvalidInterval);
        }
        if let (Some(start), Some(end)) = (self.active_hours_start, self.active_hours_end) {
            if start >= 24 * 60 || end > 24 * 60 {
                return Err(ModelError::InvalidActiveHours);
            }
            if start == end {
                return Err(ModelError::InvalidActiveHours);
            }
        }
        if self.weekdays_mask.is_some_and(|mask| mask & 0b111_1111 == 0) {
            return Err(ModelError::InvalidWeekdays);
        }
        if self.max_occurrences == Some(0) {
            return Err(ModelError::InvalidInterval);
        }
        Ok(())
    }

    pub fn exhausted(&self) -> bool {
        self.max_occurrences.is_some_and(|max| self.issued_occurrences >= max)
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct Occurrence {
    pub id: String,
    pub reminder_id: String,
    pub scheduled_for: Millis,
    pub fired_at: Millis,
    pub resolved_at: Option<Millis>,
    pub resolution: Option<OccurrenceResolution>,
    pub missed_count: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuietAlarmBehavior {
    DowngradeToSilent,
    RingNormally,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuietNormalAndNagBehavior {
    PostSilentlyAndPauseNags,
    DeferToEnd,
    Skip,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
pub struct QuietHours {
    pub enabled: bool,
    pub start_minutes: u32,
    pub end_minutes: u32,
    pub alarm_behavior: QuietAlarmBehavior,
    pub normal_and_nag_behavior: QuietNormalAndNagBehavior,
}

impl Default for QuietHours {
    fn default() -> Self {
        Self {
            enabled: false,
            start_minutes: 23 * 60,
            end_minutes: 7 * 60 + 30,
            alarm_behavior: QuietAlarmBehavior::DowngradeToSilent,
            normal_and_nag_behavior: QuietNormalAndNagBehavior::PostSilentlyAndPauseNags,
        }
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq)]
pub struct Preferences {
    pub palette: RetroPalette,
    pub default_alert_mode: AlertMode,
    pub default_sticky_for_normal: bool,
    pub default_sticky_for_alarm: bool,
    pub default_follow_up_nag_max_count: u32,
    pub selected_chime: BuiltInChime,
    pub vibration_only: bool,
    pub mask_lock_screen: bool,
}

impl Default for Preferences {
    fn default() -> Self {
        Self {
            palette: RetroPalette::MutedAmber,
            default_alert_mode: AlertMode::Normal,
            default_sticky_for_normal: false,
            default_sticky_for_alarm: false,
            default_follow_up_nag_max_count: DEFAULT_FOLLOW_UP_NAG_MAX_COUNT,
            selected_chime: BuiltInChime::ClassicBeep,
            vibration_only: false,
            mask_lock_screen: false,
        }
    }
}

impl Preferences {
    pub fn default_sticky_for(&self, mode: AlertMode) -> bool {
        match mode {
            AlertMode::Alarm => self.default_sticky_for_alarm,
            AlertMode::Normal => self.default_sticky_for_normal,
        }
    }

    pub fn validate(&self) -> Result<(), ModelError> {
        if self.default_follow_up_nag_max_count < 1 {
            return Err(ModelError::InvalidNagMaxCount);
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ByokPreset {
    Openai,
    Anthropic,
    Openrouter,
    Custom,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct ByokConfig {
    pub preset: ByokPreset,
    pub base_url: String,
    pub model: String,
}

impl ByokConfig {
    pub fn has_any_value(&self) -> bool {
        !self.base_url.trim().is_empty() || !self.model.trim().is_empty()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelError {
    InvalidTitle,
    InvalidCountdown,
    InvalidInterval,
    InvalidActiveHours,
    InvalidWeekdays,
    InvalidNagMaxCount,
    SnoozeInThePast,
    UnknownReminder,
}

impl std::fmt::Display for ModelError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let text = match self {
            ModelError::InvalidTitle => "A reminder needs a title of 1 to 200 characters",
            ModelError::InvalidCountdown => "A countdown needs a positive duration",
            ModelError::InvalidInterval => "A repeat interval must be at least one",
            ModelError::InvalidActiveHours => "Active hours must name a non-empty window",
            ModelError::InvalidWeekdays => "A weekday repeat needs at least one day",
            ModelError::InvalidNagMaxCount => "Follow-up nag limit must be at least one",
            ModelError::SnoozeInThePast => "Snooze must land in the future",
            ModelError::UnknownReminder => "That reminder no longer exists",
        };
        f.write_str(text)
    }
}

impl std::error::Error for ModelError {}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: Millis = 1_700_000_000_000;

    #[test]
    fn one_shot_validates_its_title() {
        assert!(Reminder::new_one_shot("a", "  ", NOW, 0, NOW).is_err());
        assert!(Reminder::new_one_shot("a", "Pay rent", NOW, 0, NOW).is_ok());
        assert!(Reminder::new_one_shot("a", "x".repeat(201), NOW, 0, NOW).is_err());
    }

    #[test]
    fn countdown_schedules_its_duration() {
        let reminder = Reminder::new_countdown("c", "Pasta", 12, NOW, 0).unwrap();
        assert_eq!(reminder.kind, ReminderKind::Countdown);
        assert_eq!(reminder.scheduled_at, NOW + 12 * 60_000);
        assert!(Reminder::new_countdown("c", "Pasta", 0, NOW, 0).is_err());
    }

    #[test]
    fn snooze_moves_the_due_instant() {
        let mut reminder = Reminder::new_one_shot("a", "Tea", NOW + 1000, 0, NOW).unwrap();
        assert!(reminder.snooze(NOW - 1, NOW).is_err());
        reminder.snooze(NOW + 600_000, NOW).unwrap();
        assert_eq!(reminder.state, ReminderState::Snoozed);
        assert_eq!(reminder.due_at(), Some(NOW + 600_000));
    }

    #[test]
    fn soft_delete_keeps_the_previous_state() {
        let mut reminder = Reminder::new_one_shot("a", "Tea", NOW + 1000, 0, NOW).unwrap();
        reminder.complete(NOW);
        reminder.soft_delete(NOW + 1);
        assert_eq!(reminder.state, ReminderState::Deleted);
        assert!(!reminder.is_live());
        reminder.restore(NOW + 2);
        assert_eq!(reminder.state, ReminderState::Completed);
    }

    #[test]
    fn sticky_alarm_keeps_ringing_until_resolved() {
        let mut reminder = Reminder::new_one_shot("a", "Wake", NOW, 0, NOW).unwrap();
        reminder.alert_mode = AlertMode::Alarm;
        reminder.sticky = true;
        reminder.alarm_ringing = true;
        assert!(reminder.keeps_ringing(NOW + 5_000));
        reminder.complete(NOW + 6_000);
        assert!(!reminder.keeps_ringing(NOW + 7_000));
    }

    #[test]
    fn rule_validation_rejects_empty_windows() {
        let mut rule = ScheduleRule {
            reminder_id: "r".into(),
            interval_value: 1,
            interval_unit: IntervalUnit::Days,
            anchor_mode: AnchorMode::FixedClock,
            active_hours_start: Some(540),
            active_hours_end: Some(540),
            weekdays_mask: None,
            end_at: None,
            max_occurrences: None,
            issued_occurrences: 0,
        };
        assert_eq!(rule.validate(), Err(ModelError::InvalidActiveHours));
        rule.active_hours_end = Some(1080);
        assert!(rule.validate().is_ok());
        rule.weekdays_mask = Some(0);
        assert_eq!(rule.validate(), Err(ModelError::InvalidWeekdays));
    }
}
