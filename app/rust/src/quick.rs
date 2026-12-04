//! The offline quick parser: one typed line into one reminder draft, with no
//! network call and no model. The confirmation card shows what it matched.

use crate::model::{AlertMode, IntervalUnit, ReminderKind};
use crate::time::{self, Millis, DAY_MS, MINUTE_MS};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuickDraft {
    pub title: String,
    pub kind: ReminderKind,
    /// The instant a one-shot, countdown or first recurrence fires, in wall time.
    pub trigger_at: Option<Millis>,
    pub interval_value: Option<u32>,
    pub interval_unit: Option<IntervalUnit>,
    pub alert_mode: AlertMode,
    /// The words the parser consumed, for the confirmation card.
    pub matched: Vec<String>,
}

impl QuickDraft {
    pub fn needs_time(&self) -> bool {
        self.trigger_at.is_none() && self.interval_unit.is_none()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParseOutcome {
    Draft(QuickDraft),
    Empty,
}

/// One word with its character range in the original line.
#[derive(Debug, Clone)]
struct Word {
    lower: String,
    start: usize,
    end: usize,
}

fn words_of(text: &str) -> Vec<Word> {
    let mut words = Vec::new();
    let mut start = None;
    for (index, ch) in text.char_indices() {
        if ch.is_whitespace() {
            if let Some(begin) = start.take() {
                words.push(Word { lower: text[begin..index].to_lowercase(), start: begin, end: index });
            }
        } else if start.is_none() {
            start = Some(index);
        }
    }
    if let Some(begin) = start {
        words.push(Word { lower: text[begin..].to_lowercase(), start: begin, end: text.len() });
    }
    words
}

fn find_sequence(words: &[Word], pattern: &[&str]) -> Option<usize> {
    if pattern.is_empty() || words.len() < pattern.len() {
        return None;
    }
    (0..=words.len() - pattern.len())
        .find(|index| pattern.iter().enumerate().all(|(offset, want)| words[index + offset].lower == *want))
}

fn unit_of(word: &str) -> Option<IntervalUnit> {
    Some(match word.trim_end_matches('s') {
        "minute" | "min" | "mins" => IntervalUnit::Minutes,
        "hour" | "hr" | "hrs" => IntervalUnit::Hours,
        "day" => IntervalUnit::Days,
        "week" => IntervalUnit::Weeks,
        "month" => IntervalUnit::Months,
        _ => return None,
    })
}

fn clock_of(word: &str) -> Option<(u32, u32)> {
    let (clock, meridiem) = match word.strip_suffix("am") {
        Some(rest) => (rest, Some(false)),
        None => match word.strip_suffix("pm") {
            Some(rest) => (rest, Some(true)),
            None => (word, None),
        },
    };
    let (hour_text, minute_text) = match clock.split_once(':') {
        Some((hour, minute)) => (hour, minute),
        None => (clock, "0"),
    };
    let mut hour: u32 = hour_text.parse().ok()?;
    let minute: u32 = minute_text.parse().ok()?;
    if minute > 59 {
        return None;
    }
    match meridiem {
        Some(true) if hour < 12 => hour += 12,
        Some(false) if hour == 12 => hour = 0,
        Some(true) if hour > 12 => return None,
        _ => {}
    }
    if hour > 23 {
        return None;
    }
    if meridiem.is_none() && minute_text == "0" && clock.len() > 2 {
        // A bare "730" is not a clock reading.
        return None;
    }
    Some((hour, minute))
}

fn instant_for_clock(
    clock: (u32, u32),
    day_shift: i64,
    now: Millis,
    offset_minutes: i32,
) -> Millis {
    let day = time::day_index(now, offset_minutes) + day_shift;
    let candidate = time::instant_of(day, clock.0 * 60 + clock.1, offset_minutes);
    if day_shift == 0 && candidate <= now {
        candidate + DAY_MS
    } else {
        candidate
    }
}

fn is_filler(words: &[Word], patterns: &[&[&str]]) -> Option<usize> {
    patterns
        .iter()
        .filter_map(|pattern| find_sequence(words, pattern).filter(|index| *index == 0).map(|_| pattern.len()))
        .max()
}

/// Parses one typed line without any network or model call.
///
/// Shapes: "in 10 minutes", "at 7:30pm", "tomorrow at 9am", "every day at 8am",
/// "every 2 hours", "every monday at 9am", "wake me up to ...".
pub fn parse_quick(input: &str, now: Millis, offset_minutes: i32) -> ParseOutcome {
    let text = input.trim();
    if text.is_empty() {
        return ParseOutcome::Empty;
    }
    let mut words = words_of(text);
    let mut matched: Vec<String> = Vec::new();

    // Leading conversational filler.
    if let Some(len) = is_filler(&words, &[&["remind", "me", "to"], &["remind", "me"], &["please"]]) {
        matched.push(words[..len].iter().map(|word| word.lower.clone()).collect::<Vec<_>>().join(" "));
        words.drain(..len);
    }

    let mut alert_mode = AlertMode::Normal;
    if let Some(index) = find_sequence(&words, &["wake", "me", "up", "to"]) {
        alert_mode = AlertMode::Alarm;
        matched.push("wake me up to".into());
        words.drain(index..index + 4);
    } else if let Some(index) = find_sequence(&words, &["alarm"]) {
        if index == 0 {
            alert_mode = AlertMode::Alarm;
            matched.push("alarm".into());
            words.drain(..1);
        }
    }

    let mut kind = ReminderKind::OneShotDatetime;
    let mut trigger_at = None;
    let mut interval: Option<(u32, IntervalUnit)> = None;
    let mut remove: Vec<usize> = Vec::new();

    // "every day at 8am" / "every 2 hours"
    if let Some(index) = find_sequence(&words, &["every"]) {
        if let Some((consumed_until, value, unit, weekday)) = read_recurrence(&words, index) {
            kind = ReminderKind::Recurring;
            interval = Some((value, unit));
            matched.push(words[index..consumed_until].iter().map(|w| w.lower.clone()).collect::<Vec<_>>().join(" "));
            remove.extend(index..consumed_until);
            // "at 8am" may follow the interval.
            let clock = if let Some((at_index, until, clock)) = read_at(&words, consumed_until) {
                matched.push(words[at_index..until].iter().map(|w| w.lower.clone()).collect::<Vec<_>>().join(" "));
                remove.extend(at_index..until);
                Some(clock)
            } else {
                None
            };
            trigger_at = match (weekday, clock) {
                (Some(target), Some(clock)) => Some(next_weekday_at(target, clock, now, offset_minutes)),
                // "every monday" with no clock rings at 09:00 on that day.
                (Some(target), None) => Some(next_weekday_at(target, (9, 0), now, offset_minutes)),
                (None, Some(clock)) => Some(instant_for_clock(clock, 0, now, offset_minutes)),
                (None, None) => None,
            };
        }
    }

    // "in 10 minutes"
    if interval.is_none() {
        if let Some((index, until, amount, unit)) = read_in(&words) {
            let minutes = match unit {
                IntervalUnit::Minutes => amount as i64,
                IntervalUnit::Hours => amount as i64 * 60,
                IntervalUnit::Days => amount as i64 * 24 * 60,
                IntervalUnit::Weeks => amount as i64 * 7 * 24 * 60,
                IntervalUnit::Months => amount as i64 * 30 * 24 * 60,
            };
            if minutes > 0 {
                kind = ReminderKind::Countdown;
                trigger_at = Some(now + minutes * MINUTE_MS);
                matched.push(words[index..until].iter().map(|w| w.lower.clone()).collect::<Vec<_>>().join(" "));
                remove.extend(index..until);
            }
        }
    }

    // "tomorrow at 9am" / "today at 18:00" / "at 7:30pm"
    if trigger_at.is_none() {
        if let Some((index, until, clock, shift)) = read_clock_phrase(&words) {
            trigger_at = Some(instant_for_clock(clock, shift, now, offset_minutes));
            matched.push(words[index..until].iter().map(|w| w.lower.clone()).collect::<Vec<_>>().join(" "));
            remove.extend(index..until);
        }
    }

    remove.sort_unstable();
    remove.dedup();
    let title = words
        .iter()
        .enumerate()
        .filter(|(index, _)| remove.binary_search(index).is_err())
        .map(|(_, word)| text[word.start..word.end].to_string())
        .collect::<Vec<_>>()
        .join(" ");
    let title = title.trim_matches(|c: char| c == ',' || c == '.' || c == '!' || c == ' ').to_string();
    if title.is_empty() {
        return ParseOutcome::Empty;
    }
    ParseOutcome::Draft(QuickDraft {
        title,
        kind,
        trigger_at,
        interval_value: interval.map(|(value, _)| value),
        interval_unit: interval.map(|(_, unit)| unit),
        alert_mode,
        matched,
    })
}

/// Reads "day" | "2 hours" | "monday" after an "every" word. A weekday comes
/// back as 0 = Monday so the caller can aim the first occurrence at it.
fn read_recurrence(words: &[Word], index: usize) -> Option<(usize, u32, IntervalUnit, Option<u32>)> {
    const WEEKDAYS: [&str; 7] = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"];
    let mut cursor = index + 1;
    let first = words.get(cursor)?.lower.as_str();
    if let Some(unit) = unit_of(first) {
        return Some((cursor + 1, 1, unit, None));
    }
    if let Some(weekday) = WEEKDAYS.iter().position(|day| *day == first) {
        return Some((cursor + 1, 1, IntervalUnit::Weeks, Some(weekday as u32)));
    }
    let amount: u32 = first.parse().ok()?;
    cursor += 1;
    let unit = unit_of(words.get(cursor)?.lower.as_str())?;
    Some((cursor + 1, amount.max(1), unit, None))
}

/// The next instant at `clock` on `target` (0 = Monday), today included when
/// the clock has not passed yet.
fn next_weekday_at(target: u32, clock: (u32, u32), now: Millis, offset_minutes: i32) -> Millis {
    let today = time::day_index(now, offset_minutes);
    let mut ahead = (target as i64 - time::weekday(today) as i64).rem_euclid(7);
    let minute = clock.0 * 60 + clock.1;
    let mut candidate = time::instant_of(today + ahead, minute, offset_minutes);
    if candidate <= now {
        ahead += 7;
        candidate = time::instant_of(today + ahead, minute, offset_minutes);
    }
    candidate
}

/// Reads "at HH:MM" starting at or after `from`.
fn read_at(words: &[Word], from: usize) -> Option<(usize, usize, (u32, u32))> {
    let index = (from..words.len()).find(|index| words[*index].lower == "at")?;
    let clock_word = words.get(index + 1)?;
    let clock = clock_of(&clock_word.lower)?;
    Some((index, index + 2, clock))
}

/// Reads "in N unit".
fn read_in(words: &[Word]) -> Option<(usize, usize, u32, IntervalUnit)> {
    let index = words.iter().position(|word| word.lower == "in")?;
    let amount: u32 = words.get(index + 1)?.lower.parse().ok()?;
    let unit = unit_of(words.get(index + 2)?.lower.as_str())?;
    Some((index, index + 3, amount.max(1), unit))
}

/// Reads "tomorrow at 9am" | "today at 18:00" | "at 7:30pm".
fn read_clock_phrase(words: &[Word]) -> Option<(usize, usize, (u32, u32), i64)> {
    let at_index = words.iter().position(|word| word.lower == "at")?;
    let clock = clock_of(words.get(at_index + 1)?.lower.as_str())?;
    let shift = if at_index >= 1 && words[at_index - 1].lower == "tomorrow" {
        1
    } else {
        0
    };
    // "today" is consumed too, so it never stays in the title.
    let start = if at_index >= 1 && matches!(words[at_index - 1].lower.as_str(), "tomorrow" | "today") {
        at_index - 1
    } else {
        at_index
    };
    Some((start, at_index + 2, clock, shift))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn now() -> Millis {
        time::days_from_civil(2026, 12, 4) * DAY_MS + 10 * 60 * MINUTE_MS
    }

    fn draft(input: &str) -> QuickDraft {
        match parse_quick(input, now(), 0) {
            ParseOutcome::Draft(draft) => draft,
            ParseOutcome::Empty => panic!("expected a draft for {input}"),
        }
    }

    #[test]
    fn parses_a_countdown() {
        let d = draft("remind me to stretch in 10 minutes");
        assert_eq!(d.title, "stretch");
        assert_eq!(d.kind, ReminderKind::Countdown);
        assert_eq!(d.trigger_at, Some(now() + 10 * MINUTE_MS));
    }

    #[test]
    fn parses_a_clock_time_today() {
        let d = draft("remind me to call mum at 7:30pm");
        assert_eq!(d.title, "call mum");
        assert_eq!(time::minute_of_day(d.trigger_at.unwrap(), 0), 19 * 60 + 30);
        assert_eq!(time::day_index(d.trigger_at.unwrap(), 0), time::day_index(now(), 0));
    }

    #[test]
    fn parses_tomorrow_morning() {
        let d = draft("remind me to post the form tomorrow at 9am");
        assert_eq!(d.title, "post the form");
        let at = d.trigger_at.unwrap();
        assert_eq!(time::day_index(at, 0), time::day_index(now(), 0) + 1);
        assert_eq!(time::minute_of_day(at, 0), 9 * 60);
    }

    #[test]
    fn a_past_clock_time_rolls_to_tomorrow() {
        let d = draft("remind me to water plants at 8am");
        assert_eq!(time::day_index(d.trigger_at.unwrap(), 0), time::day_index(now(), 0) + 1);
    }

    #[test]
    fn parses_daily_recurrence() {
        let d = draft("remind me to take vitamins every day at 8am");
        assert_eq!(d.kind, ReminderKind::Recurring);
        assert_eq!(d.interval_unit, Some(IntervalUnit::Days));
        assert_eq!(d.interval_value, Some(1));
        assert_eq!(d.title, "take vitamins");
        assert_eq!(time::minute_of_day(d.trigger_at.unwrap(), 0), 8 * 60);
    }

    #[test]
    fn parses_interval_recurrence() {
        let d = draft("every 2 hours drink water");
        assert_eq!(d.interval_value, Some(2));
        assert_eq!(d.interval_unit, Some(IntervalUnit::Hours));
        assert_eq!(d.title, "drink water");
    }

    #[test]
    fn alarm_wording_sets_the_alarm_mode() {
        let d = draft("wake me up to leave for the airport at 5am");
        assert_eq!(d.alert_mode, AlertMode::Alarm);
        assert_eq!(d.title, "leave for the airport");
    }

    #[test]
    fn plain_titles_need_a_time() {
        let d = draft("buy milk");
        assert!(d.needs_time());
        assert_eq!(d.title, "buy milk");
    }

    #[test]
    fn empty_input_yields_nothing() {
        assert_eq!(parse_quick("   ", now(), 0), ParseOutcome::Empty);
        assert_eq!(parse_quick("remind me", now(), 0), ParseOutcome::Empty);
        assert_eq!(parse_quick("in 5 minutes", now(), 0), ParseOutcome::Empty);
    }

    #[test]
    fn the_confirmation_card_lists_what_matched() {
        let d = draft("remind me to call mum at 7:30pm");
        assert_eq!(d.matched, vec!["remind me to".to_string(), "at 7:30pm".to_string()]);
    }

    #[test]
    fn titles_survive_punctuation_and_case() {
        let d = draft("Remind me to Email the Landlord, please, at 6pm");
        assert_eq!(d.title, "Email the Landlord, please");
    }
}
