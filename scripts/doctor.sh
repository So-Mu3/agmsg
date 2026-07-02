#!/usr/bin/env bash
set -euo pipefail

# Health checks for common agmsg runtime failures. This script is read-only
# unless --kill is given.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUN_DIR="$SKILL_DIR/run"

# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/compat.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/instance-id.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/actas-lock.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/type-registry.sh"

KILL=0
JSON=0
POSITIONALS=()
CHECK_STATUS=()
CHECK_NAME=()
CHECK_DETAIL=()
OK_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

usage() {
  cat <<EOF
Usage: doctor.sh [<agent_type> <project_path>] [--kill] [--json]
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --kill) KILL=1 ;;
    --json) JSON=1 ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) POSITIONALS+=("$1") ;;
  esac
  shift
done

if [ "${#POSITIONALS[@]}" -ne 0 ] && [ "${#POSITIONALS[@]}" -ne 2 ]; then
  usage >&2
  exit 2
fi

json_escape() {
  # Details are single-line by construction; still escape JSON metacharacters.
  printf '%s' "$1" | awk '
    BEGIN { ORS = "" }
    {
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\t/, "\\t")
      gsub(/\r/, "\\r")
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }'
}

add_check() {
  local status="$1" name="$2" detail="$3"
  CHECK_STATUS+=("$status")
  CHECK_NAME+=("$name")
  CHECK_DETAIL+=("$detail")
  case "$status" in
    ok) OK_COUNT=$((OK_COUNT + 1)) ;;
    warn) WARN_COUNT=$((WARN_COUNT + 1)) ;;
    fail) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
  esac
  if [ "$JSON" -eq 0 ]; then
    printf '%s %s: %s\n' "$status" "$name" "$detail"
  fi
}

is_msys() {
  _agmsg_detect_platform
  [ "${_agmsg_platform:-}" = "msys" ]
}

read_first_line() {
  local file="$1"
  [ -f "$file" ] || return 1
  IFS= read -r REPLY < "$file" || true
  printf '%s' "${REPLY:-}"
}

cmd_is_our_watch() {
  local cmd="$1" normalized skill_watch alt_watch win_watch
  [ -n "$cmd" ] || return 1
  normalized=$(printf '%s' "$cmd" | sed 's#\\#/#g')
  skill_watch="$SKILL_DIR/scripts/watch.sh"
  alt_watch=$(printf '%s' "$skill_watch" | sed 's#\\#/#g')
  case "$normalized" in
    *"$alt_watch"*) return 0 ;;
  esac
  if command -v cygpath >/dev/null 2>&1; then
    win_watch=$(cygpath -m "$skill_watch" 2>/dev/null | sed 's#\\#/#g' || true)
    if [ -n "$win_watch" ]; then
      case "$normalized" in
        *"$win_watch"*) return 0 ;;
      esac
    fi
  fi
  return 1
}

# Map an MSYS pid to its native Windows pid. Pidfiles record MSYS pids ($$ of
# watch.sh) while the Win32_Process scan reports native pids — comparing the
# two spaces directly never matches, which would misclassify every live
# watcher as an orphan (and --kill would then kill it). Echoes the input
# unchanged off MSYS or when the mapping fails.
to_native_pid() {
  local pid="$1" win
  if is_msys; then
    win=$(_compat_get_winpid "$pid" 2>/dev/null || true)
    case "$win" in ''|*[!0-9]*) ;; *) printf '%s' "$win"; return 0 ;; esac
  fi
  printf '%s' "$pid"
}

pid_is_self_or_child() {
  local pid="$1" ppid self_native
  self_native=$(to_native_pid "$$")
  [ "$pid" = "$$" ] || [ "$pid" = "$self_native" ] && return 0
  ppid=$(compat_get_ppid "$pid" 2>/dev/null || true)
  [ "$ppid" = "$$" ] || [ "$ppid" = "$self_native" ]
}

kill_verified_pid() {
  local pid="$1"
  if is_msys && command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command "Stop-Process -Id $pid -Force" >/dev/null 2>&1 || return 1
  else
    kill "$pid" 2>/dev/null || return 1
  fi
}

