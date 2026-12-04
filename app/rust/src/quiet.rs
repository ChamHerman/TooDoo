//! Quiet hours, follow-up nags and the unified alarm queue.

use crate::model::{
    AlertMode, QuietAlarmBehavior, QuietHours, QuietNormalAndNagBehavior, Reminder, ReminderState,
};
use crate::time::{self, Millis, DAY_MS, MINUTE_MS};

/// What delivery a reminder gets when it comes due.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivery {
    /// Ring with sound and vibration at this instant.
    Ring(Millis),
    /// Post the notification quietly at this instant.
    Silent(Millis),
    /// Hold the reminder until quiet hours end, then deliver normally.
    Deferred(Millis),
    /// Drop this occurrence entirely.
    Skipped,
}

impl QuietHours {
    /// True when `instant` falls inside the configured window.
    pub fn is_active_at(&self, instant: Millis, offset_minutes: i32) -> bool {
        if !self.enabled || self.start_minutes == self.end_minutes {
            return false;
        }
        let minute = time::minute_of_day(instant, offset_minutes);
        if self.start_minutes < self.end_minutes {
            minute >= self.start_minutes && minute < self.end_minutes
        } else {
            minute >= self.start_minutes || minute < self.end_minutes
        }
    }

    /// The next instant the quiet window closes.
    pub fn next_end_after(&self, instant: Millis, offset_minutes: i32) -> Millis {
        let day = time::day_index(instant, offset_minutes);
        let candidate = time::instant_of(day, self.end_minutes, offset_minutes);
        if candidate > instant {
            candidate
        } else {
            time::instant_of(day + 1, self.end_minutes, offset_minutes)
        }
    }

    /// Applies the quiet-hours policy to one reminder.
    pub fn delivery_for(&self, at: Millis, mode: AlertMode, offset_minutes: i32) -> Delivery {
        if !self.is_active_at(at, offset_minutes) {
            return Delivery::Ring(at);
        }
        match mode {
            AlertMode::Alarm => match self.alarm_behavior {
                QuietAlarmBehavior::DowngradeToSilent => Delivery::Silent(at),
                QuietAlarmBehavior::RingNormally => Delivery::Ring(at),
            },
            AlertMode::Normal => match self.normal_and_nag_behavior {
                QuietNormalAndNagBehavior::PostSilentlyAndPauseNags => Delivery::Silent(at),
                QuietNormalAndNagBehavior::DeferToEnd => {
                    Delivery::Deferred(self.next_end_after(at, offset_minutes))
                }
                QuietNormalAndNagBehavior::Skip => Delivery::Skipped,
            },
        }
    }

    /// Follow-up nags pause inside quiet hours; they resume when the window closes.
    pub fn nag_allowed_at(&self, at: Millis, offset_minutes: i32) -> bool {
        !self.is_active_at(at, offset_minutes)
    }
}

/// Plans follow-up nags after an occurrence fired at `fired_at`.
///
/// Nags stop at `max_count`, and any nag that would land inside quiet hours is
/// pushed past the window rather than waking the person.
pub fn nag_plan(
    fired_at: Millis,
    interval_minutes: u32,
    max_count: u32,
    quiet: &QuietHours,
    offset_minutes: i32,
    limit: Millis,
) -> Vec<Millis> {
    if interval_minutes == 0 || max_count == 0 {
        return Vec::new();
    }
    let mut nags = Vec::new();
    let mut cursor = fired_at;
    while nags.len() < max_count as usize {
        let mut at = cursor + interval_minutes as i64 * MINUTE_MS;
        if at > limit {
            break;
        }
        if quiet.is_active_at(at, offset_minutes) {
            at = quiet.next_end_after(at, offset_minutes);
            if at > limit {
                break;
            }
        }
        nags.push(at);
        cursor = at;
    }
    nags
}

/// Advances the nag counter for a reminder that just posted a follow-up nag.
pub fn record_nag(reminder: &mut Reminder, nag_at: Millis, next: Option<Millis>) {
    reminder.nags_sent_count = reminder.nags_sent_count.saturating_add(1);
    reminder.next_nag_at = next;
    reminder.updated_at = nag_at;
}

/// Why a reminder is in the alarm queue.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QueueReason {
    Due,
    SnoozeElapsed,
    MissedCoalesced,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueueItem {
    pub reminder_id: String,
    pub title: String,
    pub alert_mode: AlertMode,
    pub due_at: Millis,
    pub reason: QueueReason,
    pub missed_count: u32,
    pub sticky: bool,
}

/// One card in the unified queue: every item due in the same window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueueCard {
    pub window_start: Millis,
    pub items: Vec<QueueItem>,
}

impl QueueCard {
    pub fn done_all(&self) -> usize {
        self.items.len()
    }

    pub fn contains(&self, reminder_id: &str) -> bool {
        self.items.iter().any(|item| item.reminder_id == reminder_id)
    }
}

