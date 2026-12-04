//! TooDoo's reminder core: schedules, quiet hours, the alarm queue and the
//! Backup v1 codec.
//!
//! The crate holds no platform code and no clock of its own: every entry point
//! takes the current instant, so the whole domain is deterministic under test.

pub mod alarm;
pub mod backup;
pub mod byok;
pub mod health;
pub mod model;
pub mod probe;
pub mod quick;
pub mod quiet;
pub mod schedule;
pub mod time;

pub use backup::{decode as decode_backup, encode as encode_backup, BackupError, BackupSnapshot};
pub use model::{
    AlertMode, AnchorMode, BuiltInChime, ByokConfig, ByokPreset, IntervalUnit, ModelError,
    Occurrence, Preferences, QuietHours, Reminder, ReminderKind, ReminderState, RetroPalette,
    ScheduleRule, TimezoneAnchor,
};
pub use quiet::{build_queue, Delivery, QueueCard, QueueItem};
pub use schedule::{coalesce_missed, next_after, MissedWindow};
pub use time::Millis;
