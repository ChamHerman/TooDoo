//! TooDoo's portable data module: reminders, rules and settings live in
//! SQLite and reach the Contract as portable storage requests.
//!
//! # Clock
//!
//! The core has no clock, so this module owns one. A host constructs
//! [`Toodoo::with_clock`] with the instant a call should treat as now; tests
//! use a fixed instant and [`Toodoo::default`] reads the native wall clock.
//! Every source also accepts one optional trailing `Number`: the instant to
//! use for that call instead of the injected clock (boot/snapshot first,
//! add after the text, act after the verb). Web hosts, which cannot be
//! constructed with an injected clock, pass it there.
//!
//! # Answers
//!
//! `boot` and `snapshot` answer `record([items, settings])`.
//!
//! An item is `record([id, title, kind, state, dueMillis, dueLabel, quiet,
//! sticky])` where `kind` is `oneShot`, `countdown` or `recurring`, and
//! `state` is `scheduled`, `due`, `snoozed` or `archived`.
//!
//! Settings is `record([schemaVersion, quietEnabled, quietStartMinutes,
//! quietEndMinutes, quietAlarmBehavior, quietNormalAndNagBehavior,
//! utcOffsetMinutes])`.
//!
//! `add` and `act` answer `record([ok, message])`. Rejections are data, not
//! transport errors: empty or timeless text, an unknown verb, a missing row
//! and a storage failure all arrive as `false` with a reason.
#![forbid(unsafe_code)]

mod storage;

use exact_plan::Value;
use exact_runner::{Answer, DataError, DataSource, Outcome, Store};
use serde_json::{json, Value as Json};
use std::collections::VecDeque;
use std::time::{SystemTime, UNIX_EPOCH};
use toodoo_core::backup::{self, BackupSnapshot};
use toodoo_core::byok;
use toodoo_core::health::{self, AlarmHealth, Severity};
use toodoo_core::probe;
use toodoo_core::model::{
    ByokConfig, ByokPreset,
    AlertMode, AnchorMode, IntervalUnit, Occurrence, Preferences, QuietAlarmBehavior, QuietHours,
    QuietNormalAndNagBehavior, Reminder, ReminderKind, ReminderState, ScheduleRule,
};
use toodoo_core::quick::{parse_quick, ParseOutcome};
use toodoo_core::time::{self, Millis};

/// Identity shared by the Contract bake and the data host.
pub const APP: &str = "com.toodoo.app";

/// The only portable capability this module uses.
pub const GRANTS: &str = "sqlite.open app:/data/toodoo.db";

const MINUTE_MS: Millis = 60_000;
const SNOOZE_MS: Millis = 10 * MINUTE_MS;

/// Trash keeps rows for a week; the History read purges anything older.
const TRASH_WINDOW_MS: Millis = 7 * 24 * 60 * MINUTE_MS;

/// Seeded into `settings` on every boot; `INSERT OR IGNORE` keeps the first
/// value, so later boots never overwrite a person's quiet hours.
const DEFAULT_QUIET_HOURS: &str = r#"{"enabled":false,"start_minutes":1380,"end_minutes":450,"alarm_behavior":"downgrade_to_silent","normal_and_nag_behavior":"post_silently_and_pause_nags"}"#;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Verb {
    Done,
    Snooze,
    Delete,
    Restore,
}

impl Verb {
    fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "done" => Self::Done,
            "snooze" => Self::Snooze,
            "delete" => Self::Delete,
            "restore" => Self::Restore,
            _ => return None,
        })
    }
}

struct PendingAction {
    id: String,
    verb: Verb,
    writing: bool,
}

/// A backup call waiting on SQLite: an export that reads every table, or an
/// import whose transaction has already been accepted.
enum BackupCall {
    Export(Millis),
    Imported(String),
}

/// Which boot request the next reply answers. Boot creates the schema in a
/// write transaction and then reads; SQLite transactions carry no queries.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BootPhase {
    Schema,
    Read,
}

/// The portable data source behind `app:/data/toodoo.db`.
pub struct Toodoo {
    clock: Millis,
    utc_offset_minutes: i32,
    sequence: u64,
    boot: Option<BootPhase>,
    actions: Vec<PendingAction>,
    backups: VecDeque<BackupCall>,
    byok_writes: VecDeque<String>,
}

impl Default for Toodoo {
    fn default() -> Self {
        Self::with_clock(wall_clock())
    }
}

impl Toodoo {
    /// A source whose "now" is fixed at `now`, for deterministic hosts.
    pub fn with_clock(now: Millis) -> Self {
        Self::with_clock_and_offset(now, 0)
    }

    /// A fixed clock plus the UTC offset used for quiet hours and labels.
    pub fn with_clock_and_offset(now: Millis, utc_offset_minutes: i32) -> Self {
        Self {
            clock: now,
            utc_offset_minutes,
            sequence: 0,
            boot: None,
            actions: Vec::new(),
            backups: VecDeque::new(),
            byok_writes: VecDeque::new(),
        }
    }

    fn instant(&self, args: &[Value], index: usize) -> Millis {
        args.get(index)
            .and_then(Value::as_number)
            .map(|number| number as Millis)
            .unwrap_or(self.clock)
    }

    fn next_id(&mut self, now: Millis) -> String {
        self.sequence += 1;
        format!("rem-{now}-{}", self.sequence)
    }

    fn schema_commands() -> Vec<Json> {
        vec![
            storage::execute(storage::CREATE_REMINDERS, json!([])),
            storage::execute(storage::CREATE_RULES, json!([])),
            storage::execute(storage::CREATE_SETTINGS, json!([])),
            storage::execute(storage::CREATE_REMINDERS_INDEX, json!([])),
            storage::execute(storage::CREATE_REMINDER_DOCS, json!([])),
            storage::execute(storage::CREATE_RULE_DOCS, json!([])),
            storage::execute(storage::CREATE_OCCURRENCE_DOCS, json!([])),
            storage::execute(probe::PROOF_TABLE_SQL, json!([])),
            storage::execute(storage::SEED_SETTINGS, json!([DEFAULT_QUIET_HOURS])),
            storage::execute(
                storage::SEED_PREFERENCES,
                json!([preferences_text(&Preferences::default())]),
            ),
        ]
    }

