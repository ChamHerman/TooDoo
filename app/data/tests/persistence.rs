//! Real portable SQLite execution for the TooDoo data module: a fresh
//! database, an app restart on the same file, and reminder transitions.

use exact_data_host::Storage;
use exact_plan::Value;
use exact_runner::{Answer, DataSource, Dispatch, Outcome, Reply, Work};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use toodoo_core::time::Millis;
use toodoo_data::{Toodoo, GRANTS};

const NOW: Millis = 1_767_225_600_000; // 2026-01-01T00:00:00Z

struct Root(PathBuf);
impl Root {
    fn new() -> Self {
        ibex2_sqlite::link();
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        Self(std::env::temp_dir().join(format!(
            "toodoo-data-{}-{stamp}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        )))
    }
}
impl Drop for Root {
    fn drop(&mut self) {
        if self.0.exists() {
            std::fs::remove_dir_all(&self.0).unwrap();
        }
    }
}

struct App {
    data: Storage<Toodoo>,
    store: exact_runner::Store,
    requests: usize,
}
impl App {
    fn open(root: &Root) -> Self {
        let mut data = Storage::new(Toodoo::with_clock(NOW));
        data.configure_storage(
            root.0.join("data"),
            root.0.join("cache"),
            root.0.join("temporary"),
        )
        .unwrap();
        data.activate().unwrap();
        Self {
            data,
            store: exact_runner::Store::new(GRANTS, Vec::<(String, Vec<u8>)>::new()),
            requests: 0,
        }
    }

    fn work(&mut self, answer: Answer) -> Work {
        let Answer::Later(request) = answer else {
            panic!("expected storage request")
        };
        assert!(request.url.is_empty(), "the data module works offline");
        self.requests += 1;
        match self
            .data
            .dispatch(request.continuation.unwrap(), &self.store)
        {
            Dispatch::Run(work) => work,
            _ => panic!("expected native storage work"),
        }
    }

    fn finish(&mut self, source: &str, args: &[Value], mut answer: Answer) -> Value {
        for _ in 0..20 {
            match answer {
                Answer::Now(value) => return value,
                Answer::Later(_) => {
                    let outcome = run(self.work(answer));
                    answer = self
                        .data
                        .parse(&mut self.store, source, args, outcome)
                        .unwrap();
                }
            }
        }
        panic!("{source} did not settle");
    }

    fn call(&mut self, source: &str, args: Vec<Value>) -> Value {
        let answer = self.data.answer(&mut self.store, source, &args).unwrap();
        self.finish(source, &args, answer)
    }

    fn boot(&mut self) -> Value {
        self.call("boot", Vec::new())
    }

    fn snapshot(&mut self) -> Value {
        self.call("snapshot", Vec::new())
    }

    fn add(&mut self, text: &str) -> Value {
        self.call("add", vec![Value::str(text)])
    }

    fn act(&mut self, id: &str, verb: &str) -> Value {
        self.call("act", vec![Value::str(id), Value::str(verb)])
    }
}

fn run(work: Work) -> Outcome {
    match work {
        Work::HttpResponse(_) => panic!("the data module makes no HTTP requests"),
        Work::Now(work) => std::thread::spawn(work).join().unwrap(),
        Work::Later(hand) => {
            let (tx, rx) = std::sync::mpsc::channel();
            hand(Reply::new(move |outcome| {
                let _ = tx.send(outcome);
            }));
            rx.recv_timeout(std::time::Duration::from_secs(30)).unwrap()
        }
    }
}

fn fields(value: &Value) -> &[Value] {
    let Value::Record(fields) = value else {
        panic!("expected record: {value:?}")
    };
    fields
}

fn list(value: &Value) -> &[Value] {
    let Value::List(items) = value else {
        panic!("expected list: {value:?}")
    };
    items
}

fn items(loaded: &Value) -> &[Value] {
    list(&fields(loaded)[0])
}

fn settings(loaded: &Value) -> &[Value] {
    fields(&fields(loaded)[1])
}

fn accepted(value: &Value) -> bool {
    fields(value)[0] == Value::Bool(true)
}

fn item_id(item: &Value) -> String {
    fields(item)[0].as_str().unwrap().to_owned()
}

fn item_title(item: &Value) -> &str {
    fields(item)[1].as_str().unwrap()
}

fn item_state(item: &Value) -> &str {
    fields(item)[3].as_str().unwrap()
}

fn item_due(item: &Value) -> Millis {
    fields(item)[4].as_number().unwrap() as Millis
}

#[test]
fn boot_on_a_fresh_database_creates_the_schema_and_answers_empty() {
    let root = Root::new();
    let mut app = App::open(&root);

    let loaded = app.boot();

    assert!(items(&loaded).is_empty(), "{loaded:?}");
    let settings = settings(&loaded);
    assert_eq!(settings.len(), 10, "{settings:?}");
    assert_eq!(settings[0], Value::Number(1.0), "schema version");
    assert_eq!(settings[1], Value::Bool(false), "quiet hours start disabled");
}

#[test]
fn add_survives_a_restart_on_the_same_database_file() {
    let root = Root::new();
    {
        let mut app = App::open(&root);
        assert!(items(&app.boot()).is_empty());
        let added = app.add("Water the plants in 20 minutes");
        assert!(accepted(&added), "{added:?}");
    }

    let mut relaunched = App::open(&root);
    let loaded = relaunched.boot();
    let items = items(&loaded);
    assert_eq!(items.len(), 1, "{loaded:?}");

    let item = &items[0];
    assert_eq!(item_title(item), "Water the plants");
    assert_eq!(fields(item)[2].as_str(), Some("countdown"));
    assert_eq!(item_state(item), "scheduled");
    assert!(
        item_due(item) > NOW,
        "due {} should be after {NOW}",
        item_due(item)
    );
    assert_eq!(fields(item)[5].as_str(), Some("in 20 min"));
    assert_eq!(fields(item)[6], Value::Bool(false));
    assert_eq!(fields(item)[7], Value::Bool(false));
}

#[test]
fn done_removes_the_reminder_from_the_live_list_across_a_restart() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    assert!(accepted(&app.add("Water the plants in 20 minutes")));
    let loaded = app.boot();
    let id = item_id(&items(&loaded)[0]);

    let done = app.act(&id, "done");
    assert!(accepted(&done), "{done:?}");
    assert!(items(&app.snapshot()).is_empty());

    let mut relaunched = App::open(&root);
    assert!(items(&relaunched.boot()).is_empty());
}

#[test]
fn snooze_keeps_the_reminder_live_and_moves_it_later() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    assert!(accepted(&app.add("Water the plants in 20 minutes")));
    let loaded = app.boot();
    let item = &items(&loaded)[0];
    let id = item_id(item);
    let before = item_due(item);

    let snoozed = app.act(&id, "snooze");
    assert!(accepted(&snoozed), "{snoozed:?}");

    let loaded = app.snapshot();
    let items = items(&loaded);
    assert_eq!(items.len(), 1, "{loaded:?}");
    assert_eq!(item_state(&items[0]), "snoozed");
    assert!(
        item_due(&items[0]) > before,
        "snoozed due {} should be after {before}",
        item_due(&items[0])
    );
}

#[test]
fn a_second_boot_is_idempotent() {
    let root = Root::new();
    let mut app = App::open(&root);

    let first = app.boot();
    let second = app.boot();
    assert!(items(&first).is_empty());
    assert!(items(&second).is_empty());
    assert_eq!(settings(&first)[0], Value::Number(1.0));

    assert!(accepted(&app.add("Water the plants in 20 minutes")));
    let third = app.boot();
    let fourth = app.boot();
    assert_eq!(items(&third).len(), 1, "{third:?}");
    assert_eq!(items(&fourth).len(), 1, "{fourth:?}");
    assert_eq!(item_id(&items(&third)[0]), item_id(&items(&fourth)[0]));
}

#[test]
fn quiet_hours_toggle_survives_a_restart() {
    let root = Root::new();
    let mut app = App::open(&root);

    let before = app.boot();
    assert_eq!(settings(&before)[1], Value::Bool(false), "{before:?}");

    let reply = app.call(
        "setQuiet",
        vec![
            Value::Bool(true),
            Value::Number(1320.0),
            Value::Number(390.0),
            Value::str("downgrade_to_silent"),
            Value::str("post_silently_and_pause_nags"),
        ],
    );
    assert!(accepted(&reply), "{reply:?}");

    let after = app.boot();
    let quiet = settings(&after);
    assert_eq!(quiet[1], Value::Bool(true), "{after:?}");
    assert_eq!(quiet[2], Value::Number(1320.0));
    assert_eq!(quiet[3], Value::Number(390.0));
}

#[test]
fn deleted_reminders_move_to_history_and_come_back() {
    let root = Root::new();
    let mut app = App::open(&root);
    app.boot();

    let added = app.add("Book the dentist in 30 minutes");
    assert!(accepted(&added), "{added:?}");
    let loaded = app.boot();
    let id = item_id(&items(&loaded)[0]);

    let deleted = app.act(&id, "delete");
    assert!(accepted(&deleted), "{deleted:?}");
    assert!(items(&app.boot()).is_empty(), "a deleted row leaves the live list");

    let history = app.call("history", vec![Value::Number(1_000_000.0)]);
    assert_eq!(items(&history).len(), 1, "{history:?}");
    assert_eq!(item_id(&items(&history)[0]), id);

    let restored = app.act(&id, "restore");
    assert!(accepted(&restored), "{restored:?}");
    assert_eq!(items(&app.boot()).len(), 1, "restore brings the row back");
    let empty = app.call("history", vec![Value::Number(1_000_000.0)]);
    assert!(items(&empty).is_empty(), "{empty:?}");
}

fn text_of(value: &Value) -> String {
    fields(value)[0].as_str().unwrap().to_owned()
}

fn export_call(app: &mut App) -> String {
    text_of(&app.call(
        "backupExport",
        vec![Value::Number(NOW as f64), Value::Number(480.0)],
    ))
}

fn import_call(app: &mut App, json: &str) -> Value {
    app.call(
        "backupImport",
        vec![Value::str(json), Value::Number(NOW as f64)],
    )
}

const FLUTTER_BACKUP_V1: &str = include_str!("fixtures/flutter_backup_v1.json");

#[test]
fn an_export_imports_into_a_fresh_database_and_survives_a_restart() {
    let first = Root::new();
    {
        let mut app = App::open(&first);
        assert!(items(&app.boot()).is_empty());
        assert!(accepted(&app.add("Water the plants in 20 minutes")));
        assert!(accepted(&app.add("Pay the dentist in 30 minutes")));
        let exported = export_call(&mut app);
        assert!(
            exported.contains("\"schemaVersion\": 1"),
            "the export carries the schema version: {exported}"
        );
        assert!(
            !exported.contains("apiKey"),
            "an export never carries a key: {exported}"
        );

        let second = Root::new();
        let mut other = App::open(&second);
        assert!(items(&other.boot()).is_empty());
        let imported = import_call(&mut other, &exported);
        assert!(accepted(&imported), "{imported:?}");
        assert_eq!(items(&other.boot()).len(), 2, "both rows import");

        let relaunched = App::open(&second);
        let mut relaunched = relaunched;
        assert_eq!(items(&relaunched.boot()).len(), 2, "imports persist");
    }
}

#[test]
fn a_flutter_v1_file_imports_with_its_rule_occurrence_and_settings() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());

    let imported = import_call(&mut app, FLUTTER_BACKUP_V1);
    assert!(accepted(&imported), "{imported:?}");

    let loaded = app.boot();
    let rows = items(&loaded);
    assert_eq!(rows.len(), 1, "{loaded:?}");
    assert_eq!(item_title(&rows[0]), "Water the ferns");
    assert_eq!(fields(&rows[0])[2].as_str(), Some("recurring"));

    let quiet = settings(&loaded);
    assert_eq!(quiet[1], Value::Bool(true), "quiet hours import");
    assert_eq!(quiet[2], Value::Number(1380.0));

    let relaunched = App::open(&root);
    let mut relaunched = relaunched;
    let loaded = relaunched.boot();
    assert_eq!(item_title(&items(&loaded)[0]), "Water the ferns");
    assert_eq!(settings(&loaded)[2], Value::Number(1380.0));
}