check_version() {
  local vf="$SKILL_DIR/VERSION" version
  if [ -r "$vf" ]; then
    version=$(read_first_line "$vf")
    add_check ok version "VERSION readable (${version:-unknown})"
  else
    # Older installs (pre-#117) never recorded VERSION — degraded provenance,
    # not a health failure.
    add_check warn version "VERSION not recorded at $vf (reinstall/--update to record provenance)"
  fi
}

check_sqlite() {
  local bin out detail tmp expected got sql_tmp
  bin=$(command -v sqlite3 2>/dev/null || true)
  if [ -z "$bin" ]; then
    add_check fail sqlite "sqlite3 not found on PATH"
    return
  fi

  out=$(agmsg_sqlite :memory: "SELECT 1;" 2>/dev/null | tr -d '\r' || true)
  if [ "$out" != "1" ]; then
    add_check fail sqlite "sqlite3=$bin memory SELECT failed (output=${out:-none})"
    return
  fi

  detail="sqlite3=$bin memory_ok=1"
  if is_msys; then
    mkdir -p "$RUN_DIR" 2>/dev/null || true
    tmp=$(mktemp "$RUN_DIR/doctor-sqlite.XXXXXX.json" 2>/dev/null || mktemp "${TMPDIR:-/tmp}/doctor-sqlite.XXXXXX.json")
    expected='{"agmsg":"doctor","n":1}'
    printf '%s' "$expected" > "$tmp"
    sql_tmp=$(agmsg_sql_readfile_path "$tmp")
    got=$(agmsg_sqlite :memory: "SELECT CAST(readfile('$sql_tmp') AS TEXT);" 2>/dev/null || true)
    rm -f "$tmp"
    if [ "$got" != "$expected" ]; then
      add_check fail sqlite "sqlite3=$bin JSON readfile roundtrip mismatch"
      return
    fi
    detail="$detail json_readfile_roundtrip=ok"
  fi

  add_check ok sqlite "$detail"
}

check_db() {
  local db integrity rows
  db=$(agmsg_db_path)
  if [ ! -f "$db" ]; then
    add_check ok db "messages DB missing (no messages yet): $db"
    return
  fi
  integrity=$(agmsg_sqlite "$db" "PRAGMA integrity_check;" 2>/dev/null | head -1 | tr -d '\r' || true)
  if [ "$integrity" != "ok" ]; then
    add_check fail db "integrity_check=${integrity:-failed} path=$db"
    return
  fi
  rows=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM messages;" 2>/dev/null | tr -d '\r' || true)
  case "$rows" in ''|*[!0-9]*) rows=unknown ;; esac
  add_check ok db "integrity=ok rows=$rows path=$db"
}

scan_watch_processes() {
  local pid cmd
  if is_msys; then
    command -v powershell.exe >/dev/null 2>&1 || return 0
    # shellcheck disable=SC2016  # PowerShell receives $_ and formats the process rows.
    powershell.exe -NoProfile -Command \
      'Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*watch.sh*" } | ForEach-Object { [Console]::WriteLine(("{0}`t{1}" -f $_.ProcessId, $_.CommandLine)) }' \
      2>/dev/null | tr -d '\r' | sed 's#\\#/#g'
    return 0
  fi
  command -v pgrep >/dev/null 2>&1 || return 0
  for pid in $(pgrep -f 'watch[.]sh' 2>/dev/null || true); do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    cmd=$(compat_get_cmdline "$pid" 2>/dev/null || true)
    [ -n "$cmd" ] || continue
    printf '%s\t%s\n' "$pid" "$cmd"
  done
}

