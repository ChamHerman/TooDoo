//! TooDoo's reminder core: schedules, quiet hours and the alarm queue.
//!
//! The crate holds no platform code and no clock of its own: every entry point
//! takes the current instant, so the whole domain is deterministic under test.

pub mod model;
pub mod quiet;
pub mod schedule;
pub mod time;

pub use model::{
    AlertMode, AnchorMode, BuiltInChime, IntervalUnit, Occurrence, Preferences, QuietHours,
    Reminder, ReminderKind, ReminderState, RetroPalette, ScheduleRule, TimezoneAnchor,
};
pub use quiet::{build_queue, Delivery, QueueCard, QueueItem};
pub use schedule::{coalesce_missed, next_after, MissedWindow};
pub use time::Millis;