#[test]
fn a_malformed_import_is_refused_and_leaves_the_database_untouched() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    assert!(accepted(&app.add("Water the plants in 20 minutes")));

    let refused = import_call(&mut app, "{ not json at all");
    assert!(!accepted(&refused), "{refused:?}");
    assert_eq!(items(&app.boot()).len(), 1, "the old row stays");

    let mut wrong_version = serde_json::from_str::<serde_json::Value>(FLUTTER_BACKUP_V1).unwrap();
    wrong_version["schemaVersion"] = serde_json::json!(2);
    let refused = import_call(&mut app, &wrong_version.to_string());
    assert!(!accepted(&refused), "{refused:?}");
    assert_eq!(items(&app.boot()).len(), 1, "the old row stays");
}

#[test]
fn a_flutter_import_keeps_its_rule_and_occurrence() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    let seeded = import_call(&mut app, FLUTTER_BACKUP_V1);
    assert!(accepted(&seeded), "{seeded:?}");

    let exported = export_call(&mut app);
    let parsed: serde_json::Value = serde_json::from_str(&exported).unwrap();
    let rules = parsed["scheduleRules"].as_array().unwrap();
    assert_eq!(rules.len(), 1, "the rule imports: {exported}");
    assert_eq!(rules[0]["reminder_id"], "rem-flutter-1");
    assert_eq!(rules[0]["weekdays_mask"], 20);
    assert_eq!(rules[0]["issued_occurrences"], 3);
    let occurrences = parsed["occurrences"].as_array().unwrap();
    assert_eq!(occurrences.len(), 1, "the occurrence imports: {exported}");
    assert_eq!(occurrences[0]["id"], "occ-flutter-1");
    assert_eq!(occurrences[0]["resolution"], "completed");
}