check_watchers() {
  local alive=0 stale=0 unverified=0 orphans=0 killed_orphans=0 removed_pidfiles=0
  local f pid cmd native os_pid os_cmd covered_pids=() stale_pidfiles=()
  local i covered

  if [ -d "$RUN_DIR" ]; then
    for f in "$RUN_DIR"/watch.*.pid; do
      [ -f "$f" ] || continue
      pid=$(read_first_line "$f")
      case "$pid" in
        ''|*[!0-9]*)
          stale=$((stale + 1))
          stale_pidfiles+=("$f")
          continue ;;
      esac
      # Pidfiles record the watcher's MSYS $$ — probe with kill -0 (same pid
      # space). _agmsg_pid_alive's tasklist path expects NATIVE pids and would
      # misread every live MSYS watcher as dead (then the process-table scan
      # counts it as an orphan and --kill would reap a live watcher).
      if kill -0 "$pid" 2>/dev/null; then
        cmd=$(compat_get_cmdline "$pid" 2>/dev/null || true)
        if cmd_is_our_watch "$cmd"; then
          alive=$((alive + 1))
          covered_pids+=("$pid")
          # Also cover the native pid so the Win32_Process scan (native ids)
          # recognizes this watcher as accounted for.
          native=$(to_native_pid "$pid")
          [ "$native" != "$pid" ] && covered_pids+=("$native")
        else
          unverified=$((unverified + 1))
          stale=$((stale + 1))
          stale_pidfiles+=("$f")
        fi
      else
        stale=$((stale + 1))
        stale_pidfiles+=("$f")
      fi
    done
  fi

  while IFS=$'\t' read -r os_pid os_cmd; do
    case "${os_pid:-}" in ''|*[!0-9]*) continue ;; esac
    [ -n "${os_cmd:-}" ] || continue
    pid_is_self_or_child "$os_pid" && continue
    cmd_is_our_watch "$os_cmd" || continue
    i=0
    covered=0
    while [ "$i" -lt "${#covered_pids[@]}" ]; do
      if [ "${covered_pids[$i]}" = "$os_pid" ]; then
        covered=1
        break
      fi
      i=$((i + 1))
    done
    if [ "$covered" -eq 1 ]; then
      continue
    fi
    orphans=$((orphans + 1))
    if [ "$KILL" -eq 1 ]; then
      if kill_verified_pid "$os_pid"; then
        killed_orphans=$((killed_orphans + 1))
      fi
    fi
  done <<EOF
$(scan_watch_processes || true)
EOF

  if [ "$KILL" -eq 1 ]; then
    i=0
    while [ "$i" -lt "${#stale_pidfiles[@]}" ]; do
      f=${stale_pidfiles[$i]}
      if [ -f "$f" ]; then
        rm -f "$f" && removed_pidfiles=$((removed_pidfiles + 1))
      fi
      i=$((i + 1))
    done
  fi

  local detail status
  detail="alive=$alive stale_pidfiles=$stale unverified_pidfiles=$unverified orphans=$orphans"
  [ "$KILL" -eq 1 ] && detail="$detail killed_orphans=$killed_orphans removed_pidfiles=$removed_pidfiles"
  status=ok
  if [ "$stale" -gt 0 ] || [ "$unverified" -gt 0 ] || [ "$orphans" -gt 0 ]; then
    status=warn
  fi
  add_check "$status" watchers "$detail"
}

remove_file_if_present() {
  local file="$1"
  [ -f "$file" ] || return 1
  rm -f "$file"
}