    fn read_commands() -> Vec<Json> {
        vec![
            storage::query(storage::SELECT_LIVE_REMINDERS, json!([])),
            storage::query(storage::SELECT_SETTINGS, json!([])),
        ]
    }

    /// Parses and validates one typed line into a domain reminder plus, for a
    /// repeat, the rule that derives its first occurrence.
    fn plan_add(&mut self, text: &str, now: Millis) -> Result<(Reminder, Option<ScheduleRule>), String> {
        let draft = match parse_quick(text, now, self.utc_offset_minutes) {
            ParseOutcome::Draft(draft) => draft,
            ParseOutcome::Empty => return Err("Tell me what to remember.".into()),
        };
        if !Reminder::title_is_valid(&draft.title) {
            return Err("A reminder needs a title of 1 to 200 characters.".into());
        }
        if draft.needs_time() {
            return Err("Say when, for example \"in 20 minutes\" or \"at 7:30pm\".".into());
        }

        let id = self.next_id(now);
        let trigger = draft.trigger_at.unwrap_or(now);
        let mut reminder = Reminder::new_one_shot(
            id.clone(),
            &draft.title,
            trigger,
            self.utc_offset_minutes,
            now,
        )
        .map_err(|error| error.to_string())?;
        reminder.kind = draft.kind;
        reminder.alert_mode = draft.alert_mode;

        let rule = if draft.kind == ReminderKind::Recurring {
            let rule = ScheduleRule {
                reminder_id: id,
                interval_value: draft.interval_value.unwrap_or(1),
                interval_unit: draft.interval_unit.unwrap_or(IntervalUnit::Days),
                anchor_mode: AnchorMode::FixedClock,
                active_hours_start: None,
                active_hours_end: None,
                weekdays_mask: None,
                end_at: None,
                max_occurrences: None,
                issued_occurrences: 0,
            };
            rule.validate().map_err(|error| error.to_string())?;
            let due = toodoo_core::schedule::next_after(&reminder, &rule, now)
                .ok_or_else(|| "That repeat never fires.".to_string())?;
            reminder.next_occurrence_at = Some(due);
            Some(rule)
        } else {
            None
        };
        Ok((reminder, rule))
    }

    fn add_commands(
        reminder: &Reminder,
        rule: Option<&ScheduleRule>,
    ) -> Result<Vec<Json>, String> {
        let due = reminder.due_at().unwrap_or(reminder.scheduled_at);
        let rule_id = rule.map(|rule| format!("{}-rule", rule.reminder_id));
        let mut commands = vec![
            storage::execute(
                storage::INSERT_REMINDER,
                json!([
                    reminder.id,
                    reminder.title,
                    kind_name(reminder.kind),
                    state_name(reminder.state),
                    due,
                    reminder.created_at,
                    alert_name(reminder.alert_mode),
                    i64::from(reminder.sticky),
                    rule_id,
                ]),
            ),
            storage::execute(
                storage::UPSERT_REMINDER_DOC,
                json!([reminder.id, record_text(reminder)?]),
            ),
        ];
        if let Some(rule) = rule {
            commands.push(storage::execute(
                storage::INSERT_RULE,
                json!([
                    format!("{}-rule", rule.reminder_id),
                    "recurring",
                    rule.interval_value,
                    interval_name(rule.interval_unit),
                    reminder.scheduled_at,
                    active_days_mask(rule),
                    rule.active_hours_start.unwrap_or(0),
                    rule.active_hours_end.unwrap_or(1440),
                ]),
            ));
            commands.push(storage::execute(
                storage::UPSERT_RULE_DOC,
                json!([format!("{}-rule", rule.reminder_id), record_text(rule)?]),
            ));
        }
        Ok(commands)
    }

    fn view(&self, reminders: &[Json], settings: &[Json], now: Millis) -> Result<Value, String> {
        let settings = Settings::from_rows(settings)?;
        let mut items = Vec::with_capacity(reminders.len());
        for row in reminders {
            let cells = row
                .as_array()
                .ok_or_else(|| "A reminder row is not a cell list.".to_string())?;
            items.push(item_row(cells, &settings, now, self.utc_offset_minutes)?);
        }
        Ok(Value::record(vec![
            Value::list(items),
            settings.value(self.utc_offset_minutes),
        ]))
    }

    /// History answers `record([items])` alone: a trashed row's label is its
    /// deletion time, and the list is the same item shape the home screen shows.
    fn history_view(&self, rows: &[Json], settings: &Settings, now: Millis) -> Result<Value, String> {
        let mut items = Vec::with_capacity(rows.len());
        for row in rows {
            let cells = row
                .as_array()
                .ok_or_else(|| "A reminder row is not a cell list.".to_string())?;
            items.push(item_row(cells, settings, now, self.utc_offset_minutes)?);
        }
        Ok(Value::record(vec![Value::list(items)]))
    }

