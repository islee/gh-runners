#!/usr/bin/env bats
# shellcheck disable=SC2034  # globals consumed by the sourced script under test
# Tests for the heartbeat's foreign-runner tripwire latch and its alert hook (slots/heartbeat.sh
# tripwire_observe / tripwire_write / tripwire_alert):
#   - a non-fleet name or wrong labels latches on the first listing;
#   - a valid fleet name with the right labels above the slot count (the "grace" shape, which can be
#     the pool's own runner mid-change) latches when foreign rows are in two consecutive successful
#     listings, whatever their ids;
#   - the latch file records the rows; ALERT_CMD runs once per latch, retried while it fails.
# End to end through `bash heartbeat.sh` with the curl shim from helpers.bash. Offline.

load helpers

GOOD='{"id":1,"name":"ghr-light-1","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":2,"name":"ghr-light-2","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":3,"name":"ghr-light-3","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}'
# grace shape: valid fleet name, right labels, slot number above LIGHT_SLOTS=3, no state file
GRACE='{"id":99,"name":"ghr-light-7","status":"online","busy":true,"labels":[{"name":"ghr-light"}]}'
# grace_id ID — the grace-shape runner under another id (re-registered)
grace_id() { printf '{"id":%s,"name":"ghr-light-7","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}' "$1"; }
INVALID='{"id":77,"name":"intruder","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}'
BADLABEL='{"id":78,"name":"ghr-light-7","status":"online","busy":false,"labels":[{"name":"ghr-light"},{"name":"self-hosted"}]}'

setup() {
  slots_setup
  export GHR_STATE_DIR="$W/state" GHR_HB_ROOT="$W/hbroot"
  mkdir -p "$GHR_HB_ROOT"
  TW="$GHR_HB_ROOT/tripwire"
  ALERT_LOG="$W/alert.log"
  # the hook: records each call (argv + stdin) and exits with the code in $W/alert.rc (default 0)
  printf '#!/bin/bash\n{ echo "CALL $*"; cat; echo END; } >> %q\nexit "$(cat %q 2>/dev/null || echo 0)"\n' \
    "$ALERT_LOG" "$W/alert.rc" > "$W/alert-hook"
  chmod 0755 "$W/alert-hook"
  route_token
  route PATCH /repos/test-org/repo-a/actions/variables/SELF_HOSTED_STATE 204 ''
  route PATCH /repos/test-org/repo-b/actions/variables/SELF_HOSTED_STATE 204 ''
}

# beat FOREIGN_JSON — one heartbeat run with the three healthy light slots plus FOREIGN_JSON runners
# (empty = clean org). Slot files are restamped "now" so the real clock sees them fresh.
beat() {
  local now n extra=""
  now=$(date -u +%s)
  for n in 1 2 3; do
    printf '{"slot":"light-%s","class":"light","n":%s,"state":"registered","ts":%s,"since":%s,"last_exit":0}\n' "$n" "$n" "$now" "$now" > "$W/state/light-$n.json"
  done
  [ -z "$1" ] || extra=",$1"
  route GET /orgs/test-org/actions/runners 200 "{\"runners\":[$GOOD$extra]}"
  : > "$CURL_LOG"
  run bash "$SLOTS_DIR/heartbeat.sh"
}
with_hook() { printf 'ALERT_CMD=%s\n' "$W/alert-hook" >> "$W/slots.env"; }
published() { grep '^BODY ' "$CURL_LOG" | tail -1 | sed -n 's/.*"value":"\([^"@]*\)@.*/\1/p'; }
alert_calls() { if [ -e "$ALERT_LOG" ]; then grep -c '^CALL ' "$ALERT_LOG" || true; else echo 0; fi; }
ISO='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z'

