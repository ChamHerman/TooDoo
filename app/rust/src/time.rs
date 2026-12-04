//! Wall-clock arithmetic without a timezone database.
//!
//! Instants are UTC milliseconds since the epoch. A reminder carries the UTC
//! offset it was authored in, so "07:30 local" is stable across the machine's
//! own timezone and across DST, exactly as the Flutter app stored it.

pub type Millis = i64;

pub const MINUTE_MS: Millis = 60_000;
pub const HOUR_MS: Millis = 3_600_000;
pub const DAY_MS: Millis = 86_400_000;

fn floor_div(a: i64, b: i64) -> i64 {
    let q = a / b;
    if (a % b != 0) && ((a < 0) != (b < 0)) {
        q - 1
    } else {
        q
    }
}

fn floor_mod(a: i64, b: i64) -> i64 {
    a - floor_div(a, b) * b
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
pub fn days_from_civil(year: i32, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year } as i64;
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month as i64 + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The proleptic Gregorian date for days since 1970-01-01.
pub fn civil_from_days(days: i64) -> (i32, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    ((if month <= 2 { y + 1 } else { y }) as i32, month, day)
}

/// Local calendar day for an instant at a fixed offset east of UTC.
pub fn day_index(instant: Millis, offset_minutes: i32) -> i64 {
    floor_div(instant + offset_minutes as i64 * MINUTE_MS, DAY_MS)
}

/// Local minutes since midnight for an instant at a fixed offset east of UTC.
pub fn minute_of_day(instant: Millis, offset_minutes: i32) -> u32 {
    floor_mod(instant + offset_minutes as i64 * MINUTE_MS, DAY_MS) as u32 / 60_000
}

/// The instant for a local minute of a local day at a fixed offset east of UTC.
pub fn instant_of(day: i64, minute: u32, offset_minutes: i32) -> Millis {
    day * DAY_MS + minute as i64 * MINUTE_MS - offset_minutes as i64 * MINUTE_MS
}

/// ISO weekday, 1 = Monday .. 7 = Sunday, for a local day index.
pub fn weekday(day: i64) -> u32 {
    (floor_mod(day + 3, 7) + 1) as u32
}

/// Daylight-saving-aware offset for a fixed zone, as the Flutter app applied it.
///
/// The app stores the offset captured when a reminder was written. This helper
/// only shifts instants between two offsets, which is what "wall clock" versus
/// "UTC instant" anchoring needs.
pub fn rebase(instant: Millis, from_offset: i32, to_offset: i32) -> Millis {
    instant + (to_offset - from_offset) as i64 * MINUTE_MS
}

/// Minutes since midnight for a clock reading.
pub fn clock_minutes(hour: u32, minute: u32) -> u32 {
    hour * 60 + minute
}

/// Adds whole months, clamping the day to the target month's length.
pub fn add_months(day: i64, months: i64, minute: u32, offset_minutes: i32) -> Millis {
    let (year, month, dom) = civil_from_days(day);
    let total = year as i64 * 12 + month as i64 - 1 + months;
    let target_year = total.div_euclid(12) as i32;
    let target_month = total.rem_euclid(12) as u32 + 1;
    let last = days_in_month(target_year, target_month);
    let clamped = dom.min(last);
    instant_of(days_from_civil(target_year, target_month, clamped), minute, offset_minutes)
}

/// Number of days in a Gregorian month.
pub fn days_in_month(year: i32, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 {
                29
            } else {
                28
            }
        }
        _ => 30,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn civil_round_trips() {
        for (y, m, d) in [(1970, 1, 1), (2024, 2, 29), (2026, 12, 4), (1999, 12, 31)] {
            let days = days_from_civil(y, m, d);
            assert_eq!(civil_from_days(days), (y, m, d));
        }
    }

    #[test]
    fn epoch_is_a_thursday() {
        assert_eq!(weekday(0), 4);
        assert_eq!(weekday(days_from_civil(2026, 12, 4)), 5);
    }

    #[test]
    fn offsets_shift_the_local_day() {
        // 2026-01-01T00:30Z is still 2025-12-31 in UTC-01:00.
        let instant = days_from_civil(2026, 1, 1) * DAY_MS + 30 * MINUTE_MS;
        assert_eq!(day_index(instant, 0), days_from_civil(2026, 1, 1));
        assert_eq!(day_index(instant, -60), days_from_civil(2025, 12, 31));
        assert_eq!(minute_of_day(instant, -60), 23 * 60 + 30);
    }

    #[test]
    fn negative_instants_floor_correctly() {
        assert_eq!(day_index(-1, 0), -1);
        assert_eq!(minute_of_day(-1, 0), 1439);
    }

    #[test]
    fn months_clamp_to_month_end() {
        let jan31 = days_from_civil(2026, 1, 31);
        let feb = add_months(jan31, 1, 9 * 60, 0);
        assert_eq!(civil_from_days(day_index(feb, 0)), (2026, 2, 28));
    }

    #[test]
    fn leap_years() {
        assert_eq!(days_in_month(2024, 2), 29);
        assert_eq!(days_in_month(2100, 2), 28);
        assert_eq!(days_in_month(2000, 2), 29);
    }
}