#[test]
fn an_imported_trash_row_keeps_its_deleted_at() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    let seeded = import_call(&mut app, FLUTTER_BACKUP_V1);
    assert!(accepted(&seeded), "{seeded:?}");
    let id = item_id(&items(&app.boot())[0]);
    assert!(accepted(&app.act(&id, "delete")));

    let exported = export_call(&mut app);
    let second = Root::new();
    let mut other = App::open(&second);
    assert!(items(&other.boot()).is_empty());
    assert!(accepted(&import_call(&mut other, &exported)));
    let loaded = other.boot();
    assert!(items(&loaded).is_empty(), "a trashed row stays out of the list");
    let trashed = other.call("history", vec![Value::Number(NOW as f64)]);
    assert_eq!(item_title(&items(&trashed)[0]), "Water the ferns");
}

#[test]
fn purged_rows_take_their_rule_and_occurrence_and_the_export_still_decodes() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    let seeded = import_call(&mut app, FLUTTER_BACKUP_V1);
    assert!(accepted(&seeded), "{seeded:?}");
    let id = item_id(&items(&app.boot())[0]);
    assert!(accepted(&app.act(&id, "delete")));

    let later = NOW + 8 * 24 * 60 * 60 * 1000;
    let history = app.call("history", vec![Value::Number(later as f64)]);
    assert!(items(&history).is_empty(), "$history");

    let exported = export_call(&mut app);
    let second = Root::new();
    let mut other = App::open(&second);
    assert!(items(&other.boot()).is_empty());
    let imported = import_call(&mut other, &exported);
    assert!(accepted(&imported), "an export never carries orphans: {imported:?}");
}

