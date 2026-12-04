//! Ticket #29: the policy the Android module follows. Exact alarms only when
//! the phone grants them, one alarm per reminder under a generation token,
//! a shutdown after sixty seconds, shade actions, and the recovery pass that
//! re-arms everything after a reboot or an update.
//!
//! Everything here is pure so it can be tested without a device; the Kotlin
//! module is a thin caller.

use crate::model::{Reminder, ReminderState, ScheduleRule};
use crate::schedule::next_after;
use crate::time::{Millis, MINUTE_MS};

/// A ringing reminder goes quiet after a minute even when sticky.
pub const AUTO_SILENCE_MS: Millis = MINUTE_MS;
/// Two fires closer than this are one alarm delivered twice.
pub const BURST_WINDOW_MS: Millis = 1_500;
/// A reminder that came due while the phone was off is re-armed this far ahead.
pub const GRACE_MS: Millis = 5 * MINUTE_MS;
/// What the lock screen shows when the content is masked.
pub const PUBLIC_SUMMARY: &str = "1 Reminder Due";

pub const SNOOZE_SHORT_MS: Millis = 15 * MINUTE_MS;

/// The permissions a Play build may ask for, and the ones it may not.
pub const REQUIRED_PERMISSIONS: &[&str] = &[
    "POST_NOTIFICATIONS",
    "SCHEDULE_EXACT_ALARM",
    "RECEIVE_BOOT_COMPLETED",
    "WAKE_LOCK",
    "VIBRATE",
    "FOREGROUND_SERVICE",
    "FOREGROUND_SERVICE_MEDIA_PLAYBACK",
];
/// Declared in the manifest, but asked for the first time the feature is used.
pub const RUNTIME_PERMISSIONS: &[&str] = &["RECORD_AUDIO"];
pub const FORBIDDEN_PERMISSIONS: &[&str] = &[
    "USE_EXACT_ALARM",
    "USE_FULL_SCREEN_INTENT",
    "FOREGROUND_SERVICE_SPECIAL_USE",
    "SYSTEM_ALERT_WINDOW",
];

/// Which alarm API the module may call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AlarmWindow {
    Exact,
    Inexact { slack_ms: Millis },
}

pub fn window(exact_granted: bool) -> AlarmWindow {
    if exact_granted {
        AlarmWindow::Exact
    } else {
        AlarmWindow::Inexact {
            slack_ms: 10 * MINUTE_MS,
        }
    }
}

/// One generation per reminder. Re-arming bumps it, so an intent from an
/// older arm can never fire into the slot the reminder now owns.
#[derive(Debug, Clone, Default)]
pub struct ArmState {
    generation: u64,
}

impl ArmState {
    pub fn new() -> Self {
        Self { generation: 0 }
    }

    pub fn rearm(&mut self) -> u64 {
        self.generation += 1;
        self.generation
    }

    pub fn current(&self) -> u64 {
        self.generation
    }

    pub fn accepts(&self, token: u64) -> bool {
        token == self.generation
    }
}

/// Guards against the same reminder ringing twice in a burst.
#[derive(Debug, Clone)]
pub struct BurstGuard {
    window: Millis,
    last: Option<Millis>,
}

impl BurstGuard {
    pub fn new() -> Self {
        Self {
            window: BURST_WINDOW_MS,
            last: None,
        }
    }

    pub fn accepts(&mut self, now: Millis) -> bool {
        match self.last {
            Some(last) if now.saturating_sub(last) < self.window => false,
            _ => {
                self.last = Some(now);
                true
            }
        }
    }
}

pub fn silence_deadline(fired_at: Millis) -> Millis {
    fired_at.saturating_add(AUTO_SILENCE_MS)
}

pub fn should_silence(fired_at: Millis, now: Millis) -> bool {
    now >= silence_deadline(fired_at)
}

/// The three buttons the shade shows, in one vocabulary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShadeAction {
    Done,
    Snooze(Millis),
    Stop,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShadeOutcome {
    Completed,
    Snoozed(Millis),
    Stopped,
}

