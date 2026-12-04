//! Recurring schedules: fixed-clock and after-completion anchoring, active
//! hours, weekday filters, and coalescing of missed occurrences.

use crate::model::{mask_contains, AnchorMode, IntervalUnit, Reminder, ReminderKind, ScheduleRule};
use crate::time::{self, Millis, DAY_MS};

/// Hard ceiling on occurrences enumerated for one reminder, so a badly set
/// interval cannot spin the scheduler.
pub const MAX_ENUMERATED: usize = 10_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MissedWindow {
    /// The most recent occurrence the person missed.
    pub latest: Millis,
    /// How many occurrences were missed; the UI shows one card for all of them.
    pub count: u32,
}

/// The instant of the first occurrence, which every fixed-clock rule counts from.
pub fn anchor_of(reminder: &Reminder, rule: &ScheduleRule) -> Millis {
    match rule.anchor_mode {
        AnchorMode::FixedClock => reminder.scheduled_at,
        AnchorMode::AfterCompletion => reminder.scheduled_at,
    }
}

fn add_interval(at: Millis, rule: &ScheduleRule, from: Millis, offset_minutes: i32) -> Option<Millis> {
    match rule.interval_unit {
        IntervalUnit::Minutes | IntervalUnit::Hours => {
            Some(at + rule.interval_unit.step_millis(rule.interval_value)?)
        }
        IntervalUnit::Days | IntervalUnit::Weeks => {
            let day = time::day_index(at, offset_minutes);
            let minute = time::minute_of_day(at, offset_minutes);
            let days = rule.interval_unit.step_millis(rule.interval_value)? / DAY_MS;
            Some(time::instant_of(day + days, minute, offset_minutes))
        }
        IntervalUnit::Months => {
            let day = time::day_index(at, offset_minutes);
            let minute = time::minute_of_day(at, offset_minutes);
            let _ = from;
            Some(time::add_months(day, rule.interval_value as i64, minute, offset_minutes))
        }
    }
}

fn inside_active_hours(minute: u32, rule: &ScheduleRule) -> bool {
    match (rule.active_hours_start, rule.active_hours_end) {
        (Some(start), Some(end)) if start < end => minute >= start && minute < end,
        (Some(start), Some(end)) => minute >= start || minute < end,
        _ => true,
    }
}

/// Moves an instant forward until it lands inside active hours and on an
/// allowed weekday. Returns `None` if no window can be reached (a mask that
/// excludes every day, already rejected by validation).
fn clamp_to_window(mut at: Millis, rule: &ScheduleRule, offset_minutes: i32) -> Option<Millis> {
    let mask = rule.weekdays_mask;
    let start = rule.active_hours_start;
    let end = rule.active_hours_end;
    for _ in 0..3660 {
        let day = time::day_index(at, offset_minutes);
        let minute = time::minute_of_day(at, offset_minutes);
        if let Some(mask) = mask {
            if !mask_contains(mask, time::weekday(day)) {
                at = time::instant_of(day + 1, minute, offset_minutes);
                continue;
            }
        }
        if let (Some(start), Some(end)) = (start, end) {
            if !inside_active_hours(minute, rule) {
                // Outside the window: jump to when it next opens. A same-day
                // window that has already closed reopens tomorrow; an
                // overnight window that has not opened yet opens later today.
                let reopen_tomorrow = start < end && minute >= end;
                let open_day = if reopen_tomorrow { day + 1 } else { day };
                at = time::instant_of(open_day, start, offset_minutes);
                continue;
            }
        }
        return Some(at);
    }
    None
}