#[test]
fn a_backup_with_two_rows_of_one_id_is_refused() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    assert!(accepted(&app.add("Water the plants in 20 minutes")));

    let mut doubled = serde_json::from_str::<serde_json::Value>(FLUTTER_BACKUP_V1).unwrap();
    let first = doubled["reminders"][0].clone();
    doubled["reminders"].as_array_mut().unwrap().push(first);
    let refused = import_call(&mut app, &doubled.to_string());
    assert!(!accepted(&refused), "duplicate ids are refused: {refused:?}");
    assert_eq!(items(&app.boot()).len(), 1, "the old row stays");
}

#[test]
fn a_closed_ui_probe_lands_in_sqlite_and_reads_back_after_a_restart() {
    let root = Root::new();
    let mut app = App::open(&root);
    app.boot();

    let refused = app.call(
        "probe",
        vec![
            Value::Number(NOW as f64),
            Value::str("call mum"),
            Value::Number(1.0),
        ],
    );
    assert!(!accepted(&refused), "a line without a time is refused: {refused:?}");

    let proof = app.call(
        "probe",
        vec![
            Value::Number(NOW as f64),
            Value::str("take the bins out in 20 minutes"),
            Value::Number(4.0),
        ],
    );
    let cells = fields(&proof);
    assert_eq!(cells[0], Value::Bool(true), "{proof:?}");
    assert_eq!(cells[3], Value::str("take the bins out"));
    assert_eq!(cells[5], Value::Number((NOW + 20 * 60_000) as f64));
    assert_eq!(cells[6], Value::Number(4.0));

    let again = app.call(
        "probe",
        vec![
            Value::Number(NOW as f64),
            Value::str("book the dentist in 30 minutes"),
            Value::Number(4.0),
        ],
    );
    assert!(
        accepted(&again),
        "a second handoff at the same instant lands too: {again:?}"
    );

    let mut relaunched = App::open(&root);
    relaunched.boot();
    let last = relaunched.call("probeLast", vec![]);
    let cells = fields(&last);
    assert_eq!(cells[0], Value::Bool(true), "the row survives a restart: {last:?}");
    assert_eq!(cells[3], Value::str("book the dentist"));
    assert_eq!(cells[5], Value::Number((NOW + 30 * 60_000) as f64));
}

