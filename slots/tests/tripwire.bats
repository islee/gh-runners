#!/usr/bin/env bats
# shellcheck disable=SC2034  # globals consumed by the sourced script under test
# Tests for the heartbeat's foreign-runner tripwire and its alert hook (slots/heartbeat.sh
# tripwire_rows / tripwire_observe / tripwire_write / tripwire_alert*):
#   - a runner that is not fleet-shaped (non-fleet name, slot 0, > 6 digits) latches on the first
#     listing (published down, CRITICAL alert);
#   - a fleet-shaped foreign runner (wrong labels, or slot above the count) gets a WARNING once per
#     runner id, and latches when foreign runners are in two consecutive successful listings, whatever
#     their ids;
#   - the latch file records the rows; the CRITICAL alert is retried, then backs off; the message is
#     capped; ALERT_CMD and every directory above it must be root-owned (GHR_ALERT_OWNER_UID, honoured
#     only with GHR_ALERT_TEST_MODE=1, adds the test user as an accepted owner here).
# End to end through `bash heartbeat.sh` with the curl shim from helpers.bash. Offline.
# NOTE: every `[[ ]]` assertion ends in `|| false`: bats on bash 3.2 ignores a failing `[[` that is not
# the last command of a test.

load helpers

GOOD='{"id":1,"name":"ghr-light-1","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":2,"name":"ghr-light-2","status":"online","busy":false,"labels":[{"name":"ghr-light"}]},{"id":3,"name":"ghr-light-3","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}'
# fleet-shaped, above LIGHT_SLOTS=3, right labels, no state file (not retiring)
ABOVE='{"id":99,"name":"ghr-light-7","status":"online","busy":true,"labels":[{"name":"ghr-light"}]}'
# above_id ID — the same runner under another id (re-registered)
above_id() { printf '{"id":%s,"name":"ghr-light-7","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}' "$1"; }
# fleet-shaped, the pool's OWN slot name, labels that do not match the class label set
OWNBADLABEL='{"id":78,"name":"ghr-light-2","status":"online","busy":false,"labels":[{"name":"ghr-light"},{"name":"self-hosted"}]}'
NOLABEL='{"id":79,"name":"ghr-light-7","status":"offline","busy":false,"labels":[]}'
INVALID='{"id":77,"name":"intruder","status":"online","busy":false,"labels":[{"name":"ghr-light"}]}'

# teardown — remove the one file a test creates outside its own temp dir (a link in /tmp).
teardown() { if [ -n "${link:-}" ]; then rm -f "$link"; fi; }

setup() {
  slots_setup
  export GHR_STATE_DIR="$W/state" GHR_HB_ROOT="$W/hbroot"
  # the test files are owned by the test user, which stands in for root in alert_cmd_ok
  # realpath of the test dir: alert_cmd_ok reports and runs resolved paths (/var -> /private/var)
  W_REAL=$(cd "$W" && pwd -P)
  GHR_ALERT_OWNER_UID=$(id -u)
  export GHR_ALERT_OWNER_UID GHR_ALERT_TEST_MODE=1
  chmod go-w "$W"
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
calls() { if [ -e "$ALERT_LOG" ]; then grep -c "^CALL ${1:-}" "$ALERT_LOG" || true; else echo 0; fi; }
ISO='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z'

@test "fleet-shaped (above the count), one sighting: one WARNING (unconfirmed), no latch, state stays ok" {
  with_hook
  beat "$ABOVE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE foreign runner (fleet) id=99 name=ghr-light-7"* ]] || false
  [[ "$output" == *"tripwire warning sent via ALERT_CMD"* ]] || false
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(calls warning)" = 1 ]
  [ "$(calls critical)" = 0 ]
  grep -q 'WARNING (unconfirmed, seen once)' "$ALERT_LOG"
  grep -q $'^99\tghr-light-7\tonline\ttrue\tghr-light\tfleet$' "$ALERT_LOG"
  grep -qx 99 "$GHR_HB_ROOT/hb/tripwire_warned"
}