    fn parse_act(&mut self, args: &[Value], outcome: Outcome) -> Result<Answer, DataError> {
        let id = args.first().and_then(Value::as_str).unwrap_or_default();
        let verb = args.get(1).and_then(Value::as_str).and_then(Verb::parse);
        let index = self
            .actions
            .iter()
            .position(|action| action.id == id && Some(action.verb) == verb)
            .ok_or_else(|| DataError::Unavailable("That action is no longer pending.".into()))?;

        let reply = storage::response(outcome);
        let action = self.actions.remove(index);
        if action.writing {
            return Ok(Answer::Now(match reply {
                Ok(_) => answer_flag(true, ""),
                Err(message) => answer_flag(false, &message),
            }));
        }

        let reply = reply.map_err(DataError::Unavailable)?;
        let rows = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
        let Some(row) = rows.first() else {
            return Ok(Answer::Now(answer_flag(
                false,
                "That reminder no longer exists.",
            )));
        };
        let cells = row
            .as_array()
            .ok_or_else(|| DataError::Unavailable("A reminder row is not a cell list.".into()))?;
        let now = self.instant(args, 2);
        let mut reminder = reminder_from_cells(cells, now, self.utc_offset_minutes)?;
        if let Err(message) = apply_verb(&mut reminder, action.verb, now) {
            return Ok(Answer::Now(answer_flag(false, &message)));
        }

        self.actions.push(PendingAction {
            id: action.id,
            verb: action.verb,
            writing: true,
        });
        let deleted = reminder.deleted_at.map(Json::from).unwrap_or(Json::Null);
        let doc = record_text(&reminder)
            .map_err(|message| DataError::Unavailable(format!("A reminder did not serialize: {message}")))?;
        Ok(storage::transaction(vec![
            storage::execute(
                storage::UPDATE_REMINDER,
                json!([
                    state_name(reminder.state),
                    reminder.due_at().unwrap_or(reminder.scheduled_at),
                    deleted,
                    reminder.id,
                ]),
            ),
            storage::execute(storage::UPSERT_REMINDER_DOC, json!([reminder.id, doc])),
        ]))
    }

    /// Reads every table and returns Backup v1 JSON.
    fn export_answer(&mut self, now: Millis) -> Result<Answer, DataError> {
        self.backups.push_back(BackupCall::Export(now));
        Ok(storage::read(vec![
            storage::query(storage::SELECT_ALL_REMINDERS_FULL, json!([])),
            storage::query(storage::SELECT_ALL_RULE_DOCS, json!([])),
            storage::query(storage::SELECT_ALL_OCCURRENCE_DOCS, json!([])),
            storage::query(storage::SELECT_SETTINGS, json!([])),
        ]))
    }

    fn parse_export(&mut self, outcome: Outcome) -> Result<Answer, DataError> {
        let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
        let now = match self.backups.pop_front() {
            Some(BackupCall::Export(now)) => now,
            _ => return Err(DataError::Unavailable("An export was not expected.".into())),
        };
        let reminders = storage::result_rows(&reply, 3).map_err(DataError::Unavailable)?;
        let rules = storage::result_rows(&reply, 2).map_err(DataError::Unavailable)?;
        let occurrences = storage::result_rows(&reply, 1).map_err(DataError::Unavailable)?;
        let settings = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;

        let settings = Settings::from_rows(&settings).map_err(DataError::Unavailable)?;
        let mut records = Vec::with_capacity(reminders.len());
        for row in reminders {
            let cells = row
                .as_array()
                .ok_or_else(|| DataError::Unavailable("A reminder row is not a cell list.".into()))?;
            records.push(reminder_from_cells(cells, now, self.utc_offset_minutes)?);
        }
        let rules = record_list::<ScheduleRule>(&rules)?;
        let occurrences = record_list::<Occurrence>(&occurrences)?;
        // Orphan records (a purged row's rule) would make the file refuse to
        // decode, so an export carries only documents its reminders own.
        let exported: std::collections::HashSet<&str> =
            records.iter().map(|reminder| reminder.id.as_str()).collect();
        let rules = rules
            .into_iter()
            .filter(|rule| exported.contains(rule.reminder_id.as_str()))
            .collect();
        let occurrences = occurrences
            .into_iter()
            .filter(|occurrence| exported.contains(occurrence.reminder_id.as_str()))
            .collect();
        let snapshot = BackupSnapshot {
            exported_at: now,
            reminders: records,
            rules,
            occurrences,
            quiet_hours: settings.quiet,
            preferences: settings.preferences,
            byok: None,
        };
        let text = backup::encode(&snapshot);
        Ok(Answer::Now(Value::record(vec![Value::str(&text)])))
    }

    fn begin_import(&mut self, args: &[Value], store: &mut Store) -> Result<Answer, DataError> {
        let raw = args.first().and_then(Value::as_str).unwrap_or_default();
        if raw.trim().is_empty() {
            return Ok(Answer::Now(answer_flag(false, "Paste a backup file first.")));
        }
        let snapshot = match backup::decode(raw) {
            Ok(snapshot) => snapshot,
            Err(error) => return Ok(Answer::Now(answer_flag(false, &error.to_string()))),
        };
        let commands = match import_commands(&snapshot) {
            Ok(commands) => commands,
            Err(message) => return Ok(Answer::Now(answer_flag(false, &message))),
        };
        let count = snapshot.reminders.len();
        let message = match count {
            1 => "Imported 1 reminder.".to_string(),
            other => format!("Imported {other} reminders."),
        };
        store.observe_external_read();
        self.backups.push_back(BackupCall::Imported(message));
        Ok(storage::transaction(commands))
    }

    fn parse_import(&mut self, outcome: Outcome) -> Result<Answer, DataError> {
        let reply = storage::response(outcome);
        match self.backups.pop_front() {
            Some(BackupCall::Imported(message)) => Ok(Answer::Now(match reply {
                Ok(_) => answer_flag(true, &message),
                Err(error) => answer_flag(false, &error),
            })),
            _ => Err(DataError::Unavailable("An import was not expected.".into())),
        }
    }
}

impl DataSource for Toodoo {
    fn app_id(&self) -> &str {
        APP
    }

    fn grants(&self) -> &str {
        GRANTS
    }

    fn query(&mut self, source: &str, _: &[Value]) -> Result<Value, DataError> {
        Err(DataError::UnknownSource(source.into()))
    }

