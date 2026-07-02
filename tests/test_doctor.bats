#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
}

teardown() {
  teardown_test_env
}

@test "doctor: clean fresh env exits 0" {
  printf '%s\n' "0.0.0-test" > "$TEST_SKILL_DIR/VERSION"

  run bash "$SCRIPTS/doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "ok version:" ]]
  [[ "$output" =~ "ok sqlite:" ]]
  [[ "$output" =~ "ok db:" ]]
  [[ "$output" =~ "ok watchers:" ]]
  [[ "$output" =~ "summary:" ]]
}

@test "doctor: reports a stale watcher pidfile" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '%s\n' 999999 > "$TEST_SKILL_DIR/run/watch.dead-session.pid"

  run bash "$SCRIPTS/doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "warn watchers:" ]]
  [[ "$output" =~ "stale_pidfiles=1" ]]
}

@test "doctor: reports a stale watermark" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '%s\n' 12 > "$TEST_SKILL_DIR/run/watch.dead-session.watermark"

  run bash "$SCRIPTS/doctor.sh"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "warn run-artifacts:" ]]
  [[ "$output" =~ "watermarks=1" ]]
}

@test "doctor: json output is valid JSON" {
  run bash "$SCRIPTS/doctor.sh" --json
  [ "$status" -eq 0 ]
  json_file="$BATS_TEST_TMPDIR/doctor.json"
  printf '%s\n' "$output" > "$json_file"
  [ "$(sqlite_mem "SELECT json_valid(CAST(readfile('$(rf "$json_file")') AS TEXT));")" = "1" ]
  [ "$(sqlite_mem "SELECT json_array_length(json_extract(CAST(readfile('$(rf "$json_file")') AS TEXT), '$.checks'));")" -ge 5 ]
}
