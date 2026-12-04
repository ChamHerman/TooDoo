#!/usr/bin/env bash
# The four parity gates for the Expo Exact rebuild (#34), plus the toolchain
# pin check from #22.
#
# A gate that cannot run is reported BLOCKED with the prerequisite it needs,
# and the suite exits 3. Only an all-PASS run exits 0; a failing gate exits 1.
#
#   gate 0  toolchain   Exact pin matches the checkout; flutter-phase1 is tagged
#   gate 1  core        toodoo-core Rust tests
#   gate 2  data        toodoo-data SQLite tests and the Contract build
#   gate 3  android     the Exact Android module compiles (needs Gradle + SDK)
#   gate 4  device      the app drives on a device (needs adb and an AVD)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

export PATH="/c/Users/herman/.cargo/bin:$PATH"
export CARGO_HOME="${CARGO_HOME:-$PWD/.exact-toolchain/cargo-home}"
export RUSTUP_TOOLCHAIN="${RUSTUP_TOOLCHAIN:-1.100.1}"

passed=0
failed=0
blocked=0
failures=""

pass() { printf 'PASS     %s\n' "$1"; passed=$((passed + 1)); }
fail() {
    printf 'FAIL     %s: %s\n' "$1" "$2"
    failed=$((failed + 1))
    failures="$failures\n  - $1: $2"
}
block() { printf 'BLOCKED  %s: %s\n' "$1" "$2"; blocked=$((blocked + 1)); }

gate0() {
    local pin checkout tag
    pin="$(node -e "process.stdout.write(require('./exact-toolchain.json').commit)" 2>/dev/null)"
    checkout="$(git -C .exact-toolchain/exact rev-parse HEAD 2>/dev/null)"
    if [ -z "$pin" ] || [ -z "$checkout" ]; then
        fail "gate 0 toolchain" "the pin or the checkout is missing"
        return
    fi
    if [ "$pin" != "$checkout" ]; then
        fail "gate 0 toolchain" "pin $pin does not match checkout $checkout"
        return
    fi
    tag="$(git rev-list -n1 flutter-phase1 2>/dev/null)"
    if [ -z "$tag" ]; then
        fail "gate 0 toolchain" "the flutter-phase1 tag is missing"
        return
    fi
    if ! git merge-base --is-ancestor "$tag" main; then
        fail "gate 0 toolchain" "flutter-phase1 ($tag) is not on the main line"
        return
    fi
    pass "gate 0 toolchain (pin ${pin:0:8}, flutter-phase1 ${tag:0:7})"
}

suite_total() {
    printf '%s' "$1" | awk '/^test result:/ { for (i = 1; i < NF; i++) if ($i ~ /^[0-9]+$/ && $(i + 1) == "passed;") sum += $i } END { print sum + 0 }'
}

gate1() {
    local out total
    out="$(cd app && cargo test -p toodoo-core --lib 2>&1)"
    if printf '%s' "$out" | grep -qE "^error|FAILED|panicked at"; then
        fail "gate 1 core" "$(printf '%s' "$out" | grep -E '^error|panicked at|FAILED' | head -1)"
        return
    fi
    total="$(suite_total "$out")"
    if [ "$total" -lt 1 ]; then
        fail "gate 1 core" "the suite ran no tests"
        return
    fi
    pass "gate 1 core ($total passed)"
}

gate2() {
    local out contract total
    out="$(cd app && cargo test -p toodoo-data 2>&1)"
    if printf '%s' "$out" | grep -qE "^error|FAILED|panicked at"; then
        fail "gate 2 data" "$(printf '%s' "$out" | grep -E '^error|panicked at|FAILED' | head -1)"
        return
    fi
    total="$(suite_total "$out")"
    if [ "$total" -lt 1 ]; then
        fail "gate 2 data" "the suite ran no tests"
        return
    fi
    contract="$(cd app && ../.exact-toolchain/exact/target/debug/contract.exe build app.contract --json --errors-only 2>&1)"
    if [ "$contract" != "[]" ]; then
        fail "gate 2 data" "the Contract build reported $contract"
        return
    fi
    pass "gate 2 data ($total passed and a clean Contract build)"
}

gate3() {
    if ! find app/modules/android -name '*.kt' 2>/dev/null | grep -q .; then
        block "gate 3 android" "the Exact Android module (app/modules/android) has no Kotlin yet"
        return
    fi
    if [ ! -d "${HOME:-/nonexistent}/.gradle/wrapper/dists" ]; then
        block "gate 3 android" "no cached Gradle distribution and Maven is unreachable"
        return
    fi
    if (cd app && ../../.exact-toolchain/exact/target/debug/contract.exe build app.contract --android >/dev/null 2>&1); then
        pass "gate 3 android"
    else
        fail "gate 3 android" "the Kotlin module did not compile"
    fi
}

gate4() {
    local devices
    devices="$(adb devices 2>/dev/null | awk 'NR > 1 && $2 == "device"')"
    if [ -z "$devices" ]; then
        block "gate 4 device" "no attached device or running AVD"
        return
    fi
    if (cd app && ../../.exact-toolchain/exact/target/debug/contract.exe test app.test.contract --app . >/dev/null 2>&1); then
        pass "gate 4 device"
    else
        fail "gate 4 device" "the device drive failed"
    fi
}

gate0
gate1
gate2
gate3
gate4

printf '\nPARITY: %d passed, %d failed, %d blocked\n' "$passed" "$failed" "$blocked"
if [ "$failed" -gt 0 ]; then
    printf 'Failures:%b\n' "$failures"
    exit 1
fi
if [ "$blocked" -gt 0 ]; then
    exit 3
fi
exit 0