    fn answer(
        &mut self,
        store: &mut Store,
        source: &str,
        args: &[Value],
    ) -> Result<Answer, DataError> {
        match source {
            "boot" => {
                self.boot = Some(BootPhase::Schema);
                Ok(storage::transaction(Self::schema_commands()))
            }
            "snapshot" => {
                store.observe_external_read();
                Ok(storage::read(Self::read_commands()))
            }
            "setQuiet" => {
                let enabled = args.first().and_then(Value::as_bool).unwrap_or(false);
                let start = args.get(1).map(|value| number_or(value, 0)).unwrap_or(0);
                let end = args.get(2).map(|value| number_or(value, 0)).unwrap_or(0);
                let alarm = args.get(3).and_then(Value::as_str).unwrap_or("downgrade_to_silent");
                let normal = args
                    .get(4)
                    .and_then(Value::as_str)
                    .unwrap_or("post_silently_and_pause_nags");
                store.observe_external_read();
                Ok(storage::transaction(vec![storage::execute(
                    storage::SET_QUIET,
                    json!([quiet_json(enabled, start, end, alarm, normal)]),
                )]))
            }
            "health" => {
                store.observe_external_read();
                Ok(storage::read(vec![storage::query(
                    storage::SELECT_SETTINGS,
                    json!([]),
                )]))
            }
            "reportHealth" => {
                let raw = args.first().and_then(Value::as_str).unwrap_or_default();
                let facts: AlarmHealth = match serde_json::from_str(raw) {
                    Ok(facts) => facts,
                    Err(_) => {
                        return Ok(Answer::Now(answer_flag(false, "Those health facts are unreadable.")));
                    }
                };
                let text = serde_json::to_string(&facts)
                    .map_err(|error| DataError::Unavailable(error.to_string()))?;
                store.observe_external_read();
                Ok(storage::transaction(vec![storage::execute(
                    storage::PUT_SETTING,
                    json!(["health_facts", text]),
                )]))
            }
            "dismissHealth" => {
                let codes = args.first().and_then(Value::as_str).unwrap_or_default();
                let known = args.get(1).and_then(Value::as_str).unwrap_or_default();
                let mut merged: Vec<&str> = Vec::new();
                for code in codes.split(',').chain(known.split(',')) {
                    let code = code.trim();
                    if !code.is_empty() && !merged.contains(&code) {
                        merged.push(code);
                    }
                }
                store.observe_external_read();
                Ok(storage::transaction(vec![storage::execute(
                    storage::PUT_SETTING,
                    json!(["health_dismissed", merged.join(",")]),
                )]))
            }
            "setByok" => {
                let preset = args.first().and_then(Value::as_str).unwrap_or("openai");
                let base_url = args.get(1).and_then(Value::as_str).unwrap_or_default().trim();
                let model = args.get(2).and_then(Value::as_str).unwrap_or_default().trim();
                let Some(preset) = byok_preset_from_name(preset) else {
                    return Ok(Answer::Now(answer_flag(false, "Pick a known provider preset.")));
                };
                if base_url.is_empty() || model.is_empty() {
                    return Ok(Answer::Now(answer_flag(
                        false,
                        "A base URL and a model name are required.",
                    )));
                }
                let assessment = byok::assess_endpoint(base_url);
                if !assessment.allowed {
                    return Ok(Answer::Now(answer_flag(
                        false,
                        assessment.reason.as_deref().unwrap_or("That endpoint is refused."),
                    )));
                }
                let config = ByokConfig {
                    preset,
                    base_url: base_url.to_string(),
                    model: model.to_string(),
                };
                let text = serde_json::to_string(&config).map_err(|error| {
                    DataError::Unavailable(format!("The provider did not serialize: {error}"))
                })?;
                self.byok_writes.push_back("Provider saved.".to_string());
                store.observe_external_read();
                Ok(storage::transaction(vec![storage::execute(
                    storage::PUT_SETTING,
                    json!(["byok", text]),
                )]))
            }
            "assessByok" => {
                let base_url = args.first().and_then(Value::as_str).unwrap_or_default();
                let assessment = byok::assess_endpoint(base_url);
                let message = assessment.reason.unwrap_or_else(|| {
                    if assessment.cleartext_lan {
                        "Allowed: local network over http.".to_string()
                    } else {
                        "Allowed: https endpoint.".to_string()
                    }
                });
                Ok(Answer::Now(Value::record(vec![
                    Value::Bool(assessment.allowed),
                    Value::str(&message),
                ])))
            }
            "backupExport" => {
                let now = self.instant(args, 0);
                self.export_answer(now)
            }
            "backupImport" => self.begin_import(args, store),
            "probe" => {
                let now = self.instant(args, 0);
                let line = args.get(1).and_then(Value::as_str).unwrap_or_default();
                let generation = args
                    .get(2)
                    .and_then(Value::as_number)
                    .unwrap_or(0.0)
                    .max(0.0) as u64;
                match probe::from_line(now, line, self.utc_offset_minutes, generation) {
                    Ok(proof) => {
                        store.observe_external_read();
                        Ok(storage::read(vec![
                            storage::execute(
                                probe::PROOF_INSERT_SQL,
                                json!([
                                    proof.id,
                                    proof.title,
                                    proof.created_at,
                                    proof.trigger_at,
                                    proof.generation as f64,
                                ]),
                            ),
                            storage::query(probe::PROOF_LAST_SQL, json!([])),
                        ]))
                    }
                    Err(error) => Ok(Answer::Now(probe_refusal(&error.to_string()))),
                }
            }
            "add" => {
                let text = args.first().and_then(Value::as_str).unwrap_or_default();
                let now = self.instant(args, 1);
                match self.plan_add(text, now) {
                    Ok((reminder, rule)) => match Self::add_commands(&reminder, rule.as_ref()) {
                        Ok(commands) => Ok(storage::transaction(commands)),
                        Err(message) => Ok(Answer::Now(answer_flag(false, &message))),
                    },
                    Err(message) => Ok(Answer::Now(answer_flag(false, &message))),
                }
            }
            "act" => {
                let id = args
                    .first()
                    .and_then(Value::as_str)
                    .ok_or_else(|| DataError::Unavailable("An action needs a reminder id.".into()))?;
                let verb = args
                    .get(1)
                    .and_then(Value::as_str)
                    .and_then(Verb::parse)
                    .ok_or_else(|| {
                        DataError::Unavailable("Use done, snooze, delete or restore.".into())
                    })?;
                store.observe_external_read();
                self.actions.push(PendingAction {
                    id: id.to_owned(),
                    verb,
                    writing: false,
                });
                Ok(storage::read(vec![storage::query(
                    storage::SELECT_REMINDER_FULL,
                    json!([id]),
                )]))
            }
            "probeLast" => Ok(storage::read(vec![storage::query(
                probe::PROOF_LAST_SQL,
                json!([]),
            )])),
            "history" => {
                store.observe_external_read();
                let now = self.instant(args, 0);
                // Purged rows take their records with them; the read stays one
                // round trip because only "sqlite" accepts a query beside writes.
                Ok(storage::read(vec![
                    storage::execute(
                        storage::PURGE_TRASH,
                        json!([now.saturating_sub(TRASH_WINDOW_MS)]),
                    ),
                    storage::execute(storage::DELETE_ORPHAN_REMINDER_DOCS, json!([])),
                    storage::execute(storage::DELETE_ORPHAN_RULE_DOCS, json!([])),
                    storage::execute(storage::DELETE_ORPHAN_OCCURRENCE_DOCS, json!([])),
                    storage::query(storage::SELECT_HISTORY, json!([])),
                ]))
            }
            _ => Err(DataError::UnknownSource(source.into())),
        }
    }