impl ShadeAction {
    pub fn parse(label: &str) -> Option<Self> {
        let text = label.trim().to_ascii_lowercase();
        match text.as_str() {
            "done" => Some(ShadeAction::Done),
            "stop" => Some(ShadeAction::Stop),
            "snooze 15 min" | "snooze 15 minutes" | "snooze 15m" => {
                Some(ShadeAction::Snooze(SNOOZE_SHORT_MS))
            }
            "snooze 1 hour" | "snooze 1 h" | "snooze 1h" => {
                Some(ShadeAction::Snooze(crate::time::HOUR_MS))
            }
            _ => None,
        }
    }

    pub fn apply(self, reminder: &mut Reminder, now: Millis) -> ShadeOutcome {
        reminder.alarm_ringing = false;
        match self {
            ShadeAction::Done => {
                reminder.complete(now);
                ShadeOutcome::Completed
            }
            ShadeAction::Stop => {
                reminder.updated_at = now;
                ShadeOutcome::Stopped
            }
            ShadeAction::Snooze(pause) => {
                let until = now.saturating_add(pause);
                if reminder.snooze(until, now).is_ok() {
                    ShadeOutcome::Snoozed(until)
                } else {
                    ShadeOutcome::Stopped
                }
            }
        }
    }
}

/// Why the module re-arms every alarm.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Recovery {
    BootCompleted,
    PackageReplaced,
    TimeChanged,
    TimezoneChanged,
    ExactAlarmGranted,
}

/// One alarm the module must hold, with the token that proves it is current.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlarmSlot {
    pub reminder_id: String,
    pub trigger_at: Millis,
    pub generation: u64,
}

/// The recovery pass: every live reminder gets exactly one future slot, the
/// soonest first, and a reminder that fell due while the phone was off keeps
/// a grace window instead of disappearing.
pub fn recovery_plan(
    reminders: &[Reminder],
    rules: &[ScheduleRule],
    now: Millis,
    first_generation: u64,
) -> Vec<AlarmSlot> {
    let mut slots: Vec<AlarmSlot> = Vec::new();
    for reminder in reminders
        .iter()
        .filter(|reminder| reminder.is_live() && reminder.state != ReminderState::Completed)
    {
        let trigger_at = match reminder.state {
            ReminderState::Snoozed => reminder
                .snoozed_until
                .map(|until| until.max(now.saturating_add(1)))
                .unwrap_or_else(|| now.saturating_add(1)),
            _ => match rules.iter().find(|rule| rule.reminder_id == reminder.id) {
                Some(rule) => next_after(reminder, rule, now)
                    .unwrap_or_else(|| now.saturating_add(GRACE_MS)),
                None => reminder
                    .due_at()
                    .filter(|at| *at > now)
                    .unwrap_or_else(|| now.saturating_add(GRACE_MS)),
            },
        };
        if slots
            .iter()
            .any(|slot| slot.reminder_id == reminder.id && slot.trigger_at == trigger_at)
        {
            continue;
        }
        slots.push(AlarmSlot {
            reminder_id: reminder.id.clone(),
            trigger_at,
            generation: first_generation + slots.len() as u64,
        });
    }
    slots.sort_by_key(|slot| (slot.trigger_at, slot.reminder_id.clone()));
    for (index, slot) in slots.iter_mut().enumerate() {
        slot.generation = first_generation + index as u64;
    }
    slots
}

/// Alarms the phone still holds for reminders that are no longer live.
pub fn stale_ids(held: &[String], slots: &[AlarmSlot]) -> Vec<String> {
    held
        .iter()
        .filter(|id| !slots.iter().any(|slot| &slot.reminder_id == *id))
        .cloned()
        .collect()
}