#[test]
fn byok_config_persists_but_exports_never_carry_it() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());

    let refused = app.call(
        "setByok",
        vec![Value::str("openai"), Value::str("http://api.example.com"), Value::str("gpt")],
    );
    assert!(!accepted(&refused), "public http is refused: {refused:?}");
    assert_eq!(settings(&app.boot())[7], Value::str(""), "nothing saved");

    let saved = app.call(
        "setByok",
        vec![Value::str("openrouter"), Value::str("https://openrouter.ai/api"), Value::str("claude")],
    );
    assert!(accepted(&saved), "{saved:?}");
    assert_eq!(settings(&app.boot())[7], Value::str("openrouter"));
    assert_eq!(
        settings(&app.boot())[8],
        Value::str("https://openrouter.ai/api")
    );

    let relaunched = App::open(&root);
    let mut relaunched = relaunched;
    assert_eq!(
        settings(&relaunched.boot())[7],
        Value::str("openrouter"),
        "byok survives a restart"
    );

    let exported = export_call(&mut relaunched);
    assert!(
        !exported.contains("byokConfig"),
        "an export never carries provider config: {exported}"
    );
}

#[test]
fn a_live_rule_survives_a_history_read_and_the_next_export() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    assert!(accepted(&import_call(&mut app, FLUTTER_BACKUP_V1)));
    let id = item_id(&items(&app.boot())[0]);
    assert!(accepted(&app.act(&id, "snooze")));

    let _ = app.call("history", vec![Value::Number(NOW as f64)]);
    let exported = export_call(&mut app);
    let parsed: serde_json::Value = serde_json::from_str(&exported).unwrap();
    let rules = parsed["scheduleRules"].as_array().unwrap();
    assert_eq!(rules.len(), 1, "a live rule survives a history read: {exported}");
    assert_eq!(rules[0]["reminder_id"], "rem-flutter-1");
}

fn health_of(app: &mut App) -> Vec<Value> {
    let reply = app.call("health", vec![]);
    fields(&reply).to_vec()
}

#[test]
fn without_reported_facts_the_banner_stays_hidden() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    let health = health_of(&mut app);
    assert_eq!(health.len(), 6, "the view must match the six HealthView fields");
    assert_eq!(health[0], Value::Bool(false), "{health:?}");
    assert_eq!(health[1], Value::str(""));
}