    fn parse(
        &mut self,
        _: &mut Store,
        source: &str,
        args: &[Value],
        outcome: Outcome,
    ) -> Result<Answer, DataError> {
        match source {
            "boot" => match self.boot.take() {
                Some(BootPhase::Schema) => {
                    storage::response(outcome).map_err(DataError::Unavailable)?;
                    self.boot = Some(BootPhase::Read);
                    Ok(storage::read(Self::read_commands()))
                }
                Some(BootPhase::Read) => {
                    let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                    let now = self.instant(args, 0);
                    let reminders = storage::result_rows(&reply, 1).map_err(DataError::Unavailable)?;
                    let settings = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                    Ok(Answer::Now(self.view(reminders, settings, now).map_err(DataError::Unavailable)?))
                }
                None => Err(DataError::Unavailable("Boot is not pending.".into())),
            },
            "snapshot" => {
                let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                let now = self.instant(args, 0);
                let reminders = storage::result_rows(&reply, 1).map_err(DataError::Unavailable)?;
                let settings = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                Ok(Answer::Now(self.view(reminders, settings, now).map_err(DataError::Unavailable)?))
            }
            "add" => Ok(Answer::Now(match storage::response(outcome) {
                Ok(_) => answer_flag(true, ""),
                Err(message) => answer_flag(false, &message),
            })),
            "act" => self.parse_act(args, outcome),
            "health" => {
                let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                let rows = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                let settings = Settings::from_rows(&rows).map_err(DataError::Unavailable)?;
                Ok(Answer::Now(health_view(&settings)))
            }
            "reportHealth" => Ok(Answer::Now(match storage::response(outcome) {
                Ok(_) => answer_flag(true, "Health reported."),
                Err(error) => answer_flag(false, &error),
            })),
            "dismissHealth" => Ok(Answer::Now(match storage::response(outcome) {
                Ok(_) => answer_flag(true, "Hidden until something new needs attention."),
                Err(error) => answer_flag(false, &error),
            })),
            "setByok" => {
                let message = self
                    .byok_writes
                    .pop_front()
                    .ok_or_else(|| DataError::Unavailable("A provider save was not expected.".into()))?;
                Ok(Answer::Now(match storage::response(outcome) {
                    Ok(_) => answer_flag(true, &message),
                    Err(error) => answer_flag(false, &error),
                }))
            }
            "backupExport" => self.parse_export(outcome),
            "backupImport" => self.parse_import(outcome),
            "probeLast" => {
                let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                let rows = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                Ok(Answer::Now(probe_view(rows.first())))
            }
            "probe" => {
                let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                let rows = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                Ok(Answer::Now(probe_view(rows.first())))
            }
            "history" => {
                let reply = storage::response(outcome).map_err(DataError::Unavailable)?;
                let now = self.instant(args, 0);
                let rows = storage::result_rows(&reply, 0).map_err(DataError::Unavailable)?;
                let settings = Settings {
                    schema_version: 1,
                    quiet: QuietHours::default(),
                    preferences: Preferences::default(),
                    byok: None,
                    health_facts: None,
                    health_dismissed: Vec::new(),
                };
                Ok(Answer::Now(
                    self.history_view(rows, &settings, now)
                        .map_err(DataError::Unavailable)?,
                ))
            }
            "setQuiet" => Ok(Answer::Now(match storage::response(outcome) {
                Ok(_) => answer_flag(true, ""),
                Err(message) => answer_flag(false, &message),
            })),
            _ => Err(DataError::UnknownSource(source.into())),
        }
    }
}

fn answer_flag(ok: bool, message: &str) -> Value {
    Value::record(vec![Value::Bool(ok), Value::str(message)])
}

/// `ProbeView`: the last closed-UI handoff, cells `ok, message, id, title,
/// createdAt, triggerAt, generation`.
fn probe_view(row: Option<&Json>) -> Value {
    let cells = match row.and_then(Json::as_array) {
        Some(cells) => cells,
        None => return probe_refusal("No handoff yet."),
    };
    if cells.len() < 5 {
        return probe_refusal("The handoff row is incomplete.");
    }
    let text = |index: usize| storage::cell_text(&cells[index]).unwrap_or_default();
    let number = |index: usize| storage::cell_int(&cells[index]).unwrap_or(0) as f64;
    let id = text(0);
    let title = text(1);
    Value::record(vec![
        Value::Bool(true),
        Value::str(""),
        Value::str(&id),
        Value::str(&title),
        Value::Number(number(2)),
        Value::Number(number(3)),
        Value::Number(number(4)),
    ])
}

fn probe_refusal(message: &str) -> Value {
    Value::record(vec![
        Value::Bool(false),
        Value::str(message),
        Value::str(""),
        Value::str(""),
        Value::Number(0.0),
        Value::Number(0.0),
        Value::Number(0.0),
    ])
}

fn number_or(value: &Value, fallback: i64) -> i64 {
    value.as_number().map(|number| number as i64).unwrap_or(fallback)
}