/// Groups the reminders due at `now` into queue cards, one per window.
///
/// Alarms share a card when they come due within `window_ms` of each other, so
/// overlapping alarms never compete for the screen.
pub fn build_queue(reminders: &[Reminder], now: Millis, window_ms: Millis) -> Vec<QueueCard> {
    let mut due: Vec<&Reminder> = reminders
        .iter()
        .filter(|reminder| reminder.is_live() && reminder.is_due(now))
        .collect();
    due.sort_by_key(|reminder| reminder.due_at().unwrap_or(now));

    let mut cards: Vec<QueueCard> = Vec::new();
    for reminder in due {
        let at = reminder.due_at().unwrap_or(now);
        let reason = if reminder.snoozed_until.is_some_and(|until| until <= now) {
            QueueReason::SnoozeElapsed
        } else if reminder.missed_count > 1 {
            QueueReason::MissedCoalesced
        } else {
            QueueReason::Due
        };
        let item = QueueItem {
            reminder_id: reminder.id.clone(),
            title: reminder.title.clone(),
            alert_mode: reminder.alert_mode,
            due_at: at,
            reason,
            missed_count: reminder.missed_count,
            sticky: reminder.sticky,
        };
        match cards.last_mut() {
            Some(card)
                if card.items[0].alert_mode == item.alert_mode
                    && at - card.window_start <= window_ms =>
            {
                card.items.push(item)
            }
            _ => cards.push(QueueCard { window_start: at, items: vec![item] }),
        }
    }
    cards
}

/// Resolves a queue card in one action, as the bulk Done/Snooze buttons do.
pub fn resolve_card(reminders: &mut [Reminder], card: &QueueCard, now: Millis) {
    for item in &card.items {
        if let Some(reminder) = reminders.iter_mut().find(|r| r.id == item.reminder_id) {
            reminder.complete(now);
        }
    }
}

/// Snoozes every item on a card.
pub fn snooze_card(
    reminders: &mut [Reminder],
    card: &QueueCard,
    until: Millis,
    now: Millis,
) -> Result<(), crate::model::ModelError> {
    for item in &card.items {
        if let Some(reminder) = reminders.iter_mut().find(|r| r.id == item.reminder_id) {
            reminder.snooze(until, now)?;
        }
    }
    Ok(())
}

/// Requests the notification channel an item needs.
pub fn channel_for(mode: AlertMode) -> &'static str {
    match mode {
        AlertMode::Alarm => "toodoo_alarm",
        AlertMode::Normal => "toodoo_reminders",
    }
}

/// The next instant anything in the app must wake: a due reminder or a nag.
pub fn next_wake(reminders: &[Reminder], now: Millis) -> Option<Millis> {
    reminders
        .iter()
        .filter(|reminder| reminder.is_live() && reminder.state != ReminderState::Completed)
        .flat_map(|reminder| [reminder.due_at(), reminder.next_nag_at])
        .flatten()
        .filter(|at| *at > now)
        .min()
}

/// Nags only run while a reminder is still unresolved.
pub fn nag_due(reminder: &Reminder, now: Millis) -> bool {
    reminder.next_nag_at.is_some_and(|at| at <= now)
        && reminder.state == ReminderState::Due
        && reminder.nags_sent_count < reminder.follow_up_nag_max_count
}

/// A day's worth of window arithmetic for tests and the UI's "quiet until" copy.
pub fn quiet_until_label(quiet: &QuietHours, now: Millis, offset_minutes: i32) -> Option<Millis> {
    if quiet.is_active_at(now, offset_minutes) {
        Some(quiet.next_end_after(now, offset_minutes))
    } else {
        None
    }
}