@test "grace shape, one sighting: logged, no latch, no alert, state stays ok" {
  with_hook
  beat "$GRACE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE foreign runner (grace) id=99 name=ghr-light-7"* ]] || false
  [[ "$output" == *"TRIPWIRE grace: latches if any foreign runner is listed again next heartbeat"* ]] || false
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(alert_calls)" = 0 ]
  grep -q $'^99\tghr-light-7\t' "$GHR_HB_ROOT/hb/tripwire_seen"
}

@test "grace shape, two consecutive sightings: latch, row recorded, alert invoked once across further heartbeats" {
  with_hook
  beat "$GRACE"
  [ ! -e "$TW" ]
  beat "$GRACE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE latch: foreign rows in two consecutive listings"* ]] || false
  [[ "$output" == *"tripwire alert sent via ALERT_CMD"* ]] || false
  [ "$(published)" = down ]
  # the recorded row: id, name, status, busy, labels, kind, first_seen, recorded
  grep -Eq "^row	99	ghr-light-7	online	true	ghr-light	kind=grace	first_seen=$ISO	recorded=$ISO\$" "$TW"
  grep -Eq "^latched_at=$ISO\$" "$TW"
  grep -q '^alert=sent ' "$TW"
  # the hook got the kind on argv and the latch file's rows on stdin
  [ "$(alert_calls)" = 1 ]
  grep -q '^CALL tripwire$' "$ALERT_LOG"
  grep -q $'^row\t99\tghr-light-7' "$ALERT_LOG"
  # still present on the next two heartbeats: still down, no second alert, no duplicate row
  beat "$GRACE"
  beat "$GRACE"
  [ "$(published)" = down ]
  [ "$(alert_calls)" = 1 ]
  [ "$(grep -c $'^row\t99\t' "$TW")" -eq 1 ]
}

@test "a foreign runner with a NEW id on every heartbeat still latches on the 2nd listing; both rows recorded" {
  with_hook
  beat "$(grace_id 501)"
  [ ! -e "$TW" ]
  beat "$(grace_id 502)"
  [ -e "$TW" ]
  [ "$(published)" = down ]
  grep -q $'^row\t501\tghr-light-7\t' "$TW"
  grep -q $'^row\t502\tghr-light-7\t' "$TW"
  [ "$(alert_calls)" = 1 ]
}

@test "a non-fleet name latches on the FIRST listing" {
  with_hook
  beat "$INVALID"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE latch: a non-fleet name or wrong labels"* ]] || false
  [ "$(published)" = down ]
  grep -Eq "^row	77	intruder	online	false	ghr-light	kind=immediate	first_seen=$ISO	recorded=$ISO\$" "$TW"
  [ "$(alert_calls)" = 1 ]
}

@test "a runner with NO labels latches on the FIRST listing and its empty labels field is kept in the row" {
  with_hook
  beat '{"id":79,"name":"ghr-light-7","status":"offline","busy":false,"labels":[]}'
  [ "$(published)" = down ]
  grep -q $'^row\t79\tghr-light-7\toffline\tfalse\t\tkind=immediate\tfirst_seen=' "$TW"
  [ "$(alert_calls)" = 1 ]
}

@test "a fleet name with labels that do not match the pool's label set latches on the FIRST listing" {
  with_hook
  beat "$BADLABEL"
  [ "$(published)" = down ]
  grep -q $'^row\t78\tghr-light-7\tonline\tfalse\tghr-light,self-hosted\tkind=immediate' "$TW"
  [ "$(alert_calls)" = 1 ]
}

@test "grace shape: one sighting then clean -> no latch; sighting, clean, sighting -> no latch" {
  with_hook
  beat "$GRACE"
  beat ""
  [ "$status" -eq 0 ]
  [ ! -e "$TW" ]
  [ ! -s "$GHR_HB_ROOT/hb/tripwire_seen" ]
  [ "$(published)" = ok ]
  beat "$GRACE"
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(alert_calls)" = 0 ]
}