/// The stored shape of `settings.quiet_hours`; the two behaviour names are the
/// snake_case spellings the model serializes, so a round trip keeps them.
fn quiet_json(enabled: bool, start: i64, end: i64, alarm: &str, normal: &str) -> String {
    format!(
        r#"{{"enabled":{enabled},"start_minutes":{start},"end_minutes":{end},"alarm_behavior":"{alarm}","normal_and_nag_behavior":"{normal}"}}"#
    )
}

fn apply_verb(reminder: &mut Reminder, verb: Verb, now: Millis) -> Result<(), String> {
    match verb {
        Verb::Done => reminder.archive(now),
        Verb::Snooze => {
            let due = reminder.due_at().unwrap_or(now);
            reminder
                .snooze(due.max(now) + SNOOZE_MS, now)
                .map_err(|error| error.to_string())?;
        }
        Verb::Delete => reminder.soft_delete(now),
        Verb::Restore => reminder.restore(now),
    }
    Ok(())
}

fn reminder_from_row(row: &[Json], now: Millis, offset: i32) -> Result<Reminder, DataError> {
    let invalid = |message: String| DataError::Unavailable(message);
    if row.len() < 10 {
        return Err(DataError::Unavailable(
            "A reminder row has fewer columns than expected.".into(),
        ));
    }
    let id = storage::cell_text(&row[0]).map_err(invalid)?;
    let title = storage::cell_text(&row[1]).map_err(invalid)?;
    let kind = kind_from_name(&storage::cell_text(&row[2]).map_err(invalid)?).map_err(invalid)?;
    let state = state_from_name(&storage::cell_text(&row[3]).map_err(invalid)?).map_err(invalid)?;
    let due = storage::cell_int(&row[4]).map_err(invalid)?;
    let created = storage::cell_int(&row[5]).map_err(invalid)?;
    let alert = alert_from_name(&storage::cell_text(&row[6]).map_err(invalid)?).map_err(invalid)?;
    let sticky = storage::cell_bool(&row[7]).map_err(invalid)?;
    let deleted = if row[9].is_null() {
        None
    } else {
        Some(storage::cell_int(&row[9]).map_err(invalid)?)
    };

    let mut reminder = Reminder::new_one_shot(id, title, due, offset, now).map_err(|error| {
        DataError::Unavailable(error.to_string())
    })?;
    reminder.kind = kind;
    reminder.state = state;
    reminder.alert_mode = alert;
    reminder.sticky = sticky;
    reminder.created_at = created;
    reminder.updated_at = created;
    reminder.deleted_at = deleted;
    reminder.snoozed_until = (state == ReminderState::Snoozed).then_some(due);
    Ok(reminder)
}

/// Reads a row the full-record read produced: the narrow cells first, then the
/// stored JSON, so older rows without a record still load.
fn reminder_from_cells(cells: &[Json], now: Millis, offset: i32) -> Result<Reminder, DataError> {
    if let Some(payload) = cells.get(10) {
        if let Ok(text) = storage::cell_text(payload) {
            if let Ok(reminder) = serde_json::from_str::<Reminder>(&text) {
                return Ok(reminder);
            }
        }
    }
    if cells.len() < 10 {
        return Err(DataError::Unavailable(
            "A reminder row has fewer columns than expected.".into(),
        ));
    }
    reminder_from_row(&cells[..10], now, offset)
}

fn record_text<T: serde::Serialize>(record: &T) -> Result<String, String> {
    serde_json::to_string(record).map_err(|error| error.to_string())
}

fn preferences_text(preferences: &Preferences) -> String {
    serde_json::to_string(preferences).unwrap_or_else(|_| "{}".into())
}

fn record_list<T: serde::de::DeserializeOwned>(rows: &[Json]) -> Result<Vec<T>, DataError> {
    let mut records = Vec::with_capacity(rows.len());
    for row in rows {
        let cells = row
            .as_array()
            .ok_or_else(|| DataError::Unavailable("A row is not a cell list.".into()))?;
        let payload = cells
            .first()
            .ok_or_else(|| DataError::Unavailable("A row has no payload.".into()))?;
        let text = storage::cell_text(payload).map_err(DataError::Unavailable)?;
        let record = serde_json::from_str::<T>(&text).map_err(|error| {
            DataError::Unavailable(format!("A stored record is not readable: {error}"))
        })?;
        records.push(record);
    }
    Ok(records)
}

/// Everything an import writes, in one transaction: the narrow rows the list
/// reads, the full records, occurrences and preferences, after clearing the
/// state the snapshot replaces.
fn import_commands(snapshot: &BackupSnapshot) -> Result<Vec<Json>, String> {
    let mut commands = vec![
        storage::execute(storage::DELETE_REMINDERS, json!([])),
        storage::execute(storage::DELETE_RULES, json!([])),
        storage::execute(storage::DELETE_REMINDER_DOCS, json!([])),
        storage::execute(storage::DELETE_RULE_DOCS, json!([])),
        storage::execute(storage::DELETE_OCCURRENCE_DOCS, json!([])),
    ];
    for reminder in &snapshot.reminders {
        let due = reminder.due_at().unwrap_or(reminder.scheduled_at);
        let rule_id = snapshot
            .rule_for(&reminder.id)
            .map(|_| format!("{}-rule", reminder.id));
        let deleted = reminder.deleted_at.map(Json::from).unwrap_or(Json::Null);
        commands.push(storage::execute(
            storage::INSERT_REMINDER_IMPORT,
            json!([
                reminder.id,
                reminder.title,
                kind_name(reminder.kind),
                state_name(reminder.state),
                due,
                reminder.created_at,
                alert_name(reminder.alert_mode),
                i64::from(reminder.sticky),
                rule_id,
                deleted,
            ]),
        ));
        commands.push(storage::execute(
            storage::UPSERT_REMINDER_DOC,
            json!([reminder.id, record_text(reminder)?]),
        ));
        if let Some(rule) = snapshot.rule_for(&reminder.id) {
            let id = format!("{}-rule", reminder.id);
            commands.push(storage::execute(
                storage::INSERT_RULE,
                json!([
                    id,
                    "recurring",
                    rule.interval_value,
                    interval_name(rule.interval_unit),
                    reminder.scheduled_at,
                    active_days_mask(rule),
                    rule.active_hours_start.unwrap_or(0),
                    rule.active_hours_end.unwrap_or(1440),
                ]),
            ));
            commands.push(storage::execute(
                storage::UPSERT_RULE_DOC,
                json!([id, record_text(rule)?]),
            ));
        }
    }
    for occurrence in &snapshot.occurrences {
        commands.push(storage::execute(
            storage::UPSERT_OCCURRENCE_DOC,
            json!([
                occurrence.id,
                occurrence.reminder_id,
                record_text(occurrence)?,
            ]),
        ));
    }
    let quiet = &snapshot.quiet_hours;
    commands.push(storage::execute(
        storage::PUT_SETTING,
        json!([
            "quiet_hours",
            quiet_json(
                quiet.enabled,
                i64::from(quiet.start_minutes),
                i64::from(quiet.end_minutes),
                quiet_alarm_name(quiet.alarm_behavior),
                quiet_normal_name(quiet.normal_and_nag_behavior),
            ),
        ]),
    ));
    commands.push(storage::execute(
        storage::PUT_SETTING,
        json!(["preferences", preferences_text(&snapshot.preferences)]),
    ));
    Ok(commands)
}