@test "fleet-shaped, two consecutive listings: warning, then latch + CRITICAL; rows recorded; no repeat alerts" {
  with_hook
  beat "$ABOVE"
  beat "$ABOVE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE latch: foreign runners in two consecutive listings"* ]] || false
  [ "$(published)" = down ]
  grep -Eq "^row	99	ghr-light-7	online	true	ghr-light	kind=fleet	first_seen=$ISO	recorded=$ISO\$" "$TW"
  grep -Eq "^latched_at=$ISO\$" "$TW"
  grep -Eq '^alert=sent .* at=[0-9]+$' "$TW"
  [ "$(calls warning)" = 1 ]
  [ "$(calls critical)" = 1 ]
  grep -q '^CRITICAL: .*tripwire LATCHED at ' "$ALERT_LOG"
  beat "$ABOVE"
  beat "$ABOVE"
  [ "$(published)" = down ]
  [ "$(calls)" = 2 ]
  [ "$(grep -c $'^row\t99\t' "$TW")" -eq 1 ]
}

@test "a runner with a NEW id on every heartbeat latches on the 2nd listing; both rows recorded" {
  with_hook
  beat "$(above_id 501)"
  [ ! -e "$TW" ]
  beat "$(above_id 502)"
  [ "$(published)" = down ]
  grep -q $'^row\t501\tghr-light-7\t' "$TW"
  grep -q $'^row\t502\tghr-light-7\t' "$TW"
  [ "$(calls warning)" = 1 ]
  [ "$(calls critical)" = 1 ]
}

@test "listed only on alternate heartbeats: never latches, but warns for every new id (and once per id)" {
  with_hook
  beat "$(above_id 601)"; beat ""
  beat "$(above_id 602)"; beat ""
  beat "$(above_id 603)"; beat ""
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(calls warning)" = 3 ]
  # the same id alternating: warned once only
  beat "$(above_id 603)"; beat ""
  beat "$(above_id 603)"
  [ "$(calls warning)" = 3 ]
}

@test "the pool's OWN slot name with mismatching labels: warning first, latch on the 2nd consecutive listing" {
  with_hook
  beat "$OWNBADLABEL"
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(calls warning)" = 1 ]
  grep -q $'^78\tghr-light-2\tonline\tfalse\tghr-light,self-hosted\tfleet$' "$ALERT_LOG"
  beat "$OWNBADLABEL"
  [ "$(published)" = down ]
  grep -q $'^row\t78\tghr-light-2\tonline\tfalse\tghr-light,self-hosted\tkind=fleet' "$TW"
  [ "$(calls critical)" = 1 ]
}

@test "a fleet name with NO labels: warning, then latch; the empty labels field is kept in the row" {
  with_hook
  beat "$NOLABEL"
  [ ! -e "$TW" ]
  beat "$NOLABEL"
  [ "$(published)" = down ]
  grep -q $'^row\t79\tghr-light-7\toffline\tfalse\t\tkind=fleet\tfirst_seen=' "$TW"
}

@test "not fleet-shaped (non-fleet name, slot 0, > 6 digits): latches on the FIRST listing, CRITICAL only" {
  with_hook
  beat "$INVALID"
  [ "$status" -eq 0 ]
  [[ "$output" == *"TRIPWIRE latch: a runner that is not fleet-shaped"* ]] || false
  [ "$(published)" = down ]
  grep -Eq "^row	77	intruder	online	false	ghr-light	kind=immediate	first_seen=$ISO	recorded=$ISO\$" "$TW"
  [ "$(calls warning)" = 0 ]
  [ "$(calls critical)" = 1 ]
  for name in ghr-light-0 ghr-light-1234567; do
    rm -f "$TW"
    beat "{\"id\":80,\"name\":\"$name\",\"status\":\"online\",\"busy\":false,\"labels\":[{\"name\":\"ghr-light\"}]}"
    grep -q $'^row\t80\t'"$name"$'\t.*kind=immediate' "$TW"
  done
}