#[test]
fn denied_notifications_show_a_banner_that_dismissing_hides_until_a_new_problem() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());

    let facts = serde_json::json!({
        "exact_alarm_permitted": true,
        "notifications_enabled": false,
        "battery_unrestricted": true,
        "manufacturer": "Google",
        "sdk_int": 34
    });
    let reported = app.call("reportHealth", vec![Value::str(&facts.to_string())]);
    assert!(accepted(&reported), "{reported:?}");

    let health = health_of(&mut app);
    assert_eq!(health[0], Value::Bool(true), "banner shows: {health:?}");
    assert_eq!(health[1], Value::str("Notifications are off"));
    assert_eq!(health[3], Value::str("notifications_off"));

    let dismissed = app.call("dismissHealth", vec![Value::str("notifications_off")]);
    assert!(accepted(&dismissed), "{dismissed:?}");
    assert_eq!(health_of(&mut app)[0], Value::Bool(false), "dismissed hides it");

    let relaunched = App::open(&root);
    let mut relaunched = relaunched;
    let after_restart = health_of(&mut relaunched);
    assert_eq!(after_restart[0], Value::Bool(false), "stays hidden");
    assert_eq!(
        after_restart[3], Value::str(""),
        "no undismissed finding is left: {after_restart:?}"
    );
    assert_eq!(
        after_restart[5], Value::str("notifications_off"),
        "the dismissal survived the restart: {after_restart:?}"
    );

    let worse = serde_json::json!({
        "exact_alarm_permitted": false,
        "notifications_enabled": false,
        "battery_unrestricted": false,
        "manufacturer": "Xiaomi",
        "sdk_int": 34
    });
    let reported = relaunched.call("reportHealth", vec![Value::str(&worse.to_string())]);
    assert!(accepted(&reported), "{reported:?}");
    let health = health_of(&mut relaunched);
    assert_eq!(health[0], Value::Bool(true), "a new problem returns: {health:?}");
    assert_eq!(health[1], Value::str("Alarms may be delayed"));
    assert!(
        health[4].as_str().unwrap().contains("Autostart"),
        "the Xiaomi steps come with the banner: {health:?}"
    );
}

#[test]
fn a_second_dismissal_merges_with_the_first_and_only_a_new_code_returns() {
    let root = Root::new();
    let mut app = App::open(&root);
    app.boot();

    let facts = serde_json::json!({
        "exact_alarm_permitted": false,
        "notifications_enabled": false,
        "battery_unrestricted": true,
        "manufacturer": "Google",
        "sdk_int": 34
    });
    let reported = app.call("reportHealth", vec![Value::str(&facts.to_string())]);
    assert!(accepted(&reported), "{reported:?}");
    let health = health_of(&mut app);
    assert_eq!(health[0], Value::Bool(true), "two problems show: {health:?}");
    assert!(
        health[3].as_str().unwrap().contains("notifications_off")
            && health[3].as_str().unwrap().contains("exact_alarm_denied"),
        "both codes are reported: {health:?}"
    );

    let first = app.call(
        "dismissHealth",
        vec![Value::str("notifications_off"), Value::str("")],
    );
    assert!(accepted(&first), "{first:?}");
    assert_eq!(
        health_of(&mut app)[0],
        Value::Bool(true),
        "the other problem still shows"
    );

    let second = app.call(
        "dismissHealth",
        vec![
            Value::str("exact_alarm_denied"),
            Value::str("notifications_off"),
        ],
    );
    assert!(accepted(&second), "{second:?}");
    let hidden = health_of(&mut app);
    assert_eq!(hidden[0], Value::Bool(false), "both are dismissed: {hidden:?}");
    let dismissed = hidden[5].as_str().unwrap_or_default();
    assert!(
        dismissed.split(',').any(|code| code == "notifications_off")
            && dismissed.split(',').any(|code| code == "exact_alarm_denied"),
        "the second dismissal merged instead of replacing: {hidden:?}"
    );

    let oem = serde_json::json!({
        "exact_alarm_permitted": false,
        "notifications_enabled": false,
        "battery_unrestricted": false,
        "manufacturer": "Xiaomi",
        "sdk_int": 34
    });
    let reported = app.call("reportHealth", vec![Value::str(&oem.to_string())]);
    assert!(accepted(&reported), "{reported:?}");
    let again = health_of(&mut app);
    assert_eq!(again[0], Value::Bool(true), "a new code returns: {again:?}");
    assert!(
        again[3].as_str().unwrap().contains("oem_battery_manager"),
        "the new code is named: {again:?}"
    );
}

#[test]
fn an_oem_tip_alone_never_raises_the_banner() {
    let root = Root::new();
    let mut app = App::open(&root);
    assert!(items(&app.boot()).is_empty());
    let facts = serde_json::json!({
        "exact_alarm_permitted": true,
        "notifications_enabled": true,
        "battery_unrestricted": true,
        "manufacturer": "Samsung",
        "sdk_int": 34
    });
    assert!(accepted(&app.call("reportHealth", vec![Value::str(&facts.to_string())])));
    let health = health_of(&mut app);
    assert_eq!(health[0], Value::Bool(false), "{health:?}");
    assert_eq!(health[3], Value::str("oem_battery_manager"), "the tip is available");
}