/// The seven weekday bits the narrow rule column keeps, from a rule's mask.
fn active_days_mask(rule: &ScheduleRule) -> i64 {
    i64::from(rule.weekdays_mask.unwrap_or(127) & 127)
}

fn item_row(row: &[Json], settings: &Settings, now: Millis, offset: i32) -> Result<Value, String> {
    if row.len() < 8 {
        return Err("A reminder row has fewer columns than expected.".into());
    }
    let id = storage::cell_text(&row[0])?;
    let title = storage::cell_text(&row[1])?;
    let kind = match storage::cell_text(&row[2])?.as_str() {
        "one_shot_datetime" => "oneShot",
        "countdown" => "countdown",
        "recurring" => "recurring",
        other => return Err(format!("Unknown reminder kind '{other}'.")),
    };
    let stored = storage::cell_text(&row[3])?;
    let due = storage::cell_int(&row[4])?;
    let sticky = storage::cell_bool(&row[7])?;
    Ok(Value::record(vec![
        Value::str(&id),
        Value::str(&title),
        Value::str(kind),
        Value::str(display_state(&stored, due, now)),
        Value::Number(due as f64),
        Value::str(&due_label(due, now, offset)),
        Value::Bool(settings.quiet.is_active_at(due, offset)),
        Value::Bool(sticky),
    ]))
}

fn display_state(stored: &str, due: Millis, now: Millis) -> &'static str {
    match stored {
        "archived" => "archived",
        "snoozed" if due > now => "snoozed",
        _ if due <= now => "due",
        _ => "scheduled",
    }
}

fn due_label(due: Millis, now: Millis, offset: i32) -> String {
    let delta = due - now;
    if delta <= 0 {
        return "now".into();
    }
    let minutes = (delta + MINUTE_MS - 1) / MINUTE_MS;
    if minutes <= 60 {
        return format!("in {minutes} min");
    }
    let minute = time::minute_of_day(due, offset);
    format!("{:02}:{:02}", minute / 60, minute % 60)
}

fn kind_name(kind: ReminderKind) -> &'static str {
    match kind {
        ReminderKind::OneShotDatetime => "one_shot_datetime",
        ReminderKind::Countdown => "countdown",
        ReminderKind::Recurring => "recurring",
    }
}

fn kind_from_name(name: &str) -> Result<ReminderKind, String> {
    match name {
        "one_shot_datetime" => Ok(ReminderKind::OneShotDatetime),
        "countdown" => Ok(ReminderKind::Countdown),
        "recurring" => Ok(ReminderKind::Recurring),
        other => Err(format!("Unknown reminder kind '{other}'.")),
    }
}

fn state_name(state: ReminderState) -> &'static str {
    match state {
        ReminderState::Scheduled => "scheduled",
        ReminderState::Due => "due",
        ReminderState::Snoozed => "snoozed",
        ReminderState::Completed => "completed",
        ReminderState::Archived => "archived",
        ReminderState::Deleted => "deleted",
    }
}

fn state_from_name(name: &str) -> Result<ReminderState, String> {
    match name {
        "scheduled" => Ok(ReminderState::Scheduled),
        "due" => Ok(ReminderState::Due),
        "snoozed" => Ok(ReminderState::Snoozed),
        "completed" => Ok(ReminderState::Completed),
        "archived" => Ok(ReminderState::Archived),
        "deleted" => Ok(ReminderState::Deleted),
        other => Err(format!("Unknown reminder state '{other}'.")),
    }
}

fn alert_name(mode: AlertMode) -> &'static str {
    match mode {
        AlertMode::Normal => "normal",
        AlertMode::Alarm => "alarm",
    }
}

fn alert_from_name(name: &str) -> Result<AlertMode, String> {
    match name {
        "normal" => Ok(AlertMode::Normal),
        "alarm" => Ok(AlertMode::Alarm),
        other => Err(format!("Unknown alert mode '{other}'.")),
    }
}

fn interval_name(unit: IntervalUnit) -> &'static str {
    match unit {
        IntervalUnit::Minutes => "minutes",
        IntervalUnit::Hours => "hours",
        IntervalUnit::Days => "days",
        IntervalUnit::Weeks => "weeks",
        IntervalUnit::Months => "months",
    }
}

fn quiet_alarm_name(behavior: QuietAlarmBehavior) -> &'static str {
    match behavior {
        QuietAlarmBehavior::DowngradeToSilent => "downgrade_to_silent",
        QuietAlarmBehavior::RingNormally => "ring_normally",
    }
}

fn quiet_normal_name(behavior: QuietNormalAndNagBehavior) -> &'static str {
    match behavior {
        QuietNormalAndNagBehavior::PostSilentlyAndPauseNags => "post_silently_and_pause_nags",
        QuietNormalAndNagBehavior::DeferToEnd => "defer_to_end",
        QuietNormalAndNagBehavior::Skip => "skip",
    }
}

