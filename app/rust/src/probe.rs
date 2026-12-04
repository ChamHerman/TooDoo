//! Ticket #24: the closed-UI handoff. One call reads a typed line, answers
//! the instant an alarm should fire and hands back the row that proves it,
//! with no Exact session running.
//!
//! The Android module writes the same row through the SQL below. Keeping the
//! statement here means the phone and the tests cannot drift apart.

use serde::{Deserialize, Serialize};

use crate::model::Reminder;
use crate::quick::{parse_quick, ParseOutcome};
use crate::time::Millis;

/// The proof table the receiver writes and the next launch reads. `id` labels
/// the handoff; `seq` is the row identity, so two handoffs taken at the same
/// instant both land instead of colliding on a primary key.
pub const PROOF_TABLE_SQL: &str = "CREATE TABLE IF NOT EXISTS probe_proof (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    id TEXT NOT NULL,
    title TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    trigger_at INTEGER NOT NULL,
    generation INTEGER NOT NULL
)";

pub const PROOF_INSERT_SQL: &str =
    "INSERT INTO probe_proof (id, title, created_at, trigger_at, generation) VALUES (?, ?, ?, ?, ?)";

/// Newest first: the proof screen shows the last handoff the phone made.
pub const PROOF_LAST_SQL: &str =
    "SELECT id, title, created_at, trigger_at, generation FROM probe_proof ORDER BY seq DESC LIMIT 1";

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Eq)]
pub struct TriggerProof {
    pub id: String,
    pub title: String,
    pub created_at: Millis,
    pub trigger_at: Millis,
    pub generation: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProbeError {
    Empty,
    NeedsTime,
    BadTitle,
}

impl std::fmt::Display for ProbeError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            ProbeError::Empty => "Tell me what to remember.",
            ProbeError::NeedsTime => "Say when, for example \"in 20 minutes\".",
            ProbeError::BadTitle => "A reminder needs a title of 1 to 200 characters.",
        })
    }
}

/// Schedules one line exactly as the add path does and keeps the proof that
/// the handoff happened. `generation` is the caller's monotonic token; an
/// alarm that presents an older token is refused by `alarm::ArmState::accepts`.
pub fn from_line(
    now: Millis,
    line: &str,
    utc_offset_minutes: i32,
    generation: u64,
) -> Result<TriggerProof, ProbeError> {
    let draft = match parse_quick(line, now, utc_offset_minutes) {
        ParseOutcome::Draft(draft) => draft,
        ParseOutcome::Empty => return Err(ProbeError::Empty),
    };
    if !Reminder::title_is_valid(&draft.title) {
        return Err(ProbeError::BadTitle);
    }
    let trigger_at = draft.trigger_at.ok_or(ProbeError::NeedsTime)?;
    Ok(TriggerProof {
        id: format!("proof-{now}-{generation}"),
        title: draft.title,
        created_at: now,
        trigger_at,
        generation,
    })
}

/// Rebuilds a proof from the five SQLite cells the module reads back.
pub fn from_cells(
    id: &str,
    title: &str,
    created_at: Millis,
    trigger_at: Millis,
    generation: u64,
) -> Option<TriggerProof> {
    if id.trim().is_empty() || !Reminder::title_is_valid(title) {
        return None;
    }
    Some(TriggerProof {
        id: id.to_string(),
        title: title.trim().to_string(),
        created_at,
        trigger_at,
        generation,
    })
}

pub fn encode(proof: &TriggerProof) -> String {
    serde_json::to_string(proof).unwrap_or_default()
}

pub fn decode(text: &str) -> Option<TriggerProof> {
    let proof: TriggerProof = serde_json::from_str(text).ok()?;
    if proof.id.trim().is_empty() || !Reminder::title_is_valid(&proof.title) {
        return None;
    }
    Some(proof)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: Millis = 1_800_000_000_000;
    const OFFSET: i32 = 480;

    #[test]
    fn a_typed_line_schedules_and_answers_its_trigger() {
        let proof = from_line(NOW, "water the ferns in 20 minutes", OFFSET, 7).unwrap();
        assert_eq!(proof.title, "water the ferns");
        assert_eq!(proof.trigger_at, NOW + 20 * crate::time::MINUTE_MS);
        assert_eq!(proof.created_at, NOW);
        assert_eq!(proof.generation, 7);
        assert_eq!(proof.id, format!("proof-{NOW}-7"));
    }

    #[test]
    fn a_wall_clock_line_lands_on_the_next_matching_instant() {
        // 09:00 local on 2026-12-05, offset +08:00.
        let nine = 1_796_432_400_000;
        let proof = from_line(nine, "standup at 9:15am", OFFSET, 1).unwrap();
        assert_eq!(proof.trigger_at, nine + 15 * crate::time::MINUTE_MS);
    }

    #[test]
    fn a_line_without_a_time_is_refused() {
        assert_eq!(from_line(NOW, "call mum", OFFSET, 1), Err(ProbeError::NeedsTime));
        assert_eq!(from_line(NOW, "   ", OFFSET, 1), Err(ProbeError::Empty));
    }

    #[test]
    fn the_proof_survives_a_round_trip_and_a_bad_row_is_refused() {
        let proof = from_line(NOW, "take the bins out in 5 minutes", OFFSET, 3).unwrap();
        assert_eq!(decode(&encode(&proof)), Some(proof.clone()));
        assert!(decode("not json").is_none());
        assert!(from_cells("", "bins", NOW, NOW, 1).is_none());
        assert!(from_cells("proof-1", "", NOW, NOW, 1).is_none());
    }

    #[test]
    fn the_sql_the_phone_runs_names_the_same_five_cells() {
        for cell in ["id", "title", "created_at", "trigger_at", "generation"] {
            assert!(PROOF_TABLE_SQL.contains(cell), "table is missing {cell}");
        }
        assert_eq!(PROOF_INSERT_SQL.matches('?').count(), 5);
    }
}