/// What the lock screen may print.
pub fn lock_screen_text(show_details: bool, title: &str) -> String {
    if show_details {
        title.to_string()
    } else {
        PUBLIC_SUMMARY.to_string()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermissionFinding {
    Missing(&'static str),
    Forbidden(&'static str),
}

pub fn permission_audit(manifest: &str) -> Vec<PermissionFinding> {
    let mut findings = Vec::new();
    for name in REQUIRED_PERMISSIONS {
        if !manifest.contains(&format!("android.permission.{name}")) {
            findings.push(PermissionFinding::Missing(name));
        }
    }
    for name in FORBIDDEN_PERMISSIONS {
        if manifest.contains(&format!("android.permission.{name}")) {
            findings.push(PermissionFinding::Forbidden(name));
        }
    }
    findings
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Reminder, ReminderState};

    const NOW: Millis = 1_800_000_000_000;

    fn one_shot(id: &str, due: Millis) -> Reminder {
        Reminder::new_one_shot(id, "Take the bins out", due, 480, NOW - 60_000).unwrap()
    }

    #[test]
    fn a_denied_exact_alarm_falls_back_to_an_inexact_window() {
        assert_eq!(window(true), AlarmWindow::Exact);
        assert!(matches!(window(false), AlarmWindow::Inexact { .. }));
    }

    #[test]
    fn a_rearm_invalidates_the_intent_from_before_it() {
        let mut arm = ArmState::new();
        let first = arm.rearm();
        assert!(arm.accepts(first));
        let second = arm.rearm();
        assert!(!arm.accepts(first));
        assert!(arm.accepts(second));
        assert_eq!(arm.current(), second);
    }

    #[test]
    fn a_burst_is_delivered_once_then_accepted_after_the_window() {
        let mut guard = BurstGuard::new();
        assert!(guard.accepts(NOW));
        assert!(!guard.accepts(NOW + 400));
        assert!(guard.accepts(NOW + BURST_WINDOW_MS));
    }

    #[test]
    fn a_ringing_reminder_silences_after_a_minute() {
        assert!(!should_silence(NOW, NOW + AUTO_SILENCE_MS - 1));
        assert!(should_silence(NOW, NOW + AUTO_SILENCE_MS));
    }

    #[test]
    fn shade_actions_done_snooze_and_stop() {
        assert_eq!(ShadeAction::parse("Done"), Some(ShadeAction::Done));
        assert_eq!(
            ShadeAction::parse("Snooze 15 min"),
            Some(ShadeAction::Snooze(SNOOZE_SHORT_MS))
        );
        assert_eq!(
            ShadeAction::parse("snooze 1 hour"),
            Some(ShadeAction::Snooze(crate::time::HOUR_MS))
        );
        assert_eq!(ShadeAction::parse("Stop"), Some(ShadeAction::Stop));
        assert_eq!(ShadeAction::parse("Maybe"), None);

        let mut done = one_shot("rem-1", NOW);
        done.alarm_ringing = true;
        assert_eq!(ShadeAction::Done.apply(&mut done, NOW), ShadeOutcome::Completed);
        assert_eq!(done.state, ReminderState::Completed);
        assert!(!done.alarm_ringing);

        let mut snoozed = one_shot("rem-2", NOW);
        snoozed.alarm_ringing = true;
        assert_eq!(
            ShadeAction::Snooze(SNOOZE_SHORT_MS).apply(&mut snoozed, NOW),
            ShadeOutcome::Snoozed(NOW + SNOOZE_SHORT_MS)
        );
        assert_eq!(snoozed.state, ReminderState::Snoozed);
        assert_eq!(snoozed.snoozed_until, Some(NOW + SNOOZE_SHORT_MS));

        let mut stopped = one_shot("rem-3", NOW);
        stopped.alarm_ringing = true;
        assert_eq!(ShadeAction::Stop.apply(&mut stopped, NOW), ShadeOutcome::Stopped);
        assert!(!stopped.alarm_ringing);
        assert_eq!(stopped.state, ReminderState::Scheduled);
    }

    #[test]
    fn recovery_keeps_a_future_alarm_and_gives_a_missed_one_a_grace_window() {
        let reminders = vec![
            one_shot("future", NOW + 10 * MINUTE_MS),
            one_shot("missed", NOW - 30 * MINUTE_MS),
        ];
        let slots = recovery_plan(&reminders, &[], NOW, 100);
        assert_eq!(slots.len(), 2);
        assert_eq!(slots[0].trigger_at, NOW + GRACE_MS);
        assert_eq!(slots[0].generation, 100);
        assert_eq!(slots[1].trigger_at, NOW + 10 * MINUTE_MS);
        assert_eq!(slots[1].generation, 101);
    }

    #[test]
    fn recovery_skips_trashed_and_completed_rows_and_repeats_the_rule() {
        let mut trashed = one_shot("trashed", NOW + MINUTE_MS);
        trashed.soft_delete(NOW);
        let mut done = one_shot("done", NOW + MINUTE_MS);
        done.complete(NOW);
        let repeating = Reminder::new_one_shot("daily", "Stretch", NOW + 60_000, 480, NOW - 1000)
            .unwrap();
        let rule = ScheduleRule {
            reminder_id: "daily".into(),
            interval_value: 1,
            interval_unit: crate::model::IntervalUnit::Days,
            anchor_mode: crate::model::AnchorMode::FixedClock,
            active_hours_start: None,
            active_hours_end: None,
            weekdays_mask: None,
            end_at: None,
            max_occurrences: None,
            issued_occurrences: 0,
        };
        let mut daily = repeating;
        daily.kind = crate::model::ReminderKind::Recurring;
        daily.next_occurrence_at = Some(NOW - 60_000);
        let slots = recovery_plan(&[trashed, done, daily], &[rule], NOW, 1);
        assert_eq!(slots.len(), 1);
        assert_eq!(slots[0].reminder_id, "daily");
        assert!(slots[0].trigger_at > NOW);
    }

    #[test]
    fn a_held_alarm_with_no_live_reminder_is_cancelled() {
        let slots = vec![AlarmSlot {
            reminder_id: "keep".into(),
            trigger_at: NOW,
            generation: 4,
        }];
        let held = vec!["keep".to_string(), "gone".to_string()];
        assert_eq!(stale_ids(&held, &slots), vec!["gone".to_string()]);
    }

    #[test]
    fn the_lock_screen_hides_the_title_when_masking() {
        assert_eq!(lock_screen_text(false, "Pay the gas bill"), PUBLIC_SUMMARY);
        assert_eq!(lock_screen_text(true, "Pay the gas bill"), "Pay the gas bill");
    }

    #[test]
    fn the_manifest_audit_flags_forbidden_permissions_and_missing_ones() {
        let compliant = REQUIRED_PERMISSIONS
            .iter()
            .map(|name| format!("<uses-permission android:name=\"android.permission.{name}\"/>"))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(permission_audit(&compliant).is_empty());

        let lax = format!(
            "{compliant}\n<uses-permission android:name=\"android.permission.USE_EXACT_ALARM\"/>"
        );
        assert_eq!(
            permission_audit(&lax),
            vec![PermissionFinding::Forbidden("USE_EXACT_ALARM")]
        );

        let thin = "<uses-permission android:name=\"android.permission.POST_NOTIFICATIONS\"/>";
        let findings = permission_audit(thin);
        assert_eq!(findings.len(), REQUIRED_PERMISSIONS.len() - 1);
        assert!(findings
            .iter()
            .all(|finding| matches!(finding, PermissionFinding::Missing(_))));
    }

    #[test]
    fn the_play_data_safety_inventory_names_only_permissions_this_policy_allows() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../docs/play-store/data-safety-inventory.md"
        );
        let doc = std::fs::read_to_string(path)
            .unwrap_or_else(|error| panic!("the data safety inventory must be readable: {error}"));
        let known = REQUIRED_PERMISSIONS
            .iter()
            .chain(RUNTIME_PERMISSIONS.iter())
            .copied()
            .collect::<Vec<_>>();
        let mut named = 0;
        for cell in doc.split('`').skip(1).step_by(2) {
            for part in cell.split(['/', ',', ' ']) {
                let name = part.trim().trim_start_matches("android.permission.");
                let permission_shaped = name.chars().all(|c| c.is_ascii_uppercase() || c == '_')
                    && (name.contains('_') || name == "VIBRATE");
                if !permission_shaped {
                    continue;
                }
                named += 1;
                assert!(
                    known.contains(&name),
                    "the inventory names {name}, which the alarm policy does not allow"
                );
            }
        }
        assert!(named >= 4, "the inventory must name its permissions: saw {named}");
        for forbidden in FORBIDDEN_PERMISSIONS {
            assert!(
                !doc.contains(forbidden),
                "the inventory must not promise {forbidden}"
            );
        }
    }
}
