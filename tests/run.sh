#!/usr/bin/env bash
# Integration tests for tapectl, using a fake ltfs (a bind mount) instead of a
# tape drive. Needs root (for mount) plus rsync, gawk, findutils, procps and
# util-linux, all of which the image has.
#
#   In the image (what CI does):
#     docker run --rm --privileged -v "$PWD/tests:/tests:ro" --entrypoint /tests/run.sh tape-archive:ci
#   On a host, as root:
#     sudo TAPECTL="$PWD/tapectl" tests/run.sh [name-filter]
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAPECTL="${TAPECTL:-tapectl}"
FILTER="${1:-}"
WORK="$(mktemp -d)"

# Unmount the fake tape, waiting out anything holding it busy
release_tape() {
  local i
  for ((i = 0; i < 20; i++)); do
    mountpoint -q "$WORK/tape" || return 0
    umount "$WORK/tape" 2>/dev/null && return 0
    sleep 0.5
  done
  umount -l "$WORK/tape"
}
trap 'release_tape; rm -rf --one-file-system "$WORK"' EXIT

PASS=0 FAIL=0 FAILED=()
LOG="" RC=0 PID=""

# Fresh source, tape and log for each test
setup() {
  release_tape
  rm -rf --one-file-system "$WORK"/{src,tape,store,log}
  mkdir -p "$WORK"/{src,tape,store}
  LOG="$WORK/log"; : >"$LOG"
  export TAPE_DEVICE=/dev/null TAPE_MOUNT="$WORK/tape" TAPE_SOURCE="$WORK/src"
  export LTFS_BIN="$TESTS_DIR/bin/ltfs" FAKE_TAPE_STORE="$WORK/store"
  export TAPE_SPEED_TEST_SECS=2 TAPE_MIN_RATE=50 TAPE_SPEED_CHECK=fail
  export TAPE_SLOW_WARN_SECS=60 TAPE_PROGRESS_SECS=60
  unset RSYNC_EXTRA LTFS_OPTS FAKE_TAPE_BUSY_SECS
}

mkfile() { head -c "$2" /dev/urandom >"$WORK/src/$1"; }

# Run tapectl in the foreground; output in $LOG, exit code in $RC
run() { RC=0; "$TAPECTL" "$@" >"$LOG" 2>&1 </dev/null || RC=$?; }

# Run tapectl in the background (for signal tests); wait with finish
start() { "$TAPECTL" "$@" >"$LOG" 2>&1 </dev/null & PID=$!; }
finish() { RC=0; wait "$PID" || RC=$?; PID=""; }

# Wait up to $2 seconds (default 30) for a pattern in the log
wait_log() {
  local i
  for ((i = 0; i < ${2:-30} * 10; i++)); do
    grep -q -- "$1" "$LOG" && return 0
    sleep 0.1
  done
  echo "timed out waiting for '$1' in output" >&2
  return 1
}

expect_rc()        { [[ "$RC" -eq "$1" ]] || { echo "expected exit $1, got $RC" >&2; return 1; }; }
expect_fail()      { [[ "$RC" -ne 0 ]] || { echo "expected failure, got exit 0" >&2; return 1; }; }
expect_log()       { grep -q -- "$1" "$LOG" || { echo "expected output to contain '$1'" >&2; return 1; }; }
expect_no_log()    { ! grep -q -- "$1" "$LOG" || { echo "expected output NOT to contain '$1'" >&2; return 1; }; }
expect_unmounted() { ! mountpoint -q "$WORK/tape" || { echo "tape is still mounted" >&2; return 1; }; }
# The archive's files are on the "tape" and identical to the source
expect_on_tape() {
  local d; d=$(find "$WORK/store" -mindepth 1 -maxdepth 1 -type d | head -1)
  [[ -n "$d" ]] || { echo "nothing written to tape" >&2; return 1; }
  local changes; changes=$(rsync -rcn --itemize-changes --delete "$WORK/src"/ "$d"/)
  [[ -z "$changes" ]] || { echo "tape contents differ from source:" >&2; echo "$changes" >&2; return 1; }
}