/// The instant quiet hours next begin, for the settings screen.
pub fn next_quiet_start(quiet: &QuietHours, now: Millis, offset_minutes: i32) -> Option<Millis> {
    if !quiet.enabled {
        return None;
    }
    let day = time::day_index(now, offset_minutes);
    let today = time::instant_of(day, quiet.start_minutes, offset_minutes);
    if today > now {
        Some(today)
    } else {
        Some(today + DAY_MS)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{ReminderKind, TimezoneAnchor};

    const NOW: Millis = 1_700_000_000_000;

    fn reminder_at(id: &str, due: Millis, mode: AlertMode) -> Reminder {
        Reminder {
            id: id.into(),
            title: format!("Item {id}"),
            notes: None,
            kind: ReminderKind::OneShotDatetime,
            state: ReminderState::Scheduled,
            alert_mode: mode,
            sticky: false,
            scheduled_at: due,
            next_occurrence_at: Some(due),
            snoozed_until: None,
            timezone_anchor: TimezoneAnchor::WallClock,
            utc_offset_minutes: 0,
            missed_count: 0,
            follow_up_nag_minutes: None,
            follow_up_nag_max_count: 10,
            nags_sent_count: 0,
            next_nag_at: None,
            alarm_ringing: false,
            deleted_at: None,
            pre_delete_state: None,
            created_at: due,
            updated_at: due,
        }
    }

    #[test]
    fn quiet_window_handles_overnight() {
        let quiet = QuietHours { enabled: true, start_minutes: 23 * 60, end_minutes: 7 * 60 + 30, ..QuietHours::default() };
        let midnight = time::days_from_civil(2026, 12, 5) * DAY_MS + 2 * 60 * MINUTE_MS;
        assert!(quiet.is_active_at(midnight, 0));
        assert!(!quiet.is_active_at(midnight + 6 * 60 * MINUTE_MS, 0));
        assert_eq!(quiet.next_end_after(midnight, 0), time::days_from_civil(2026, 12, 5) * DAY_MS + (7 * 60 + 30) * MINUTE_MS);
    }

    #[test]
    fn alarms_downgrade_to_silent_inside_quiet_hours() {
        let quiet = QuietHours { enabled: true, start_minutes: 22 * 60, end_minutes: 7 * 60, ..QuietHours::default() };
        let at = time::days_from_civil(2026, 12, 5) * DAY_MS + 23 * 60 * MINUTE_MS;
        assert_eq!(quiet.delivery_for(at, AlertMode::Alarm, 0), Delivery::Silent(at));
        let loud = QuietHours { alarm_behavior: QuietAlarmBehavior::RingNormally, ..quiet };
        assert_eq!(loud.delivery_for(at, AlertMode::Alarm, 0), Delivery::Ring(at));
    }

    #[test]
    fn normal_reminders_defer_to_the_window_end_when_configured() {
        let quiet = QuietHours {
            enabled: true,
            start_minutes: 22 * 60,
            end_minutes: 7 * 60,
            normal_and_nag_behavior: QuietNormalAndNagBehavior::DeferToEnd,
            ..QuietHours::default()
        };
        let at = time::days_from_civil(2026, 12, 5) * DAY_MS + 23 * 60 * MINUTE_MS;
        assert_eq!(
            quiet.delivery_for(at, AlertMode::Normal, 0),
            Delivery::Deferred(time::days_from_civil(2026, 12, 6) * DAY_MS + 7 * 60 * MINUTE_MS)
        );
    }

    #[test]
    fn skipped_mode_drops_the_occurrence() {
        let quiet = QuietHours {
            enabled: true,
            start_minutes: 22 * 60,
            end_minutes: 7 * 60,
            normal_and_nag_behavior: QuietNormalAndNagBehavior::Skip,
            ..QuietHours::default()
        };
        let at = time::days_from_civil(2026, 12, 5) * DAY_MS + 23 * 60 * MINUTE_MS;
        assert_eq!(quiet.delivery_for(at, AlertMode::Normal, 0), Delivery::Skipped);
    }

    #[test]
    fn nag_plan_stops_at_the_limit() {
        let quiet = QuietHours::default();
        let nags = nag_plan(NOW, 5, 3, &quiet, 0, NOW + 10 * DAY_MS);
        assert_eq!(nags.len(), 3);
        assert_eq!(nags[0], NOW + 5 * MINUTE_MS);
    }

    #[test]
    fn nags_skip_quiet_hours() {
        let quiet = QuietHours { enabled: true, start_minutes: 22 * 60, end_minutes: 7 * 60, ..QuietHours::default() };
        let late = time::days_from_civil(2026, 12, 4) * DAY_MS + (21 * 60 + 50) * MINUTE_MS;
        let nags = nag_plan(late, 15, 4, &quiet, 0, late + 2 * DAY_MS);
        assert!(nags.iter().all(|at| !quiet.is_active_at(*at, 0)));
        assert_eq!(nags[0], time::days_from_civil(2026, 12, 5) * DAY_MS + 7 * 60 * MINUTE_MS);
    }

    #[test]
    fn queue_groups_overlapping_alarms_into_one_card() {
        let first = reminder_at("a", NOW - 2_000, AlertMode::Alarm);
        let second = reminder_at("b", NOW - 1_000, AlertMode::Alarm);
        let later = reminder_at("c", NOW - 10 * MINUTE_MS, AlertMode::Alarm);
        let cards = build_queue(&[first, second, later], NOW, 30_000);
        assert_eq!(cards.len(), 2);
        assert_eq!(cards[1].items.len(), 2);
        assert!(cards[1].contains("a") && cards[1].contains("b"));
    }

    #[test]
    fn bulk_done_resolves_every_item_on_a_card() {
        let mut reminders = vec![reminder_at("a", NOW, AlertMode::Alarm), reminder_at("b", NOW, AlertMode::Alarm)];
        let cards = build_queue(&reminders, NOW, 30_000);
        resolve_card(&mut reminders, &cards[0], NOW);
        assert!(reminders.iter().all(|r| r.state == ReminderState::Completed));
    }

    #[test]
    fn next_wake_ignores_completed_and_past_items() {
        let mut done = reminder_at("done", NOW + 60_000, AlertMode::Normal);
        done.state = ReminderState::Completed;
        let live = reminder_at("live", NOW + 120_000, AlertMode::Normal);
        assert_eq!(next_wake(&[done, live], NOW), Some(NOW + 120_000));
    }
}