@test "fleet-shaped: one sighting then clean -> no latch; sighting, clean, sighting -> no latch" {
  with_hook
  beat "$ABOVE"
  beat ""
  [ ! -e "$TW" ]
  [ ! -s "$GHR_HB_ROOT/hb/tripwire_seen" ]
  [ "$(published)" = ok ]
  beat "$ABOVE"
  [ ! -e "$TW" ]
  [ "$(published)" = ok ]
  [ "$(calls warning)" = 1 ]
}

@test "a failed runner listing between two sightings neither clears nor confirms: the next sighting latches" {
  beat "$ABOVE"
  route GET /orgs/test-org/actions/runners 500 '{}'
  run bash "$SLOTS_DIR/heartbeat.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$TW" ]
  grep -q $'^99\t' "$GHR_HB_ROOT/hb/tripwire_seen"
  beat "$(above_id 100)"
  [ -e "$TW" ]
}

@test "alert hook unset: warnings and the latch are logged as ERRORs, the latch is still recorded" {
  beat "$ABOVE"
  [[ "$output" == *"ERROR tripwire warning not sent: ALERT_CMD is unset"* ]] || false
  beat "$INVALID"
  grep -q $'^row\t77\tintruder' "$TW"
  [ "$(published)" = down ]
  [[ "$output" == *"ERROR tripwire latched but ALERT_CMD is unset: nobody is notified"* ]] || false
  grep -q '^alert=unset ' "$TW"
  beat "$INVALID"
  [ "$(grep -c '^alert=unset' "$TW")" -eq 1 ]
  # configuring the hook later delivers the CRITICAL alert for the standing latch, once
  with_hook
  beat "$INVALID"
  beat "$INVALID"
  [ "$(calls critical)" = 1 ]
  grep -q '^alert=sent ' "$TW"
}

@test "a failed WARNING is retried next heartbeat while the runner is listed; then not repeated" {
  with_hook
  echo 5 > "$W/alert.rc"
  beat "$ABOVE"
  [[ "$output" == *"ERROR tripwire warning failed (rc=5)"* ]] || false
  [ ! -e "$GHR_HB_ROOT/hb/tripwire_warned" ]
  echo 0 > "$W/alert.rc"
  beat ""
  beat "$ABOVE"
  [ "$(calls warning)" = 2 ]
  grep -qx 99 "$GHR_HB_ROOT/hb/tripwire_warned"
}

@test "CRITICAL retry: every heartbeat until ALERT_MAX_ATTEMPTS, then backoff (ALERT_RETRY_SECS) with an ERROR naming the latch" {
  with_hook
  printf 'ALERT_MAX_ATTEMPTS=2\n' >> "$W/slots.env"
  echo 3 > "$W/alert.rc"
  beat "$INVALID"
  [[ "$output" == *"ERROR tripwire alert failed (rc=3, attempt 1/2); retried next heartbeat"* ]] || false
  grep -Eq '^alert=failed .* rc=3 at=[0-9]+$' "$TW"
  beat "$INVALID"
  [[ "$output" == *"limit 2 reached); tripwire LATCHED since"*"retrying every 3600s"* ]] || false
  [ "$(calls critical)" = 2 ]
  # backoff: the org is clean again, the latch stays, no call, and the ERROR names the latch
  beat ""
  [ -e "$TW" ]
  [ "$(published)" = down ]
  [ "$(calls critical)" = 2 ]
  [[ "$output" =~ ERROR\ tripwire\ LATCHED\ since\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ \(.*/tripwire\):\ alert\ failed\ 2\ times,\ nobody\ is\ notified\;\ next\ attempt\ after ]] || false
  # an hour later the hook is tried again and, succeeding, ends the retries
  sed -i.bak -E 's/ at=[0-9]+$/ at=1000/' "$TW"
  echo 0 > "$W/alert.rc"
  beat ""
  [ "$(calls critical)" = 3 ]
  grep -q '^alert=sent ' "$TW"
  beat ""
  [ "$(calls critical)" = 3 ]
}