t() {
  local name="$1"; shift
  [[ -z "$FILTER" || "$name" == *"$FILTER"* ]] || return 0
  setup
  # Not in an if or before || / &&: bash ignores set -e in a subshell used
  # as a condition, so the first failed check wouldn't stop the test. This
  # shell doesn't use set -e, so a failing subshell just sets $?.
  local rc
  ( set -e; "$@" )
  rc=$?
  if [[ $rc -eq 0 ]]; then
    PASS=$((PASS + 1)); echo "ok   $name"
  else
    FAIL=$((FAIL + 1)); FAILED+=("$name"); echo "FAIL $name"
    sed 's/^/     | /' "$LOG"
  fi
  # Leftovers from a failed signal test
  pkill -KILL -x tapectl 2>/dev/null; pkill -KILL -x rsync 2>/dev/null
  sleep 0.2
}

# ---------------------------------------------------------------- basics

test_help() {
  run help
  expect_rc 0
  expect_log "Usage: tapectl"
}

test_unknown_option() {
  mkfile a 1K
  run archive --bogus
  expect_fail
  expect_log "unknown archive option"
}

test_archive_verify() {
  mkfile a 3M; mkdir "$WORK/src/sub"; mkfile sub/b 1K
  run archive --verify --dest t1
  expect_rc 0
  expect_log "Verification OK"
  expect_log "Archive complete: /t1"
  expect_unmounted
  expect_on_tape
}

test_dry_run_writes_nothing() {
  mkfile a 1M
  run archive --dry-run
  expect_rc 0
  expect_unmounted
  [[ -z "$(ls -A "$WORK/store")" ]] || { echo "dry run wrote to tape" >&2; return 1; }
}

# A file missing on tape must fail verification, not pass silently
test_verify_detects_difference() {
  mkfile a 1M; mkfile b 1M
  export RSYNC_EXTRA="--exclude=b"
  run archive --verify
  expect_fail
  expect_log "verification FAILED"
  expect_unmounted
}

test_bad_dest() {
  mkfile a 1K
  run archive --dest ../escape
  expect_fail
  expect_log "simple relative name"
}

# ------------------------------------------------------------------ info

# LTFS exposes these as virtual xattrs on the mount root; the fake tape is a
# bind mount of $FAKE_TAPE_STORE, so set them there
set_tape_attrs() {
  local kv
  for kv in "$@"; do
    # Quoted so setfattr stores text (it reads a bare 0x... as hex bytes)
    setfattr -n "user.ltfs.${kv%%=*}" -v "\"${kv#*=}\"" "$WORK/store" \
      || { echo "cannot set user xattrs on $WORK/store (filesystem without user xattr support?)" >&2; return 1; }
  done
}

test_info() {
  set_tape_attrs volumeName=ARC001 mamBarcode=ARC001L5 volumeSerial=ARC001 \
    volumeUUID=1b2c3d4e-0000-4000-8000-000000000001 volumeFormatTime=2026-12-01T10:00:00.000000000Z \
    volumeBlocksize=524288 volumeCompression=1 mediaEncrypted=false \
    mediaDataPartitionTotalCapacity=1430000 mediaDataPartitionAvailableSpace=1072500 \
    mediaStorageAlert=0x0000000000000000 mediaLoads=12 mediaMBWritten=400000 mediaMBRead=380000 \
    mediaRecoveredWriteErrors=3 mediaPermanentWriteErrors=0 mediaRecoveredReadErrors=1 mediaPermanentReadErrors=0
  run info
  expect_rc 0
  expect_log "Label: *ARC001$"
  expect_log "Barcode: *ARC001L5"
  expect_log "UUID: *1b2c3d4e-0000-4000-8000-000000000001"
  expect_log "Total: *1430000 MiB (1.50 TB)"
  expect_log "Free: *1072500 MiB (1.12 TB)"
  expect_log "Used: *357500 MiB (0.37 TB) 25%"
  expect_log "Tape alerts: *none"
  expect_log "Loads: *12"
  expect_log "Write errors (rec/perm): *3 / 0"
  expect_no_log "WARNING"
  expect_log "Unmounted."
  expect_unmounted
}

# Attributes LTFS can't report (e.g. no cartridge memory) show as "-"
test_info_missing_attrs() {
  set_tape_attrs volumeName=ARC002 mediaStorageAlert=0x0000000000000004 mediaPermanentWriteErrors=2
  run info
  expect_rc 0
  expect_log "Label: *ARC002$"
  expect_log "Barcode: *-$"
  expect_log "Total: *-$"
  expect_no_log "Used:"
  expect_log "Tape alerts: *0x0000000000000004 (non-zero"
  expect_log "2 permanent write error(s)"
  expect_unmounted
}

# ---------------------------------------------------------- empty source

test_empty_source_refused() {
  run archive
  expect_fail
  expect_log "is empty"
  expect_unmounted
  expect_no_log "Mounting"
}

