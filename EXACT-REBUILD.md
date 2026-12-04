# Expo Exact rebuild — commit summary (#22–#34)

This branch (`exact-phase2`) rebuilds TooDoo's scheduling core in Rust, binds a
Contract UI to it over portable SQLite, and keeps the Flutter release line
intact. `main` is untouched; `flutter-phase1` (`f8984a4`) marks the last Flutter
commit.

All paths below are relative to the repo root. The Rust workspace is `app/`
(`app/rust` = `toodoo-core`, `app/data` = `toodoo-data`), the UI is
`app/app.contract`, and the tests are `app/data/tests/persistence.rs` plus the
inline `#[cfg(test)]` modules.

## Toolchain and pin — #22

- `660ef35`, `2ee7ec5` pin `expo/exact` at `80dcb8a5e0904369b9548b7a813c79c1b07e9acb`
  in `exact-toolchain.json` and bootstrap it with `scripts/setup-exact.sh`.
- `4e95bf0` documents the pin bump in the same script: change the SHA, run
  `--check`, run the parity suite, commit the pin alone.
- The `flutter-phase1` tag stays on the main line at `f8984a4`; the rebuild is
  branch work, so Flutter can be cut loose or kept in parallel.

Not built here: the placeholder APK/AAB. The Flutter tool hangs on this machine
and no Gradle distribution is cached (Maven is unreachable).

## Core domain — #25, #26, #27, #28, #30, #31, #32, #33

- `d1038ec` reminder model, schedule engine and quiet-hours queue.
- `74f8b46` offline quick-add parser (`app/rust/src/quick.rs`).
- `c346da8` alarm health checks and strict speech readiness.
- `99a2d4c` BYOK endpoint policy, request budget and proposal parsing.
- `ca1d338` Backup v1 encode/decode.
- `2f0cee9`, `8560853` weekday recurrence, monthly clamp, live-state filter and
  quiet-queue grouping.

## Data module and Contract UI — #25, #26, #27, #28, #30, #31, #32, #33

`app/data` answers the Contract through portable storage requests, so the same
code runs in tests and in the app:

- `2d3af2c` SQLite data source (`boot`, `snapshot`, `add`, `act`, `history`)
  bound to the Contract shell.
- `936bf6f` quiet hours through `setQuiet`.
- `c312415` history, restore and live row actions.
- `67b3a5a`, `558bdc1` Backup v1 export/import, including a Flutter v1 file;
  orphan rules and occurrences are filtered, duplicate ids refused, and trash
  state survives.
- `933d394` non-secret BYOK provider config plus a settings card.
- `de44b3f`, `7847962` device facts in SQLite drive the alarm banner; dismissal
  merges codes instead of replacing them.
- `7995f2e` fixes the no-facts answer to the six `HealthView` cells.
- `e475cac` is the Contract shell for quick add, list, quiet hours and banner.

## Closed-UI handoff and alarm policy — #24, #29

- `d9ed52e` `app/rust/src/probe.rs`: parse a typed line, compute its trigger,
  write a proof row through SQL the Android module can run, and read it back
  after a restart. `seq` is the row identity, so two handoffs at one instant
  both land.
- `58967cd` `app/rust/src/alarm.rs`: exact-alarm gate with an inexact fallback,
  one generation token per arm (`ArmState::accepts`), burst guard, sixty-second
  silence, the three shade actions, boot/update/timezone recovery with a grace
  window for missed reminders, and a manifest audit that rejects
  `USE_EXACT_ALARM`, `USE_FULL_SCREEN_INTENT`, `FOREGROUND_SERVICE_SPECIAL_USE`
  and `SYSTEM_ALERT_WINDOW`.

## Release policy and parity — #22, #23, #34

- `3e4f978` adds `scripts/parity-gates.sh`: gate 0 checks the Exact pin and the
  `flutter-phase1` tag, gates 1–2 run the core and data suites plus the Contract
  build, gates 3–4 report BLOCKED with the missing prerequisite. The same commit
  adds a test that reads `docs/play-store/data-safety-inventory.md` and fails if
  the inventory names a permission the alarm policy does not allow.
- `812a91e` makes a gate fail when it runs no tests or when one target fails
  behind another passing one.
- `1f4952b` pins the reviewer-found defects: same-instant probe collisions and
  the health merge/restart assertions.
- #23 is satisfied in the packaged Flutter build: `android:allowBackup="false"`
  plus `android/app/src/main/res/xml/data_extraction_rules.xml`, which excludes
  the keystore prefs and every database from cloud backup and device transfer.

## Verification

Run from the repo root unless stated:

```bash
# core
cd app/rust && CARGO_HOME="C:/repository/TooDoo/.exact-toolchain/cargo-home" \
  RUSTUP_TOOLCHAIN=1.100.1 cargo test --lib          # 81 passed

# data + SQLite
cd app && CARGO_HOME="C:/repository/TooDoo/.exact-toolchain/cargo-home" \
  RUSTUP_TOOLCHAIN=1.100.1 cargo test -p toodoo-data # 21 passed

# Contract
cd app && ../.exact-toolchain/exact/target/debug/contract.exe \
  build app.contract --json --errors-only            # prints []

# everything at once
bash scripts/parity-gates.sh                          # 3 PASS, 0 FAIL, 2 BLOCKED (exit 3)
```

Blocked by this machine, not by the code: gate 3 has no `app/modules/android`
Kotlin and no cached Gradle distribution, and gate 4 has no device or AVD image.
The Exact `run` verb is macOS-only on this checkout, so the Contract UI is
compile-verified, not clicked.

## Review trail

Subagents scored each ticket. #28 went 40 → 100 after the trash/orphan fixes,
#31 was 50 → 100 after the dismissal merge, and the final pass scored #22, #24,
#29, #31 and #34 at 100/100 with no defects.

## Assumptions

- SQLite runs through Exact's vendored `ibex2-sqlite`; `rusqlite` is not in the
  offline cache.
- The quick-add bar sends `draft.title + draftDue(draft)` to the parser because
  it has no separate time field.
- The trash window is seven days.