/// The next occurrence strictly after `after`, or `None` when the rule is spent.
pub fn next_after(reminder: &Reminder, rule: &ScheduleRule, after: Millis) -> Option<Millis> {
    if reminder.kind != ReminderKind::Recurring || rule.exhausted() {
        return None;
    }
    let offset = reminder.utc_offset_minutes;
    let anchor = anchor_of(reminder, rule);
    let mut candidate = if after < anchor {
        anchor
    } else {
        match rule.anchor_mode {
            AnchorMode::FixedClock => match rule.interval_unit {
                IntervalUnit::Months => {
                    // Calendar months, counted from the anchor day so a short
                    // month never shifts the later months.
                    let base_day = time::day_index(anchor, offset);
                    let minute = time::minute_of_day(anchor, offset);
                    let mut months = 1i64;
                    let mut candidate = anchor;
                    while candidate <= after {
                        candidate =
                            time::add_months(base_day, months * rule.interval_value as i64, minute, offset);
                        months += 1;
                        if months > 1_200 {
                            return None;
                        }
                    }
                    candidate
                }
                _ => {
                    // Walk forward from the anchor in whole steps until past `after`.
                    let step = rule.interval_unit.step_millis(rule.interval_value)?;
                    let elapsed = after - anchor;
                    let jumps = elapsed / step + 1;
                    anchor + jumps * step
                }
            },
            AnchorMode::AfterCompletion => {
                add_interval(after, rule, after, offset)?
            }
        }
    };

    for _ in 0..MAX_ENUMERATED {
        if rule.end_at.is_some_and(|end| candidate > end) {
            return None;
        }
        let clamped = clamp_to_window(candidate, rule, offset)?;
        if clamped > after {
            return Some(clamped);
        }
        candidate = add_interval(clamped, rule, clamped, offset)?;
    }
    None
}

/// Every occurrence in `(from, to]`, in order, capped by [MAX_ENUMERATED].
pub fn occurrences_between(reminder: &Reminder, rule: &ScheduleRule, from: Millis, to: Millis) -> Vec<Millis> {
    let mut found = Vec::new();
    let mut cursor = from;
    while found.len() < MAX_ENUMERATED {
        let Some(next) = next_after(reminder, rule, cursor) else {
            break;
        };
        if next > to {
            break;
        }
        found.push(next);
        cursor = next;
    }
    found
}

/// Collapses the occurrences missed between `from` and `to` into one window.
pub fn coalesce_missed(reminder: &Reminder, rule: &ScheduleRule, from: Millis, to: Millis) -> Option<MissedWindow> {
    let missed = occurrences_between(reminder, rule, from, to);
    let latest = *missed.last()?;
    Some(MissedWindow { latest, count: missed.len() as u32 })
}