test_allow_empty() {
  run archive --allow-empty
  expect_rc 0
  expect_log "Archive complete"
}

# ----------------------------------------------------------- validation

test_invalid_settings() {
  mkfile a 1K
  local v
  for v in TAPE_SPEED_TEST_SECS=1m TAPE_SPEED_TEST_SECS=0 TAPE_SLOW_WARN_SECS=2.5 \
           TAPE_PROGRESS_SECS=x TAPE_MIN_RATE=fast TAPE_SPEED_CHECK=maybe; do
    export "${v?}"
    run archive
    if ! { expect_fail && expect_log "${v%%=*}" && expect_no_log "Mounting"; }; then
      echo "setting $v was not rejected" >&2
      return 1
    fi
    export TAPE_SPEED_TEST_SECS=2 TAPE_SLOW_WARN_SECS=60 TAPE_PROGRESS_SECS=60 \
           TAPE_MIN_RATE=50 TAPE_SPEED_CHECK=fail
  done
}

# ---------------------------------------------------------- speed check

test_speed_check_fails_slow_source() {
  mkfile a 1M
  PATH="$TESTS_DIR/slowbin:$PATH" run archive
  expect_fail
  expect_log "below TAPE_MIN_RATE"
  expect_no_log "Mounting"
}

test_speed_check_warn_continues() {
  mkfile a 1M
  TAPE_SPEED_CHECK=warn PATH="$TESTS_DIR/slowbin:$PATH" run archive
  expect_rc 0
  expect_log "continuing because TAPE_SPEED_CHECK=warn"
  expect_log "Archive complete"
}

test_speed_check_skipped() {
  mkfile a 1M
  PATH="$TESTS_DIR/slowbin:$PATH" run archive --no-speed-check
  expect_rc 0
  expect_no_log "Measuring source read speed"
  TAPE_MIN_RATE=0 PATH="$TESTS_DIR/slowbin:$PATH" run archive
  expect_rc 0
  expect_no_log "Measuring source read speed"
}

test_speed_check_small_source() {
  mkfile a 1M
  run archive
  expect_rc 0
  expect_log "too small to judge"
}

# ------------------------------------------------------ transfer monitor

test_slow_transfer_warns() {
  mkfile a 12M
  export RSYNC_EXTRA="--bwlimit=2000" TAPE_MIN_RATE=10 TAPE_SLOW_WARN_SECS=3
  run archive --no-speed-check
  expect_rc 0
  expect_log "has been below 10 MB/s"
  expect_log "throughput was below 10 MB/s for"
  # Not on a tty: progress is logged every TAPE_PROGRESS_SECS (60s) plus the
  # final line, not once a second
  local n; n=$(grep -c '% ' "$LOG" || true)
  (( n <= 3 )) || { echo "expected at most 3 progress lines, got $n" >&2; return 1; }
  expect_on_tape
}

test_fast_transfer_quiet() {
  mkfile a 20M
  export TAPE_MIN_RATE=1
  run archive --no-speed-check
  expect_rc 0
  expect_no_log "WARNING"
}

# ------------------------------------------------------------- signals

test_sigterm_mid_copy_unmounts() {
  mkfile a 20M
  export RSYNC_EXTRA="--bwlimit=2000"
  start archive --no-speed-check
  wait_log "Copying"
  sleep 2
  kill -TERM "$PID"
  finish
  expect_rc 143
  expect_log "Terminated"
  expect_log "Unmounted."
  expect_unmounted
  pgrep -x rsync >/dev/null && { echo "rsync still running" >&2; return 1; }
  return 0
}

# A signal while the unmount is retrying must not abandon it
test_sigterm_during_unmount_ignored() {
  mkfile a 1M
  export FAKE_TAPE_BUSY_SECS=6
  start archive --no-speed-check
  wait_log "Unmounting"
  sleep 1
  # Still retrying the busy unmount when the signals arrive
  kill -0 "$PID" 2>/dev/null || { echo "tapectl exited before the signal" >&2; return 1; }
  mountpoint -q "$WORK/tape" || { echo "unmounted before the signal" >&2; return 1; }
  kill -TERM "$PID"; sleep 0.5; kill -TERM "$PID"
  finish
  expect_rc 0
  expect_log "Unmounted."
  expect_unmounted
}

for f in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
  t "${f#test_}" "$f"
done

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || { printf '  %s\n' "${FAILED[@]}"; exit 1; }
