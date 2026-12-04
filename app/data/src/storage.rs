//! Portable SQLite continuations and reply decoding. Which statement runs is
//! decided in `Toodoo`; this module only shapes requests and reads cells.

use exact_data::storage;
use exact_runner::{Answer, Outcome};
use serde_json::{json, Value as Json};

pub(crate) const PATH: &str = "app:/data/toodoo.db";

pub(crate) const CREATE_REMINDERS: &str = "CREATE TABLE IF NOT EXISTS reminders (id TEXT PRIMARY KEY, title TEXT NOT NULL, kind TEXT NOT NULL, state TEXT NOT NULL, due_millis INTEGER NOT NULL, created_millis INTEGER NOT NULL, alert_mode TEXT NOT NULL, sticky INTEGER NOT NULL DEFAULT 0, rule_id TEXT, deleted_at INTEGER)";

pub(crate) const CREATE_RULES: &str = "CREATE TABLE IF NOT EXISTS rules (id TEXT PRIMARY KEY, kind TEXT NOT NULL, interval_value INTEGER NOT NULL, interval_unit TEXT NOT NULL, anchor_millis INTEGER NOT NULL, active_days INTEGER NOT NULL, start_minute INTEGER NOT NULL, end_minute INTEGER NOT NULL)";

pub(crate) const CREATE_SETTINGS: &str = "CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)";

pub(crate) const CREATE_REMINDERS_INDEX: &str =
    "CREATE INDEX IF NOT EXISTS reminders_live_due ON reminders(state, due_millis)";

pub(crate) const SEED_SETTINGS: &str = "INSERT OR IGNORE INTO settings(key, value) VALUES ('schema_version', '1'), ('quiet_hours', ?)";

pub(crate) const SELECT_LIVE_REMINDERS: &str = "SELECT id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at FROM reminders WHERE deleted_at IS NULL AND state NOT IN ('archived', 'deleted') ORDER BY due_millis, id";

pub(crate) const SELECT_SETTINGS: &str = "SELECT key, value FROM settings ORDER BY key";

/// Trashed and archived rows, newest first: the History screen's whole list.
pub(crate) const SELECT_HISTORY: &str = "SELECT id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at FROM reminders WHERE deleted_at IS NOT NULL OR state IN ('archived', 'deleted') ORDER BY COALESCE(deleted_at, due_millis) DESC, id";

/// Trash is a seven-day window; older rows leave on the next History read.
pub(crate) const PURGE_TRASH: &str = "DELETE FROM reminders WHERE deleted_at IS NOT NULL AND deleted_at < ?";

pub(crate) const SET_QUIET: &str = "UPDATE settings SET value = ? WHERE key = 'quiet_hours'";

pub(crate) const SELECT_REMINDER: &str = "SELECT id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at FROM reminders WHERE id = ?";

pub(crate) const INSERT_REMINDER: &str = "INSERT INTO reminders(id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)";

pub(crate) const INSERT_RULE: &str = "INSERT INTO rules(id, kind, interval_value, interval_unit, anchor_millis, active_days, start_minute, end_minute) VALUES (?, ?, ?, ?, ?, ?, ?, ?)";

pub(crate) const UPDATE_REMINDER: &str =
    "UPDATE reminders SET state = ?, due_millis = ?, deleted_at = ? WHERE id = ?";

pub(crate) fn query(statement: &str, params: Json) -> Json {
    json!({"kind": "query", "sql": statement, "params": params})
}

pub(crate) fn execute(statement: &str, params: Json) -> Json {
    json!({"kind": "execute", "sql": statement, "params": params})
}

pub(crate) fn read(commands: Vec<Json>) -> Answer {
    Answer::Later(storage::request(
        "sqlite",
        json!({"path": PATH, "commands": commands}),
    ))
}

pub(crate) fn transaction(commands: Vec<Json>) -> Answer {
    Answer::Later(storage::request(
        "sqlite.transaction",
        json!({"path": PATH, "commands": commands}),
    ))
}

pub(crate) fn response(outcome: Outcome) -> Result<Json, String> {
    storage::response(outcome)
}

/// The rows of the command result counted from the end of the reply.
pub(crate) fn result_rows(reply: &Json, from_end: usize) -> Result<&[Json], String> {
    let results = reply
        .as_array()
        .ok_or_else(|| "The storage reply is not a result list.".to_string())?;
    let index = results
        .len()
        .checked_sub(from_end + 1)
        .ok_or_else(|| "The storage reply is missing a result.".to_string())?;
    results[index]["rows"]
        .as_array()
        .map(Vec::as_slice)
        .ok_or_else(|| "The storage result has no rows.".to_string())
}

pub(crate) fn cell_text(cell: &Json) -> Result<String, String> {
    cell.as_str()
        .map(str::to_owned)
        .ok_or_else(|| format!("Expected a text cell, got {cell}."))
}

pub(crate) fn cell_int(cell: &Json) -> Result<i64, String> {
    if let Some(value) = cell.as_i64() {
        return Ok(value);
    }
    cell["integer"]
        .as_str()
        .ok_or_else(|| format!("Expected an integer cell, got {cell}."))?
        .parse()
        .map_err(|_| format!("Expected an integer cell, got {cell}."))
}

pub(crate) fn cell_bool(cell: &Json) -> Result<bool, String> {
    cell_int(cell).map(|value| value != 0)
}