@test "a failed runner listing between two grace sightings neither clears nor confirms: the next sighting latches" {
  beat "$GRACE"
  route GET /orgs/test-org/actions/runners 500 '{}'
  run bash "$SLOTS_DIR/heartbeat.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$TW" ]
  grep -q $'^99\t' "$GHR_HB_ROOT/hb/tripwire_seen"
  beat "$(grace_id 100)"
  [ -e "$TW" ]
}

@test "alert hook unset: the latch is still recorded, and the log says clearly that nobody is notified" {
  beat "$INVALID"
  [ "$status" -eq 0 ]
  grep -q $'^row\t77\tintruder' "$TW"
  [ "$(published)" = down ]
  [[ "$output" == *"ERROR tripwire latched but ALERT_CMD is unset: nobody is notified"* ]] || false
  grep -q '^alert=unset ' "$TW"
  [ "$(alert_calls)" = 0 ]
  # the unset line is written once, not on every heartbeat
  beat "$INVALID"
  [ "$(grep -c '^alert=unset' "$TW")" -eq 1 ]
  # configuring the hook later delivers the alert for the standing latch, once
  with_hook
  beat "$INVALID"
  beat "$INVALID"
  [ "$(alert_calls)" = 1 ]
  grep -q '^alert=sent ' "$TW"
}

@test "a failing hook is retried until it succeeds; after ALERT_MAX_ATTEMPTS it gives up but the latch stays and the ERROR names it" {
  with_hook
  echo 3 > "$W/alert.rc"
  beat "$INVALID"
  [[ "$output" == *"ERROR tripwire alert failed (rc=3, attempt 1/10)"* ]] || false
  grep -q '^alert=failed .* rc=3$' "$TW"
  echo 0 > "$W/alert.rc"
  beat "$INVALID"
  [ "$(alert_calls)" = 2 ]
  grep -q '^alert=sent ' "$TW"
  beat "$INVALID"
  [ "$(alert_calls)" = 2 ]
  # cap: with 2 allowed failures the hook is not called a third time
  rm -f "$TW" "$ALERT_LOG"
  printf 'ALERT_MAX_ATTEMPTS=2\n' >> "$W/slots.env"
  echo 1 > "$W/alert.rc"
  beat "$INVALID"
  beat "$INVALID"
  [[ "$output" == *"giving up, nobody is notified of the latch in $TW"* ]] || false
  # the org is clean again, but the latch stays (only an operator clears it) and every heartbeat
  # logs an ERROR that names it
  beat ""
  [ -e "$TW" ]
  grep -q $'^row\t77\tintruder' "$TW"
  [ "$(published)" = down ]
  [[ "$output" =~ ERROR\ tripwire\ LATCHED\ since\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ \($TW\):\ alert\ gave\ up\ after\ 2\ failed\ attempts ]] || false
  [ "$(alert_calls)" = 2 ]
}

@test "a hook that hangs is killed after ALERT_TIMEOUT_SECS and counts as a failure" {
  printf '#!/bin/bash\nsleep 30\n' > "$W/slow-hook"
  chmod 0755 "$W/slow-hook"
  printf 'ALERT_CMD=%s\nALERT_TIMEOUT_SECS=1\n' "$W/slow-hook" >> "$W/slots.env"
  start=$(date -u +%s)
  beat "$INVALID"
  [ "$(( $(date -u +%s) - start ))" -lt 15 ]
  [[ "$output" == *"ALERT_CMD timed out after 1s"* ]] || false
  grep -q '^alert=failed ' "$TW"
}

@test "a relative or non-executable ALERT_CMD is refused as a failure (never run through a shell)" {
  printf 'ALERT_CMD=alert-hook\n' >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"ALERT_CMD is not an absolute path to an executable"* ]] || false
  grep -q '^alert=failed .* rc=126$' "$TW"
  [ "$(alert_calls)" = 0 ]
}

@test "a latch file from before this change (no alert line) still forces down and alerts once" {
  with_hook
  echo latched > "$TW"
  beat ""
  [ "$(published)" = down ]
  [ "$(alert_calls)" = 1 ]
  [ "$(head -1 "$TW")" = latched ]
}