@test "the alert message is capped: the first 10 rows plus a count line" {
  with_hook
  local many="" i
  for i in $(seq 1 15); do many="$many${many:+,}{\"id\":$((900 + i)),\"name\":\"x$i\",\"status\":\"online\",\"busy\":false,\"labels\":[]}"; done
  beat "$many"
  [ "$(published)" = down ]
  [ "$(grep -c '^row' "$TW")" -eq 15 ]
  [ "$(sed -n '/^CALL critical/,/^END/p' "$ALERT_LOG" | grep -c '^row')" -eq 10 ]
  grep -q '^(15 runners in total; the first 10 are shown)$' "$ALERT_LOG"
}

@test "a hook that hangs is killed after ALERT_TIMEOUT_SECS (capped at 30) and counts as a failure" {
  printf '#!/bin/bash\nsleep 60\n' > "$W/slow-hook"
  chmod 0755 "$W/slow-hook"
  printf 'ALERT_CMD=%s\nALERT_TIMEOUT_SECS=1\n' "$W/slow-hook" >> "$W/slots.env"
  start=$(date -u +%s)
  beat "$INVALID"
  [ "$(( $(date -u +%s) - start ))" -lt 15 ]
  [[ "$output" == *"ALERT_CMD timed out after 1s"* ]] || false
  grep -q '^alert=failed .* rc=124 ' "$TW"
  source "$SLOTS_DIR/heartbeat.sh"
  [ "$(int_or 999 1 30 10)" = 30 ]
  [ "$(int_or 0 1 30 10)" = 1 ]
  [ "$(int_or 5s 1 30 10)" = 10 ]
  [ "$(int_or '' 1 1000 10)" = 10 ]
}

@test "ALERT_CMD is refused unless absolute, root-owned and not group/other-writable (file and directory)" {
  printf 'ALERT_CMD=alert-hook\n' >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"* ]] || false
  grep -q '^alert=failed .* rc=126 ' "$TW"
  [ "$(calls)" = 0 ]
  # group-writable hook
  rm -f "$TW"; with_hook; chmod 0775 "$W/alert-hook"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"(offending: $W_REAL/alert-hook)"* ]] || false
  [ "$(calls)" = 0 ]
  # other-writable directory
  rm -f "$TW"; chmod 0755 "$W/alert-hook"; chmod 0757 "$W"
  beat "$INVALID"
  [[ "$output" == *"(offending: $W_REAL)"* ]] || false
  [ "$(calls)" = 0 ]
  # not owned by the required uid
  rm -f "$TW"; chmod 0755 "$W"
  GHR_ALERT_OWNER_UID=$(( $(id -u) + 1 ))
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"* ]] || false
  [ "$(calls)" = 0 ]
  # positive control: same hook, right owner
  rm -f "$TW"; GHR_ALERT_OWNER_UID=$(id -u)
  beat "$INVALID"
  [ "$(calls critical)" = 1 ]
}

@test "each alert row is cut to 250 characters (a runner with very long labels), the count line is kept" {
  with_hook
  local long many="" i
  long=$(printf 'l%.0s' $(seq 1 1200))
  beat "{\"id\":99,\"name\":\"ghr-light-7\",\"status\":\"online\",\"busy\":false,\"labels\":[{\"name\":\"$long\"}]}"
  [ "$(calls warning)" = 1 ]
  row=$(grep $'^99\tghr-light-7\t' "$ALERT_LOG")
  [ "${#row}" -eq 250 ]
  # 15 such runners at once: 10 rows of at most 250 characters, plus the count line
  for i in $(seq 1 15); do many="$many${many:+,}{\"id\":$((900 + i)),\"name\":\"x$i\",\"status\":\"online\",\"busy\":false,\"labels\":[{\"name\":\"$long\"}]}"; done
  beat "$many"
  body=$(sed -n '/^CALL critical/,/^END/p' "$ALERT_LOG" | grep '^row')
  [ "$(printf '%s\n' "$body" | grep -c .)" -eq 10 ]
  [ "$(printf '%s\n' "$body" | awk '{ if (length($0) > m) m = length($0) } END { print m }')" -eq 250 ]
  # 16: the 15 plus the fleet-shaped runner of the previous listing, recorded with the latch
  grep -q '^(16 runners in total; the first 10 are shown)$' "$ALERT_LOG"
}