check_run_artifacts() {
  local watermarks=0 ready=0 locks=0 markers=0 removed=0
  local f owner sid pid

  if [ -d "$RUN_DIR" ]; then
    for f in "$RUN_DIR"/watch.*.watermark; do
      [ -f "$f" ] || continue
      sid=${f##*/}; sid=${sid#watch.}; sid=${sid%.watermark}
      # A live watcher pidfile for the same instance id is the authoritative
      # liveness signal — a bare-sid session has no cc-instance record, so
      # actas_lock_sid_alive alone would flag (and --kill would delete) the
      # watermark of a healthy running watcher.
      pid=""
      [ -f "$RUN_DIR/watch.$sid.pid" ] && pid=$(read_first_line "$RUN_DIR/watch.$sid.pid")
      case "$pid" in
        ''|*[!0-9]*) pid="" ;;
      esac
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        continue
      fi
      if ! actas_lock_sid_alive "$sid"; then
        watermarks=$((watermarks + 1))
        if [ "$KILL" -eq 1 ] && remove_file_if_present "$f"; then removed=$((removed + 1)); fi
      fi
    done

    for f in "$RUN_DIR"/ready.*; do
      [ -f "$f" ] || continue
      owner=$(read_first_line "$f")
      if [ -z "$owner" ] || ! actas_lock_sid_alive "$owner"; then
        ready=$((ready + 1))
        if [ "$KILL" -eq 1 ] && remove_file_if_present "$f"; then removed=$((removed + 1)); fi
      fi
    done

    for f in "$RUN_DIR"/actas.*.session; do
      [ -f "$f" ] || continue
      owner=$(read_first_line "$f")
      if [ -z "$owner" ] || ! actas_lock_sid_alive "$owner"; then
        locks=$((locks + 1))
        if [ "$KILL" -eq 1 ] && remove_file_if_present "$f"; then removed=$((removed + 1)); fi
      fi
    done

    for f in "$RUN_DIR"/proj.*.project; do
      [ -f "$f" ] || continue
      pid=${f##*/proj.}; pid=${pid%.project}
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      # Markers are keyed by MSYS-visible pids (upstream marker GC also uses
      # kill -0) — see the pidfile note above.
      if ! kill -0 "$pid" 2>/dev/null; then
        markers=$((markers + 1))
        if [ "$KILL" -eq 1 ] && remove_file_if_present "$f"; then removed=$((removed + 1)); fi
      fi
    done
  fi

  local total detail status
  total=$((watermarks + ready + locks + markers))
  detail="watermarks=$watermarks ready=$ready actas_locks=$locks project_markers=$markers"
  [ "$KILL" -eq 1 ] && detail="$detail removed=$removed"
  status=ok
  [ "$total" -gt 0 ] && status=warn
  add_check "$status" run-artifacts "$detail"
}

check_delivery() {
  local type="$1" project="$2" output mode hf rel sql_hf valid
  output=$("$SCRIPT_DIR/delivery.sh" status "$type" "$project" 2>&1 || true)
  mode=$(printf '%s\n' "$output" | sed -n 's/^mode: //p' | head -1)
  if [ -z "$mode" ]; then
    add_check fail delivery "delivery.sh status did not report mode for $type $project"
    return
  fi

  if [ "$type" = "claude-code" ]; then
    rel=$(agmsg_type_get "$type" hooks_file 2>/dev/null || true)
    if [ -z "$rel" ]; then
      add_check fail delivery "hooks_file not registered for claude-code"
      return
    fi
    hf="$project/$rel"
    if [ -f "$hf" ]; then
      sql_hf=$(agmsg_sql_readfile_path "$hf")
      valid=$(agmsg_sqlite_mem "SELECT json_valid(CAST(readfile('$sql_hf') AS TEXT));" 2>/dev/null || echo 0)
      if [ "$valid" != "1" ]; then
        add_check fail delivery "mode=$mode settings_json=invalid file=$hf"
        return
      fi
      add_check ok delivery "mode=$mode settings_json=valid file=$hf"
      return
    fi
  fi

  add_check ok delivery "mode=$mode"
}

print_json() {
  local i=0 count first=1
  count=${#CHECK_STATUS[@]}
  printf '{"checks":['
  while [ "$i" -lt "$count" ]; do
    [ "$first" -eq 1 ] || printf ','
    first=0
    printf '{"status":"%s","name":"%s","detail":"%s"}' \
      "$(json_escape "${CHECK_STATUS[$i]}")" \
      "$(json_escape "${CHECK_NAME[$i]}")" \
      "$(json_escape "${CHECK_DETAIL[$i]}")"
    i=$((i + 1))
  done
  printf '],"summary":{"ok":%s,"warn":%s,"fail":%s,"exit_code":%s}}\n' \
    "$OK_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$([ "$FAIL_COUNT" -gt 0 ] && printf 1 || printf 0)"
}

check_version
check_sqlite
check_db
check_watchers
check_run_artifacts

if [ "${#POSITIONALS[@]}" -eq 2 ]; then
  check_delivery "${POSITIONALS[0]}" "${POSITIONALS[1]}"
fi

if [ "$JSON" -eq 1 ]; then
  print_json
else
  printf 'summary: ok=%s warn=%s fail=%s\n' "$OK_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
fi

[ "$FAIL_COUNT" -eq 0 ]