struct Settings {
    schema_version: i64,
    quiet: QuietHours,
    preferences: Preferences,
    byok: Option<ByokConfig>,
    health_facts: Option<AlarmHealth>,
    health_dismissed: Vec<String>,
}

impl Settings {
    fn from_rows(rows: &[Json]) -> Result<Self, String> {
        let mut settings = Self {
            schema_version: 1,
            quiet: QuietHours::default(),
            preferences: Preferences::default(),
            byok: None,
            health_facts: None,
            health_dismissed: Vec::new(),
        };
        for row in rows {
            let cells = row
                .as_array()
                .ok_or_else(|| "A settings row is not a cell list.".to_string())?;
            if cells.len() < 2 {
                return Err("A settings row has fewer columns than expected.".into());
            }
            let key = storage::cell_text(&cells[0])?;
            let value = storage::cell_text(&cells[1])?;
            match key.as_str() {
                "schema_version" => settings.schema_version = value.parse().unwrap_or(1),
                "quiet_hours" => settings.quiet = quiet_from_json(&value),
                "preferences" => {
                    if let Ok(preferences) = serde_json::from_str::<Preferences>(&value) {
                        settings.preferences = preferences;
                    }
                }
                "byok" => {
                    if let Ok(byok) = serde_json::from_str::<ByokConfig>(&value) {
                        settings.byok = Some(byok);
                    }
                }
                "health_facts" => {
                    if let Ok(facts) = serde_json::from_str::<AlarmHealth>(&value) {
                        settings.health_facts = Some(facts);
                    }
                }
                "health_dismissed" => {
                    settings.health_dismissed = value
                        .split(',')
                        .filter(|code| !code.is_empty())
                        .map(str::to_owned)
                        .collect();
                }
                _ => {}
            }
        }
        Ok(settings)
    }

    fn value(&self, utc_offset_minutes: i32) -> Value {
        Value::record(vec![
            Value::Number(self.schema_version as f64),
            Value::Bool(self.quiet.enabled),
            Value::Number(self.quiet.start_minutes as f64),
            Value::Number(self.quiet.end_minutes as f64),
            Value::str(quiet_alarm_name(self.quiet.alarm_behavior)),
            Value::str(quiet_normal_name(self.quiet.normal_and_nag_behavior)),
            Value::Number(utc_offset_minutes as f64),
            Value::str(self.byok.as_ref().map(|byok| byok_preset_name(byok.preset)).unwrap_or("")),
            Value::str(self.byok.as_ref().map(|byok| byok.base_url.as_str()).unwrap_or("")),
            Value::str(self.byok.as_ref().map(|byok| byok.model.as_str()).unwrap_or("")),
        ])
    }
}

fn quiet_from_json(text: &str) -> QuietHours {
    let mut quiet = QuietHours::default();
    let Ok(json) = serde_json::from_str::<Json>(text) else {
        return quiet;
    };
    quiet.enabled = json["enabled"].as_bool().unwrap_or(quiet.enabled);
    quiet.start_minutes = json["start_minutes"]
        .as_u64()
        .map(|minutes| minutes as u32)
        .unwrap_or(quiet.start_minutes);
    quiet.end_minutes = json["end_minutes"]
        .as_u64()
        .map(|minutes| minutes as u32)
        .unwrap_or(quiet.end_minutes);
    if json["alarm_behavior"].as_str() == Some("ring_normally") {
        quiet.alarm_behavior = QuietAlarmBehavior::RingNormally;
    }
    quiet.normal_and_nag_behavior = match json["normal_and_nag_behavior"].as_str() {
        Some("defer_to_end") => QuietNormalAndNagBehavior::DeferToEnd,
        Some("skip") => QuietNormalAndNagBehavior::Skip,
        _ => quiet.normal_and_nag_behavior,
    };
    quiet
}

fn wall_clock() -> Millis {
    #[cfg(not(target_arch = "wasm32"))]
    {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_millis() as Millis)
            .unwrap_or(0)
    }
    #[cfg(target_arch = "wasm32")]
    {
        0
    }
}

fn byok_preset_name(preset: ByokPreset) -> &'static str {
    match preset {
        ByokPreset::Openai => "openai",
        ByokPreset::Anthropic => "anthropic",
        ByokPreset::Openrouter => "openrouter",
        ByokPreset::Custom => "custom",
    }
}

fn byok_preset_from_name(name: &str) -> Option<ByokPreset> {
    match name {
        "openai" => Some(ByokPreset::Openai),
        "anthropic" => Some(ByokPreset::Anthropic),
        "openrouter" => Some(ByokPreset::Openrouter),
        "custom" => Some(ByokPreset::Custom),
        _ => None,
    }
}

/// The banner reads the facts the native check wrote and drops the codes the
/// person dismissed; a new problem brings the banner back.
fn health_view(settings: &Settings) -> Value {
    let Some(facts) = &settings.health_facts else {
        return Value::record(vec![
            Value::Bool(false),
            Value::str(""),
            Value::str(""),
            Value::str(""),
            Value::str(""),
            Value::str(""),
            Value::str(&settings.health_dismissed.join(",")),
        ]);
    };
    let findings = health::evaluate(facts);
    let visible: Vec<_> = findings
        .iter()
        .filter(|finding| !settings.health_dismissed.iter().any(|code| code == finding.code))
        .collect();
    let banner = visible.iter().any(|finding| finding.severity != Severity::Info);
    let codes = visible
        .iter()
        .map(|finding| finding.code)
        .collect::<Vec<_>>()
        .join(",");
    let guide = health::oem_guidance(&facts.manufacturer).unwrap_or("");
    let (headline, detail) = match visible.first() {
        Some(finding) => (finding.title.clone(), finding.body.clone()),
        None => (String::new(), String::new()),
    };
    Value::record(vec![
        Value::Bool(banner),
        Value::str(&headline),
        Value::str(&detail),
        Value::str(&codes),
        Value::str(guide),
        Value::str(&settings.health_dismissed.join(",")),
    ])
}