/// Records missed occurrences on a reminder without firing each one.
pub fn apply_missed(reminder: &mut Reminder, rule: &ScheduleRule, from: Millis, to: Millis, now: Millis) -> Option<MissedWindow> {
    let window = coalesce_missed(reminder, rule, from, to)?;
    reminder.missed_count = reminder.missed_count.saturating_add(window.count);
    reminder.next_occurrence_at = Some(window.latest);
    reminder.updated_at = now;
    Some(window)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{AlertMode, ReminderState, TimezoneAnchor};
    use crate::time::MINUTE_MS;

    fn base_reminder(first: Millis, offset: i32) -> Reminder {
        Reminder {
            id: "r".into(),
            title: "Standup".into(),
            notes: None,
            kind: ReminderKind::Recurring,
            state: ReminderState::Scheduled,
            alert_mode: AlertMode::Normal,
            sticky: false,
            scheduled_at: first,
            next_occurrence_at: Some(first),
            snoozed_until: None,
            timezone_anchor: TimezoneAnchor::WallClock,
            utc_offset_minutes: offset,
            missed_count: 0,
            follow_up_nag_minutes: None,
            follow_up_nag_max_count: 10,
            nags_sent_count: 0,
            next_nag_at: None,
            alarm_ringing: false,
            deleted_at: None,
            pre_delete_state: None,
            created_at: first,
            updated_at: first,
        }
    }

    fn rule(unit: IntervalUnit, value: u32) -> ScheduleRule {
        ScheduleRule {
            reminder_id: "r".into(),
            interval_value: value,
            interval_unit: unit,
            anchor_mode: AnchorMode::FixedClock,
            active_hours_start: None,
            active_hours_end: None,
            weekdays_mask: None,
            end_at: None,
            max_occurrences: None,
            issued_occurrences: 0,
        }
    }

    const NINE_AM: Millis = 9 * 60 * MINUTE_MS;

    #[test]
    fn daily_fixed_clock_keeps_wall_time() {
        let reminder = base_reminder(NINE_AM, 0);
        let rule = rule(IntervalUnit::Days, 1);
        assert_eq!(next_after(&reminder, &rule, NINE_AM), Some(NINE_AM + DAY_MS));
        assert_eq!(next_after(&reminder, &rule, NINE_AM + 1), Some(NINE_AM + DAY_MS));
    }

    #[test]
    fn hourly_steps_land_on_whole_hours() {
        let reminder = base_reminder(NINE_AM, 0);
        let rule = rule(IntervalUnit::Hours, 2);
        let next = next_after(&reminder, &rule, NINE_AM + 30 * MINUTE_MS).unwrap();
        assert_eq!(next, NINE_AM + 2 * 60 * MINUTE_MS);
    }

    #[test]
    fn weekday_mask_skips_weekends() {
        // Friday 2026-12-04 09:00 local.
        let friday = time::days_from_civil(2026, 12, 4) * DAY_MS + NINE_AM;
        let reminder = base_reminder(friday, 0);
        let mut rule = rule(IntervalUnit::Days, 1);
        rule.weekdays_mask = Some(0b1_1111); // Monday..Friday
        let next = next_after(&reminder, &rule, friday).unwrap();
        assert_eq!(time::weekday(time::day_index(next, 0)), 1);
    }

    #[test]
    fn active_hours_push_to_the_next_window() {
        let reminder = base_reminder(NINE_AM, 0);
        let mut rule = rule(IntervalUnit::Hours, 1);
        rule.active_hours_start = Some(18 * 60);
        rule.active_hours_end = Some(21 * 60);
        let next = next_after(&reminder, &rule, NINE_AM).unwrap();
        assert_eq!(time::minute_of_day(next, 0), 18 * 60);
        assert_eq!(time::day_index(next, 0), 0);
    }

    #[test]
    fn max_occurrences_ends_the_series() {
        let reminder = base_reminder(NINE_AM, 0);
        let mut rule = rule(IntervalUnit::Days, 1);
        rule.max_occurrences = Some(3);
        rule.issued_occurrences = 3;
        assert_eq!(next_after(&reminder, &rule, NINE_AM), None);
    }

    #[test]
    fn end_at_stops_the_series() {
        let reminder = base_reminder(NINE_AM, 0);
        let mut rule = rule(IntervalUnit::Days, 1);
        rule.end_at = Some(NINE_AM + DAY_MS);
        assert_eq!(next_after(&reminder, &rule, NINE_AM), Some(NINE_AM + DAY_MS));
        assert_eq!(next_after(&reminder, &rule, NINE_AM + DAY_MS), None);
    }

    #[test]
    fn missed_occurrences_coalesce_into_one_window() {
        let reminder = base_reminder(NINE_AM, 0);
        let rule = rule(IntervalUnit::Days, 1);
        let window = coalesce_missed(&reminder, &rule, NINE_AM, NINE_AM + 3 * DAY_MS).unwrap();
        assert_eq!(window.count, 3);
        assert_eq!(window.latest, NINE_AM + 3 * DAY_MS);
    }

    #[test]
    fn after_completion_reanchors_on_the_completion_time() {
        let reminder = base_reminder(NINE_AM, 0);
        let mut rule = rule(IntervalUnit::Hours, 4);
        rule.anchor_mode = AnchorMode::AfterCompletion;
        let completed_at = NINE_AM + 37 * MINUTE_MS;
        assert_eq!(
            next_after(&reminder, &rule, completed_at),
            Some(completed_at + 4 * 60 * MINUTE_MS)
        );
    }

    #[test]
    fn one_shot_reminders_have_no_recurrence() {
        let mut reminder = base_reminder(NINE_AM, 0);
        reminder.kind = ReminderKind::OneShotDatetime;
        assert_eq!(next_after(&reminder, &rule(IntervalUnit::Days, 1), NINE_AM), None);
    }
}