@test "ALERT_CMD: every ancestor directory is checked, and the RESOLVED path is what runs" {
  mkdir -p "$W/a/b" "$W/links"
  printf '#!/bin/bash\necho "RAN $0 $1" >> %q\ncat > /dev/null\n' "$ALERT_LOG" > "$W/a/b/hook"
  chmod 0755 "$W/a/b/hook"
  ln -s "$W/a/b/hook" "$W/links/hook"
  printf 'ALERT_CMD=%s\n' "$W/links/hook" >> "$W/slots.env"
  beat "$INVALID"
  grep -qx "RAN $W_REAL/a/b/hook critical" "$ALERT_LOG"
  # a writable grandparent of the target is refused
  rm -f "$TW" "$ALERT_LOG"; chmod 0757 "$W/a"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"(offending: $W_REAL/a)"* ]] || false
  [ ! -e "$ALERT_LOG" ]
  # reached through a symlinked DIRECTORY, the writable grandparent is not on the configured path:
  # only the check of the resolved path's ancestors sees it
  rm -f "$TW"; ln -s "$W/a/b" "$W/links/dir"
  printf 'ALERT_CMD=%s\n' "$W/links/dir/hook" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"(offending: $W_REAL/a)"* ]] || false
  [ ! -e "$ALERT_LOG" ]
  chmod 0755 "$W/a"
}

@test "ALERT_CMD: a symlink in a writable directory is refused even when its target is trusted" {
  mkdir -p "$W/a/b" "$W/wdir"
  printf '#!/bin/bash\necho "RAN $0 $1" >> %q\ncat > /dev/null\n' "$ALERT_LOG" > "$W/a/b/hook"
  chmod 0755 "$W/a/b/hook"
  chmod 0757 "$W/wdir"
  ln -s "$W/a/b/hook" "$W/wdir/hook"
  printf 'ALERT_CMD=%s\n' "$W/wdir/hook" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"(offending: $W_REAL/wdir)"* ]] || false
  [ ! -e "$ALERT_LOG" ]
  # an intermediate hop in a writable directory is refused too
  rm -f "$TW"; mkdir -p "$W/safe"
  ln -s "$W/wdir/hook" "$W/safe/hook"
  printf 'ALERT_CMD=%s\n' "$W/safe/hook" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"(offending: $W_REAL/wdir)"* ]] || false
  [ ! -e "$ALERT_LOG" ]
  # positive control: the same target linked from a trusted directory runs
  rm -f "$TW"; ln -s "$W/a/b/hook" "$W/safe/hook2"
  printf 'ALERT_CMD=%s\n' "$W/safe/hook2" >> "$W/slots.env"
  beat "$INVALID"
  grep -qx "RAN $W_REAL/a/b/hook critical" "$ALERT_LOG"
  # a link in a writable directory to a trusted root-owned executable (/bin/sh) is refused
  rm -f "$TW" "$ALERT_LOG"; ln -s /bin/sh "$W/wdir/sh"
  printf 'ALERT_CMD=%s\n' "$W/wdir/sh" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"(offending: $W_REAL/wdir)"* ]] || false
  grep -q '^alert=failed .* rc=126 ' "$TW"
  # a symlinked DIRECTORY component inside a writable directory is refused
  rm -f "$TW"; ln -s "$W/a/b" "$W/wdir/dir"
  printf 'ALERT_CMD=%s\n' "$W/wdir/dir/hook" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"(offending: $W_REAL/wdir)"* ]] || false
  # ... also when reached through a trusted directory link: safe/dir2 -> wdir/dir -> a/b
  rm -f "$TW"; ln -s "$W/wdir/dir" "$W/safe/dir2"
  printf 'ALERT_CMD=%s\n' "$W/safe/dir2/hook" >> "$W/slots.env"
  beat "$INVALID"
  [[ "$output" == *"(offending: $W_REAL/wdir)"* ]] || false
  [ ! -e "$ALERT_LOG" ]
  chmod 0755 "$W/wdir"
}

