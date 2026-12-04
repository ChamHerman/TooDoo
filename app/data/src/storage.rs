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

pub(crate) const INSERT_REMINDER: &str = "INSERT INTO reminders(id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)";

/// An import keeps the row's own trash state instead of resetting it.
pub(crate) const INSERT_REMINDER_IMPORT: &str = "INSERT INTO reminders(id, title, kind, state, due_millis, created_millis, alert_mode, sticky, rule_id, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)";

pub(crate) const INSERT_RULE: &str = "INSERT INTO rules(id, kind, interval_value, interval_unit, anchor_millis, active_days, start_minute, end_minute) VALUES (?, ?, ?, ?, ?, ?, ?, ?)";

pub(crate) const UPDATE_REMINDER: &str =
    "UPDATE reminders SET state = ?, due_millis = ?, deleted_at = ? WHERE id = ?";

/// A reminder's full record as JSON, so Backup v1 can export and import every
/// field the model owns. The narrow `reminders` columns stay the read index.
pub(crate) const CREATE_REMINDER_DOCS: &str =
    "CREATE TABLE IF NOT EXISTS reminder_docs (id TEXT PRIMARY KEY, payload TEXT NOT NULL)";

pub(crate) const CREATE_RULE_DOCS: &str =
    "CREATE TABLE IF NOT EXISTS rule_docs (id TEXT PRIMARY KEY, payload TEXT NOT NULL)";

pub(crate) const CREATE_OCCURRENCE_DOCS: &str = "CREATE TABLE IF NOT EXISTS occurrence_docs (id TEXT PRIMARY KEY, reminder_id TEXT NOT NULL, payload TEXT NOT NULL)";

pub(crate) const SEED_PREFERENCES: &str =
    "INSERT OR IGNORE INTO settings(key, value) VALUES ('preferences', ?)";

/// The read `act` uses: the narrow columns plus the row's full record, when
/// one exists, so edits keep fields the narrow table does not carry.
pub(crate) const SELECT_REMINDER_FULL: &str = "SELECT r.id, r.title, r.kind, r.state, r.due_millis, r.created_millis, r.alert_mode, r.sticky, r.rule_id, r.deleted_at, d.payload FROM reminders r LEFT JOIN reminder_docs d ON d.id = r.id WHERE r.id = ?";

pub(crate) const SELECT_ALL_REMINDERS_FULL: &str = "SELECT r.id, r.title, r.kind, r.state, r.due_millis, r.created_millis, r.alert_mode, r.sticky, r.rule_id, r.deleted_at, d.payload FROM reminders r LEFT JOIN reminder_docs d ON d.id = r.id ORDER BY r.created_millis, r.id";

pub(crate) const SELECT_ALL_RULE_DOCS: &str = "SELECT payload FROM rule_docs ORDER BY id";

pub(crate) const SELECT_ALL_OCCURRENCE_DOCS: &str =
    "SELECT payload FROM occurrence_docs ORDER BY id";

pub(crate) const UPSERT_REMINDER_DOC: &str =
    "INSERT OR REPLACE INTO reminder_docs(id, payload) VALUES (?, ?)";

pub(crate) const UPSERT_RULE_DOC: &str =
    "INSERT OR REPLACE INTO rule_docs(id, payload) VALUES (?, ?)";

pub(crate) const UPSERT_OCCURRENCE_DOC: &str =
    "INSERT OR REPLACE INTO occurrence_docs(id, reminder_id, payload) VALUES (?, ?, ?)";

pub(crate) const PUT_SETTING: &str = "INSERT OR REPLACE INTO settings(key, value) VALUES (?, ?)";

pub(crate) const DELETE_REMINDERS: &str = "DELETE FROM reminders";
pub(crate) const DELETE_RULES: &str = "DELETE FROM rules";
pub(crate) const DELETE_REMINDER_DOCS: &str = "DELETE FROM reminder_docs";
pub(crate) const DELETE_RULE_DOCS: &str = "DELETE FROM rule_docs";
pub(crate) const DELETE_OCCURRENCE_DOCS: &str = "DELETE FROM occurrence_docs";
pub(crate) const DELETE_ORPHAN_REMINDER_DOCS: &str =
    "DELETE FROM reminder_docs WHERE id NOT IN (SELECT id FROM reminders)";
pub(crate) const DELETE_ORPHAN_RULE_DOCS: &str =
    "DELETE FROM rule_docs WHERE id NOT IN (SELECT id || '-rule' FROM reminders)";
pub(crate) const DELETE_ORPHAN_OCCURRENCE_DOCS: &str =
    "DELETE FROM occurrence_docs WHERE reminder_id NOT IN (SELECT id FROM reminders)";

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
