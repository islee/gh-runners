#!/usr/bin/env bats
# shellcheck disable=SC2034  # globals consumed by the sourced script under test
# Tests for the heartbeat's foreign-runner tripwire latch and its alert hook (slots/heartbeat.sh
# tripwire_observe / tripwire_write / tripwire_alert): two consecutive sightings of the same runner id
# latch, the latch file records the rows, ALERT_CMD runs once per latch (retried while it fails).
# End to end through `bash heartbeat.sh` with the curl shim from helpers.bash. Offline.

load helpers

GOOD='{"id":1,"name":"ghr-light-1","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":2,"name":"ghr-light-2","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":3,"name":"ghr-light-3","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}'
FOREIGN='{"id":99,"name":"intruder","status":"online","busy":true,"labels":[{"name":"ghr-light"},{"name":"self-hosted"}]}'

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

@test "one sighting: logged as a sighting, no latch, no alert, state stays ok" {
  with_hook
  beat "$FOREIGN"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE sighting 1/2"*"id=99"*"intruder"* ]]
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(alert_calls)" = 0 ]
  # the sighting is remembered for the next heartbeat
  grep -q $'^99\tintruder\t' "$GHR_HB_ROOT/hb/tripwire_seen"
}

@test "two consecutive same-id sightings: latch, row recorded, alert invoked once across further heartbeats" {
  with_hook
  beat "$FOREIGN"
  [ ! -e "$TW" ]
  beat "$FOREIGN"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE confirmed foreign runner id=99"* ]]
  [[ "$output" == *"tripwire alert sent via ALERT_CMD"* ]]
  [ -e "$TW" ]
  [ "$(published)" = down ]
  # the recorded row: id, name, status, busy, labels, first_seen, confirmed
  grep -Eq $'^row\t99\tintruder\tonline\ttrue\tghr-light,self-hosted\tfirst_seen=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\tconfirmed=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$TW"
  grep -Eq '^latched_at=[0-9]{4}-' "$TW"
  grep -q '^alert=sent ' "$TW"
  # the hook got the kind on argv and the latch file's rows on stdin
  [ "$(alert_calls)" = 1 ]
  grep -q '^CALL tripwire$' "$ALERT_LOG"
  grep -q $'^row\t99\tintruder' "$ALERT_LOG"
  # still present on the next two heartbeats: still down, no second alert, no duplicate row
  beat "$FOREIGN"
  beat "$FOREIGN"
  [ "$(published)" = down ]
  [ "$(alert_calls)" = 1 ]
  [ "$(grep -c $'^row\t99\t' "$TW")" -eq 1 ]
}

@test "sighting, clean, sighting: no latch (the clean listing forgets the first sighting)" {
  with_hook
  beat "$FOREIGN"
  beat ""
  [ "$status" -eq 0 ]
  [ ! -s "$GHR_HB_ROOT/hb/tripwire_seen" ]
  beat "$FOREIGN"
  [[ "$output" == *"TRIPWIRE sighting 1/2"* ]]
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(alert_calls)" = 0 ]
}

@test "two sightings of DIFFERENT ids do not latch" {
  beat '{"id":98,"name":"intruder","status":"online","busy":false,"labels":[]}'
  beat '{"id":99,"name":"intruder","status":"online","busy":false,"labels":[]}'
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
}

@test "a failed runner listing between two sightings neither confirms nor forgets" {
  beat "$FOREIGN"
  route GET /orgs/test-org/actions/runners 500 '{}'
  run bash "$SLOTS_DIR/heartbeat.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$TW" ]
  beat "$FOREIGN"
  [ -e "$TW" ]
}

@test "alert hook unset: the latch is still recorded, and the log says clearly that nobody is notified" {
  beat "$FOREIGN"
  beat "$FOREIGN"
  [ "$status" -eq 0 ]
  [ -e "$TW" ]
  grep -q $'^row\t99\tintruder' "$TW"
  [ "$(published)" = down ]
  [[ "$output" == *"ERROR tripwire latched but ALERT_CMD is unset: nobody is notified"* ]]
  grep -q '^alert=unset ' "$TW"
  [ "$(alert_calls)" = 0 ]
  # the unset line is written once, not on every heartbeat
  beat "$FOREIGN"
  [ "$(grep -c '^alert=unset' "$TW")" -eq 1 ]
  # configuring the hook later delivers the alert for the standing latch, once
  with_hook
  beat "$FOREIGN"
  beat "$FOREIGN"
  [ "$(alert_calls)" = 1 ]
  grep -q '^alert=sent ' "$TW"
}

@test "a failing hook is retried on later heartbeats until it succeeds, and capped at ALERT_MAX_ATTEMPTS" {
  with_hook
  echo 3 > "$W/alert.rc"
  beat "$FOREIGN"
  beat "$FOREIGN"
  [[ "$output" == *"ERROR tripwire alert failed (rc=3, attempt 1/10)"* ]]
  grep -q '^alert=failed .* rc=3$' "$TW"
  echo 0 > "$W/alert.rc"
  beat "$FOREIGN"
  [ "$(alert_calls)" = 2 ]
  grep -q '^alert=sent ' "$TW"
  beat "$FOREIGN"
  [ "$(alert_calls)" = 2 ]
  # cap: with 2 allowed failures the hook is not called a third time
  rm -f "$TW" "$ALERT_LOG"
  printf 'ALERT_MAX_ATTEMPTS=2\n' >> "$W/slots.env"
  echo 1 > "$W/alert.rc"
  beat "$FOREIGN"
  beat "$FOREIGN"
  beat "$FOREIGN"
  [[ "$output" == *"giving up, nobody is notified"* ]]
  beat "$FOREIGN"
  [ "$(alert_calls)" = 2 ]
}

@test "a hook that hangs is killed after ALERT_TIMEOUT_SECS and counts as a failure" {
  printf '#!/bin/bash\nsleep 30\n' > "$W/slow-hook"
  chmod 0755 "$W/slow-hook"
  printf 'ALERT_CMD=%s\nALERT_TIMEOUT_SECS=1\n' "$W/slow-hook" >> "$W/slots.env"
  beat "$FOREIGN"
  start=$(date -u +%s)
  beat "$FOREIGN"
  [ "$(( $(date -u +%s) - start ))" -lt 15 ]
  [[ "$output" == *"ALERT_CMD timed out after 1s"* ]]
  grep -q '^alert=failed ' "$TW"
}

@test "a relative or non-executable ALERT_CMD is refused as a failure (never run through a shell)" {
  printf 'ALERT_CMD=alert-hook\n' >> "$W/slots.env"
  beat "$FOREIGN"
  beat "$FOREIGN"
  [[ "$output" == *"ALERT_CMD is not an absolute path to an executable"* ]]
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