@test "ALERT_CMD: a sticky directory (/tmp) on the path is refused outside test mode" {
  # /tmp/../../usr/bin/true walks through /tmp (sticky, other-writable) to a root-owned no-op
  printf 'ALERT_CMD=%s\n' "/tmp/../../usr/bin/true" >> "$W/slots.env"
  unset GHR_ALERT_TEST_MODE GHR_ALERT_OWNER_UID
  beat "$INVALID"
  [[ "$output" == *"ERROR ALERT_CMD refused"*"tmp)"* ]] || false
  grep -q '^alert=failed .* rc=126 ' "$TW"
  # positive control: in test mode the sticky exception lets the same path through
  rm -f "$TW"; export GHR_ALERT_TEST_MODE=1
  beat "$INVALID"
  grep -q '^alert=sent ' "$TW"
}

@test "ALERT_CMD: a link that is not owned by an accepted owner is refused, even in a sticky dir in test mode" {
  link=$(mktemp -u /tmp/ghr-tw-link.XXXXXX)
  ln -s /usr/bin/true "$link"
  printf 'ALERT_CMD=%s\n' "$link" >> "$W/slots.env"
  # the link belongs to the test user; make that user foreign
  GHR_ALERT_OWNER_UID=$(( $(id -u) + 1 ))
  beat "$INVALID"
  linkname=${link##*/}
  [[ "$output" == *"ERROR ALERT_CMD refused"*"tmp/$linkname)"* ]] || false
  grep -q '^alert=failed .* rc=126 ' "$TW"
  # positive control: the same link with its owner accepted is followed
  rm -f "$TW"; GHR_ALERT_OWNER_UID=$(id -u)
  beat "$INVALID"
  rm -f "$link"
  grep -q '^alert=sent ' "$TW"
}

@test "GHR_ALERT_OWNER_UID without GHR_ALERT_TEST_MODE=1 is ignored with a WARN (the hook must then be root-owned)" {
  with_hook
  unset GHR_ALERT_TEST_MODE
  beat "$INVALID"
  [[ "$output" == *"WARN GHR_ALERT_OWNER_UID is set without GHR_ALERT_TEST_MODE=1: ignored"* ]] || false
  [[ "$output" == *"ERROR ALERT_CMD refused"* ]] || false
  [ "$(calls)" = 0 ]
}

@test "a warning while ALERT_CMD is unset is not recorded as sent: a hook configured later still warns" {
  beat "$ABOVE"
  [[ "$output" == *"ERROR tripwire warning not sent: ALERT_CMD is unset"* ]] || false
  refute grep -qx 99 "$GHR_HB_ROOT/hb/tripwire_warned"
  beat ""
  with_hook
  beat "$ABOVE"
  [ "$(calls warning)" = 1 ]
  grep -qx 99 "$GHR_HB_ROOT/hb/tripwire_warned"
}

@test "names and labels outside printable ASCII become '?' before they reach the tripwire or the hook" {
  source "$SLOTS_DIR/lib/gh-app.sh"
  out=$(printf '%s' '{"runners":[{"id":5,"name":"ghr-light-1\u001b[31m\u00e9","status":"online","busy":false,"labels":[{"name":"x\u0007y"}]}]}' | gh_runners_tsv_from_json)
  [ "$out" = $'5\tghr-light-1?[31m?\tonline\tfalse\tx?y' ]
}

@test "a tripwire_seen file that cannot be written is an ERROR (the consecutive count would be lost)" {
  mkdir -p "$GHR_HB_ROOT/hb"
  chmod 0500 "$GHR_HB_ROOT/hb"
  beat "$ABOVE"
  chmod 0700 "$GHR_HB_ROOT/hb"
  [[ "$output" == *"ERROR cannot write $GHR_HB_ROOT/hb/tripwire_seen: the tripwire cannot count consecutive listings"* ]] || false
}

@test "a latch file from before this change (no alert line) still forces down and alerts once" {
  with_hook
  echo latched > "$TW"
  beat ""
  [ "$(published)" = down ]
  [ "$(calls critical)" = 1 ]
  [ "$(head -1 "$TW")" = latched ]
}
