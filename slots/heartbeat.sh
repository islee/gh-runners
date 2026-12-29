#!/bin/bash
# heartbeat.sh — publish the fleet's health as a repo variable, run the foreign-runner tripwire and alert on it.
#
# Context: LaunchDaemon dev.ghr.heartbeat, user _ghrstate, every 60 s. Reads the slot state files
# written by slot-loop.sh (read-only), asks GitHub which runners exist, computes one of
#   down      anything else (missing/stale slot file, stuck slot, tripwire, no slots configured)
#   ok        every slot fresh and none stuck, and no class saturated
#   ok@<epoch>/sat=<c1>,<c2>
#             as ok, but the listed classes (ios|light|supabase, sorted) are SATURATED: every configured
#             slot of that class has been busy for >= SATURATED_SECS, so a job for it would queue.
#             A router that reads the variable may send jobs for a listed class elsewhere.
#   saturated every configured class saturated (kept plain for back-compat consumers)
# and writes the value to the repo variable SELF_HOSTED_STATE of each CONSUMER_REPOS repo (PATCH,
# then POST on 404): "<down|ok|saturated>@<epoch>" or "ok@<epoch>/sat=<classes>". This repo ships no
# consumer of it: an optional routing step in the consumer repos may read it (fresh `ok` -> pool label,
# otherwise a hosted runner). Jobs pinned to a pool label ignore it and simply queue while the pool is down.
# WHY per class: with both supabase slots busy and light slots idle, a fleet-wide "all busy" rule
# never fired and a router kept sending supabase jobs to the pool, where they queued.
#
# WHY repo-level variables: org variables don't reach private repos on GitHub Free.
# WHY "stuck" uses GitHub runner status, not the job queue: the published state must not depend on
# the queue. A slot sitting in idle-prep/registered/backoff for > STUCK_SECS whose runner is not
# `online` on GitHub is wedged either way, and that is observable. (ios slots use IOS_STUCK_SECS (600):
# a macOS VM needs 1-2 min to boot before its runner is online, plus the 60 s heartbeat marks. The ios states dormant,
# waiting-capacity and yielded are healthy.)
# ios demand probe: the ONE place that reads the job queue. With IOS_DEMAND_REPOS set (and
# IOS_SLOTS=1) each run looks at the queued + in_progress + pending runs (triggered by one of
# IOS_DEMAND_EVENTS, default workflow_dispatch) of those repos for a queued job whose
# labels equal IOS_LABELS and writes `<epoch> <count>` to $GHR_DEMAND_DIR/ios (removed when none).
# The ios slot loop (slot-loop.sh) wakes on that file; it never feeds the published state. Needs the
# State App's repo permission "Actions: read". An API failure leaves the file untouched (it ages
# out after DEMAND_FRESH_SECS in the slot loop) and is only logged.
# Tripwire: an org runner with a foreign name, a slot number beyond the configured count, or labels
# differing from the class label is logged as TRIPWIRE. A runner that is not fleet-shaped latches
# $GHR_HB_ROOT/tripwire at once; a fleet-shaped one sends a WARNING through ALERT_CMD (once per runner
# id) and latches when foreign runners are in two consecutive successful listings (tripwire_observe;
# rows and times are recorded in the file). While latched the published state is `down` (operator
# deletes the file) and a CRITICAL alert is retried until delivered (tripwire_alert): with jobs pinned
# to pool labels nothing acts on `down`, so the alerts are the only signal.
# NOTE: `ok` does not look at the job queue (only the ios demand probe does), and nothing here alerts
# on a job queued behind a healthy-looking pool or on a dead host/heartbeat (see slots/README.md).
# Saturation inputs: a supabase slot in `yielded` (giving its memory to the ios VM) counts as busy,
# and so does an ios slot in `waiting-capacity`.
# Remote slots (REMOTE_SLOTS="supabase-5"): slots served by ANOTHER host (the optional Proxmox node,
# slots/launch-pve.sh) have no state file here. They are best-effort extra capacity: the tripwire
# accepts their runner names, saturation counts each as one more slot of its class (busy when its
# runner is busy OR absent/offline, since an unreachable slot gives no capacity), and they can
# NEVER make the state `down`.
#
# Dependencies: lib/gh-app.sh. Uses the STATE App (never the runner App).

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=slots/lib/gh-app.sh
. "$HERE/lib/gh-app.sh"

GHR_STATE_DIR="${GHR_STATE_DIR:-/var/db/ghr/slots}"
GHR_HB_ROOT="${GHR_HB_ROOT:-/var/db/ghr}"
STALE_SECS="${STALE_SECS:-120}"
# Stuck = no online runner on two consecutive heartbeats (60 s apart, > 45 s): a wedged slot goes down
# about 2 min after GitHub marks it offline; a finishing job (runner gone for 2-5 s) is never seen twice.
STUCK_SECS="${STUCK_SECS:-45}"
# Tolerated clock skew between a slot file and this process.
FUTURE_SECS="${FUTURE_SECS:-5}"
SATURATED_SECS="${SATURATED_SECS:-60}"
GHR_DEMAND_DIR="${GHR_DEMAND_DIR:-/var/db/ghr/demand}"
# Grace for a slot above the configured count whose loop is still releasing its runner (see retiring).
RETIRE_SECS="${RETIRE_SECS:-180}"
STATE_VAR_NAME="${STATE_VAR_NAME:-SELF_HOSTED_STATE}"

# Slot files are our own fixed-format single-line JSON, so sed is enough (no python per slot).
state_field_num() { sed -n "s/.*\"$2\":\([0-9][0-9]*\).*/\1/p" "$1" | head -1; }
state_field_str() { sed -n "s/.*\"$2\":\"\([a-z-]*\)\".*/\1/p" "$1" | head -1; }

# inc VAR — bump a counter variable by name (bash 3.2: no namerefs).
inc() { printf -v "$1" '%s' "$(( ${!1:-0} + 1 ))"; }

# remote_nums CLASS LOCAL_COUNT [quiet] — print the valid remote slot numbers of CLASS, one per
# line. REMOTE_SLOTS entries must look like <light|supabase>-<n>; invalid ones and ones colliding
# with a local slot (n <= LOCAL_COUNT, which has a state file and stuck detection) are ignored and
# logged (unless quiet, so the tripwire pass does not log everything twice).
remote_nums() {
  local class=$1 local_count=$2 quiet=${3:-} rs=${REMOTE_SLOTS:-} ent n seen=" "
  for ent in ${rs//,/ }; do
    if ! [[ "$ent" =~ ^(light|supabase)-[1-9][0-9]{0,5}$ ]]; then
      [ -n "$quiet" ] || ghr_log "WARN REMOTE_SLOTS: ignoring invalid entry '$ent'"
      continue
    fi
    [ "${ent%-*}" = "$class" ] || continue
    n=${ent##*-}
    if [ "$n" -le "$local_count" ]; then
      [ -n "$quiet" ] || ghr_log "WARN REMOTE_SLOTS: $ent collides with a local slot, ignoring"
      continue
    fi
    # a repeated entry must not count twice
    case "$seen" in *" $n "*) continue ;; esac
    seen="$seen$n "
    printf '%s\n' "$n"
  done
}

# compute_state STATE_DIR NOW RUNNERS_TSV HB_DIR — print the state WITHOUT the timestamp:
#   down | ok | ok/sat=<classes> | saturated
# Slot counts come from LIGHT_SLOTS / SUPABASE_SLOTS / IOS_SLOTS (0|1). HB_DIR keeps all_busy_since_<class> between
# runs so "busy for >= 60 s" survives the 60 s process lifetime; the file is removed as soon as any
# slot of that class is not busy.
compute_state() {
  local dir=$1 now=$2 runners=$3 hb=$4
  local class count n f ts since st name status busy total=0 first mark stuck_secs
  local busy_ios=0 total_ios=0 busy_light=0 total_light=0 busy_supabase=0 total_supabase=0
  mkdir -p "$hb" 2> /dev/null
  for class in light supabase ios; do
    case $class in
      light) count=${LIGHT_SLOTS:-0} ;;
      supabase) count=${SUPABASE_SLOTS:-0} ;;
      ios) count=${IOS_SLOTS:-0}; [ "$count" -le 1 ] || count=1 ;;
    esac
    n=1
    while [ "$n" -le "$count" ]; do
      total=$((total + 1))
      f="$dir/$class-$n.json"
      [ -r "$f" ] || { echo down; return 0; }
      ts=$(state_field_num "$f" ts)
      since=$(state_field_num "$f" since)
      st=$(state_field_str "$f" state)
      [ -n "$ts" ] && [ -n "$since" ] && [ -n "$st" ] || { echo down; return 0; }
      [ "$((now - ts))" -le "$STALE_SECS" ] || { echo down; return 0; }
      # A timestamp from the future (clock jump, or a forged/garbled file) must not look fresh.
      [ "$((ts - now))" -le "$FUTURE_SECS" ] && [ "$((since - now))" -le "$FUTURE_SECS" ] || { echo down; return 0; }
      name="ghr-$class-$n"
      # NOTE: no awk `exit` (would SIGPIPE a producer under pipefail); first match wins via flag.
      status=$(awk -F'\t' -v nm="$name" '$2 == nm && !f { print $3; f = 1 }' "$runners")
      busy=$(awk -F'\t' -v nm="$name" '$2 == nm && !f { print $4; f = 1 }' "$runners")
      # Stuck = a slot that wants a runner (idle-prep/registered/backoff) whose runner is not online on
      # TWO consecutive heartbeats. Timed from the first heartbeat that OBSERVED it, kept in $hb.
      # WHY not from `since`: during a job the state stays `registered` with the mint time as `since`;
      # when the job ends GitHub deletes the single-use runner seconds before the loop writes its next
      # state, so `since`-based timing called a just-finished slot stuck (live false `down`, 2026-10-16).
      mark="$hb/notonline_$class-$n"
      stuck_secs=$STUCK_SECS
      [ "$class" != ios ] || stuck_secs=${IOS_STUCK_SECS:-600}
      # `releasing` = the runner was deleted and the slot waits for its launch (and VM) to exit, which
      # can take a boot time; only a launch stuck for IOS_STUCK_SECS is a wedge.
      [ "$st" != releasing ] || stuck_secs=${IOS_STUCK_SECS:-600}
      case "$st" in
        idle-prep | registered | backoff | releasing)
          if [ "$status" = "online" ]; then
            rm -f "$mark"
          else
            first=$(cat "$mark" 2> /dev/null || true)
            if ! [[ "$first" =~ ^[0-9]+$ ]] || [ "$first" -gt "$now" ]; then first=$now; echo "$now" > "$mark"; fi
            if [ "$((now - first))" -gt "$stuck_secs" ]; then echo down; return 0; fi
          fi
          ;;
        *) rm -f "$mark" ;;
      esac
      # A slot that has handed its capacity to (or is waiting for) the ios VM serves nobody for now:
      # busy for saturation, whatever its runner says.
      case "$class:$st" in supabase:yielded | supabase:releasing | ios:waiting-capacity | ios:releasing) busy=true ;; esac
      inc "total_$class"
      [ "$busy" != "true" ] || inc "busy_$class"
      n=$((n + 1))
    done
  done
  [ "$total" -gt 0 ] || { echo down; return 0; }
  # Remote slots (see header): extra capacity only, never `down`. Idle = online and not busy;
  # absent/offline counts as busy so an unreachable remote host cannot hold back spilling.
  local rn rstatus rbusy
  for class in light supabase; do
    case $class in light) count=${LIGHT_SLOTS:-0} ;; supabase) count=${SUPABASE_SLOTS:-0} ;; esac
    for rn in $(remote_nums "$class" "$count"); do
      rstatus=$(awk -F'\t' -v nm="ghr-$class-$rn" '$2 == nm && !f { print $3; f = 1 }' "$runners")
      rbusy=$(awk -F'\t' -v nm="ghr-$class-$rn" '$2 == nm && !f { print $4; f = 1 }' "$runners")
      inc "total_$class"
      if [ "$rstatus" != online ] || [ "$rbusy" = "true" ]; then inc "busy_$class"; fi
    done
  done
  # Per-class saturation: every configured slot of the class busy, continuously, for >= SATURATED_SECS.
  # NOTE: class order is alphabetical on purpose -- it is the order of the published sat= list.
  local sat="" configured=0 nsat=0 tc bc
  for class in ios light supabase; do
    case $class in
      ios) tc=$total_ios; bc=$busy_ios ;;
      light) tc=$total_light; bc=$busy_light ;;
      supabase) tc=$total_supabase; bc=$busy_supabase ;;
    esac
    [ "$tc" -gt 0 ] || continue
    configured=$((configured + 1))
    mark="$hb/all_busy_since_$class"
    if [ "$bc" -eq "$tc" ]; then
      first=$(cat "$mark" 2> /dev/null || true)
      if ! [[ "$first" =~ ^[0-9]+$ ]] || [ "$first" -gt "$now" ]; then first=$now; echo "$now" > "$mark"; fi
      if [ "$((now - first))" -ge "$SATURATED_SECS" ]; then sat="${sat:+$sat,}$class"; nsat=$((nsat + 1)); fi
    else
      rm -f "$mark"
    fi
  done
  if [ "$nsat" -eq 0 ]; then echo ok
  elif [ "$nsat" -eq "$configured" ]; then echo saturated
  else echo "ok/sat=$sat"
  fi
}

# norm_labels STRING — comma/space separated labels -> lowercase, sorted, unique, comma-joined.
norm_labels() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr ', ' '\n\n' | grep -v '^$' | sort -u | paste -sd, -
}

# expected_labels CLASS — the label set a runner of CLASS must carry, normalised.
expected_labels() {
  case "$1" in
    light) norm_labels "${LIGHT_LABELS:-ghr-light}" ;;
    supabase) norm_labels "${SUPABASE_LABELS:-ghr-supabase}" ;;
    ios) norm_labels "${IOS_LABELS:-ghr-ios}" ;;
  esac
}

# retiring CLASS N NOW — 0 when slot CLASS-N above the configured count is still draining: its own
# slot loop wrote a fresh, non-future state file within RETIRE_SECS.
# WHY: lowering LIGHT_SLOTS/SUPABASE_SLOTS takes effect at the next heartbeat, but a removed slot's
# loop needs up to one tick to release its idle runner (or a whole job to finish a busy one). Without
# this the heartbeat latched its own just-removed runners as foreign (ghr-light-5/6, 2026-10-21).
# NOTE: the state dir is written only by the controller account, so a runner registered from outside
# the mini cannot claim a slot this way; once the loop stops writing, the grace runs out.
retiring() {
  local f="$GHR_STATE_DIR/$1-$2.json" ts
  [ -r "$f" ] || return 1
  ts=$(state_field_num "$f" ts)
  [ -n "$ts" ] && [ "$(($3 - ts))" -le "$RETIRE_SECS" ] && [ "$((ts - $3))" -le "$FUTURE_SECS" ]
}

# tripwire_rows [NOW] < tsv — print the runner rows of runners that do not belong to this fleet, as
# `id name status busy labels kind` (tab separated), kind = how the latch treats it:
#   immediate  not fleet-shaped: name not matching ghr-(light|supabase|ios)-<n>, or <n> of 0 or
#              > 6 digits
#   fleet      fleet-shaped (valid fleet name and slot number) but foreign: custom labels different
#              from the configured label set for its class, or <n> above the configured slot count
#              (LIGHT_SLOTS / SUPABASE_SLOTS / IOS_SLOTS, ios capped at 1) while not listed in
#              REMOTE_SLOTS (a slot served by another host) and not retiring (see retiring)
# WHY: a foreign or copied runner in the org can steal jobs meant for the pool. Only a fleet-shaped
# runner can be the pool's own runner caught mid-change (the false positive the latch must not repeat).
tripwire_rows() {
  local now=${1:-$(date -u +%s)} line id name labels row class num count want
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=$(tsv_field "$line" 1); name=$(tsv_field "$line" 2); labels=$(tsv_field "$line" 5)
    [ -n "$id$name" ] || continue
    row=$(printf '%s\t%s\t%s\t%s\t%s' "$id" "$name" "$(tsv_field "$line" 3)" "$(tsv_field "$line" 4)" "$labels")
    ghr_valid_runner_name "$name" || { printf '%s\timmediate\n' "$row"; continue; }
    class=${name#ghr-}; class=${class%%-*}
    num=${name##*-}
    # >6 digits cannot be a real slot number (and would overflow shell arithmetic)
    if [ "${#num}" -gt 6 ] || [ "$((10#$num))" -lt 1 ]; then
      printf '%s\timmediate\n' "$row"; continue
    fi
    case $class in
      light) count=${LIGHT_SLOTS:-0} ;;
      supabase) count=${SUPABASE_SLOTS:-0} ;;
      ios) count=${IOS_SLOTS:-0}; [ "$count" -le 1 ] || count=1 ;;
      *) count=0 ;;
    esac
    want=$(expected_labels "$class")
    [ "$labels" = "$want" ] || { printf '%s\tfleet\n' "$row"; continue; }
    if [ "$((10#$num))" -gt "$count" ]; then
      # beyond the local count: accepted only as a listed REMOTE_SLOTS entry (another host's slot)
      # or as one of this host's own slots still retiring after a scale-down
      case " $(remote_nums "$class" "$count" quiet | tr '\n' ' ')" in
        *" $((10#$num)) "*) continue ;;
      esac
      retiring "$class" "$((10#$num))" "$now" || printf '%s\tfleet\n' "$row"
    fi
  done
}

# tripwire_names [NOW] < tsv — the names of the rows tripwire_rows prints, one per line.
tripwire_names() { tripwire_rows "$@" | cut -f2; }

# ── tripwire latch and alerts ─────────────────────────────────────────────────

# iso_utc EPOCH — the epoch as an ISO-8601 UTC timestamp, with BSD date (macOS, where the heartbeat
# runs) or GNU date (Linux CI). WHY detect, not try both: GNU `date -r X` reads the mtime of a FILE
# named X, and BSD `date -d` is a different option, so neither spelling is safe on the other system.
if date --version > /dev/null 2>&1; then
  iso_utc() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
else
  iso_utc() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
fi

# tsv_field LINE N — field N of a tab-separated LINE, empty fields kept.
# WHY not `IFS=$'\t' read`: tab is IFS whitespace, so read collapses an empty field (a runner with no
# labels) and shifts every later field.
tsv_field() { printf '%s\n' "$1" | cut -f"$2"; }

# int_or VALUE MIN MAX DEFAULT — VALUE when it is a decimal integer, clamped to MIN..MAX; else DEFAULT.
int_or() {
  local v=$1
  [[ "$v" =~ ^[0-9]{1,9}$ ]] || { echo "$4"; return; }
  v=$((10#$v))
  [ "$v" -ge "$2" ] || v=$2
  [ "$v" -le "$3" ] || v=$3
  echo "$v"
}

# Rows of the current listing that were sighted but did not latch; tripwire_alert warns about them.
TRIPWIRE_WARN_ROWS=""

# tripwire_observe NOW < tsv — feed one successful runner listing to the tripwire (rows and kinds:
# tripwire_rows). Two tiers:
#   - LATCH ($GHR_HB_ROOT/tripwire; published state `down`; CRITICAL alert) at once when any row is
#     `immediate`, and when `fleet` rows are present in this listing AND foreign rows were in the
#     previous successful listing, WHATEVER their ids (a runner re-registering under a new id every
#     minute must not evade it). Every row of both listings is recorded.
#   - otherwise WARN: the rows go to TRIPWIRE_WARN_ROWS and tripwire_alert sends one WARNING per
#     runner id (deduplicated), so a runner listed only on alternate heartbeats still reaches a person.
# The previous listing's foreign rows live in $GHR_HB_ROOT/hb/tripwire_seen (`id name status busy
# labels kind first_seen_epoch`), rewritten on every call: a clean listing clears it. A failed listing
# (gh_list_runners returns non-zero on any page error) never reaches here, so it neither confirms nor
# clears: an outage between two sightings cannot reset the count, it only delays the latch.
# The latch file is only appended to (tripwire_write), so the first evidence survives.
# WHY not latch fleet-shaped rows at once: a single sighting latched on the pool's own runner (false
# positive) and the latch then sat unnoticed for weeks; a false positive now costs one warning.
tripwire_observe() {
  local now=$1 hb="$GHR_HB_ROOT/hb" seen prev bad new="" line id name labels kind first
  local immediate=0 reason=""
  seen="$hb/tripwire_seen"
  TRIPWIRE_WARN_ROWS=""
  mkdir -p "$hb" 2> /dev/null
  bad=$(tripwire_rows "$now")
  prev=$(cat "$seen" 2> /dev/null || true)
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=$(tsv_field "$line" 1); name=$(tsv_field "$line" 2); labels=$(tsv_field "$line" 5)
    kind=$(tsv_field "$line" 6)
    first=$(printf '%s\n' "$prev" | awk -F'\t' -v id="$id" '$1 == id && !f { print $7; f = 1 }')
    [[ "$first" =~ ^[0-9]+$ ]] || first=$now
    [ "$kind" != immediate ] || immediate=1
    ghr_log "TRIPWIRE foreign runner ($kind) id=$id name=$(printf '%s' "$name" | head -c 100) labels=$(printf '%s' "$labels" | head -c 100)"
    new="$new$line"$'\t'"$first"$'\n'
  done <<< "$bad"
  ( umask 077; printf '%s' "$new" > "$seen.tmp.$$" && mv -f "$seen.tmp.$$" "$seen" ) 2> /dev/null \
    || { rm -f "$seen.tmp.$$" 2> /dev/null; ghr_log "ERROR cannot write $seen: the tripwire cannot count consecutive listings"; }
  [ -n "$new" ] || return 0
  if [ "$immediate" -eq 1 ]; then
    reason="a runner that is not fleet-shaped"
  elif [ -n "$prev" ]; then
    reason="foreign runners in two consecutive listings"
  else
    ghr_log "TRIPWIRE unconfirmed: warning; latches if foreign runners are listed again next heartbeat"
    TRIPWIRE_WARN_ROWS=$new
    return 0
  fi
  ghr_log "TRIPWIRE latch: $reason"
  tripwire_write "$now" "$new$prev"
}

# tripwire_write NOW ROWS — create the latch file, or append rows (`id name status busy labels kind
# first_seen_epoch`) whose id is not yet recorded in it. File lines: a `#` comment, `latched_at=<iso>`,
# one `row<TAB>id<TAB>name<TAB>status<TAB>busy<TAB>labels<TAB>kind=<k><TAB>first_seen=<iso><TAB>
# recorded=<iso>` per runner, and `alert=...` lines (tripwire_alert).
tripwire_write() {
  local now=$1 rows=$2 f="$GHR_HB_ROOT/tripwire" out="" ids=" " line id kind first
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=$(tsv_field "$line" 1); kind=$(tsv_field "$line" 6); first=$(tsv_field "$line" 7)
    case "$ids" in *" $id "*) continue ;; esac
    ids="$ids$id "
    if [ -e "$f" ] && awk -F'\t' -v id="$id" '$1 == "row" && $2 == id { f = 1 } END { exit !f }' "$f" 2> /dev/null; then
      continue
    fi
    [[ "$first" =~ ^[0-9]+$ ]] || first=$now
    out="$out$(printf 'row\t%s\tkind=%s\tfirst_seen=%s\trecorded=%s' "$(printf '%s' "$line" | cut -f1-5)" "$kind" "$(iso_utc "$first")" "$(iso_utc "$now")")"$'\n'
  done <<< "$rows"
  if [ ! -e "$f" ]; then
    out="# ghr tripwire: foreign runner(s) in the org; the pool publishes down until an operator deletes this file"$'\n'"latched_at=$(iso_utc "$now")"$'\n'"$out"
    ghr_log "TRIPWIRE latched: $f"
  fi
  [ -n "$out" ] || return 0
  printf '%s' "$out" >> "$f" 2> /dev/null || ghr_log "ERROR cannot write tripwire file $f"
}

# alert_rows_capped ROWS — the first 10 of ROWS (one runner per line), each cut to 250 characters,
# at most 3000 bytes in all, then (beyond 10 rows) a count line that is always kept.
# WHY: a flood of foreign runners, or one with huge labels, must not produce a message a chat webhook
# rejects, or a hook that runs past its timeout.
alert_rows_capped() {
  local n
  n=$(printf '%s\n' "$1" | grep -c .)
  printf '%s\n' "$1" | grep . | head -10 | cut -c1-250 | head -c 3000
  [ "$n" -le 10 ] || printf '(%s runners in total; the first 10 are shown)\n' "$n"
} 2> /dev/null

# alert_cmd_ok CMD — resolve the absolute path CMD one component at a time from /, and print the
# resolved path and return 0 when every real directory entered and the final executable regular file
# are owned by root and not group- or other-writable. A symlink, of a file or of a directory, is
# followed only once the directory holding it has passed and when the link itself is owned by root:
# a link in a writable directory could be repointed by another user to any root-owned executable
# (/bin/sh to run their input, /usr/bin/true to silence the alert). Sticky directories such as /tmp
# are refused too: another user can plant a link there under a name the hook path expects.
# Prints the offending path and returns 1 otherwise. The caller executes the printed path, never CMD
# itself, so a symlink cannot be swapped between the check and the run.
# Test mode only (GHR_ALERT_TEST_MODE=1; bats sets it, test files cannot be owned by root and live
# under a temp dir): GHR_ALERT_OWNER_UID adds one more accepted owner (outside that mode it is
# ignored with a WARN), and a root-owned sticky directory may be other-writable.
# WHY: the hook runs as the heartbeat account on every alert; a hook anyone else can replace would
# run their code there and could swallow the only signal of a latch.
alert_cmd_ok() {
  local cmd=$1 extra=""
  if [ -n "${GHR_ALERT_OWNER_UID:-}" ]; then
    if [ "${GHR_ALERT_TEST_MODE:-}" = 1 ]; then
      extra=$GHR_ALERT_OWNER_UID
    else
      ghr_log "WARN GHR_ALERT_OWNER_UID is set without GHR_ALERT_TEST_MODE=1: ignored, ALERT_CMD must be root-owned"
    fi
  fi
  [[ "$cmd" == /* ]] || { printf '%s\n' "$cmd"; return 1; }
  python3 -I -c '
import os, stat, sys
p, extra, test_mode = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
owners = {0} | ({int(extra)} if extra.isdigit() else set())


def refuse(q):
    print(q)
    sys.exit(1)


def check(q):
    st = os.lstat(q)
    sticky_root = test_mode and stat.S_ISDIR(st.st_mode) and st.st_mode & stat.S_ISVTX and st.st_uid == 0
    if st.st_uid not in owners or (st.st_mode & 0o022 and not sticky_root):
        refuse(q)
    return st


# Resolve one component at a time from /: every real directory entered and the final file must pass
# check(), and a symlink is followed only after the directory holding it (cur) has passed, so no link
# along the way, file or directory, can sit where another user could repoint it.
cur, todo, hops = "/", [c for c in p.split("/") if c], 0
check(cur)
while todo:
    c = todo.pop(0)
    if c == ".":
        continue
    if c == "..":
        cur = os.path.dirname(cur)
        continue
    nxt = os.path.join(cur, c)
    try:
        st = os.lstat(nxt)
    except OSError:
        refuse(nxt)
    if stat.S_ISLNK(st.st_mode):
        if st.st_uid not in owners:
            refuse(nxt)
        hops += 1
        if hops > 40:
            refuse(p)
        target = os.readlink(nxt)
        if target.startswith("/"):
            cur = "/"
        todo = [t for t in target.split("/") if t] + todo
        continue
    st = check(nxt)
    if todo and not stat.S_ISDIR(st.st_mode):
        refuse(nxt)
    cur = nxt
if not stat.S_ISREG(os.lstat(cur).st_mode) or not os.access(cur, os.X_OK):
    refuse(cur)
print(cur)
' "$cmd" "$extra" "${GHR_ALERT_TEST_MODE:-0}"
}

# alert_run KIND MSG — run `ALERT_CMD KIND` with MSG on stdin, time-boxed to ALERT_TIMEOUT_SECS
# (1..30, default 10) in its own process group. Returns 0 when delivered, 200 when ALERT_CMD is unset,
# 126 when it is refused (alert_cmd_ok), 124 on timeout, else the hook's exit code.
# NOTE: runner names and labels come from the org; they reach the hook only on stdin (and are limited
# to printable ASCII by gh_runners_tsv_from_json), never on argv and never through eval.
alert_run() {
  local kind=$1 msg=$2 cmd=${ALERT_CMD:-} tmo pid rc deadline bad
  [ -n "$cmd" ] || return 200
  if ! bad=$(alert_cmd_ok "$cmd"); then
    ghr_log "ERROR ALERT_CMD refused: $cmd must be an absolute path to an executable, and it and every directory above it owned by root and not group/other-writable (offending: $bad)"
    return 126
  fi
  cmd=$bad
  tmo=$(int_or "${ALERT_TIMEOUT_SECS:-10}" 1 30 10)
  # CRITICAL: own process group (set -m), so a timeout kills the hook's children too; an orphan
  # would hold the heartbeat's log pipe open.
  set -m
  "$cmd" "$kind" <<< "$msg" >&2 &
  pid=$!
  set +m
  deadline=$(( $(date -u +%s) + tmo ))
  while kill -0 "$pid" 2> /dev/null; do
    if [ "$(date -u +%s)" -ge "$deadline" ]; then
      kill -TERM -- "-$pid" 2> /dev/null
      sleep 1
      kill -KILL -- "-$pid" 2> /dev/null
      wait "$pid" 2> /dev/null
      ghr_log "ERROR ALERT_CMD timed out after ${tmo}s"
      return 124
    fi
    sleep 1
  done
  wait "$pid" 2> /dev/null; rc=$?
  return "$rc"
}

# tripwire_alert NOW — after the publish loop. While the latch file exists: the CRITICAL alert
# (tripwire_alert_critical). Otherwise: one WARNING per runner id of TRIPWIRE_WARN_ROWS not warned
# about before (tripwire_alert_warning).
tripwire_alert() {
  if [ -e "$GHR_HB_ROOT/tripwire" ]; then
    tripwire_alert_critical "$1"
  elif [ -n "$TRIPWIRE_WARN_ROWS" ]; then
    tripwire_alert_warning "$1"
  fi
  return 0
}

# tripwire_alert_warning NOW — WARNING for the unconfirmed rows in TRIPWIRE_WARN_ROWS whose runner id
# is not in $GHR_HB_ROOT/hb/tripwire_warned (last 1000 ids kept). Ids are recorded only once the hook
# succeeded: a failed or unset hook is tried again on the next heartbeat that lists the runner without
# latching (a consecutive listing latches instead, and the CRITICAL alert replaces the warning).
tripwire_alert_warning() {
  local now=$1 warned="$GHR_HB_ROOT/hb/tripwire_warned" line id rows="" ids="" msg rc
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    id=$(tsv_field "$line" 1)
    grep -qxF -- "$id" "$warned" 2> /dev/null && continue
    rows="$rows$(printf '%s' "$line" | cut -f1-6)"$'\n'
    ids="$ids$id"$'\n'
  done <<< "$TRIPWIRE_WARN_ROWS"
  [ -n "$ids" ] || return 0
  msg="WARNING (unconfirmed, seen once): $(hostname 2> /dev/null || echo unknown-host): foreign runner(s) in the org at $(iso_utc "$now"). Not latched yet: the pool latches and publishes down if foreign runners are listed again on the next heartbeat. id name status busy labels kind:"$'\n'"$(alert_rows_capped "$rows")"
  alert_run warning "$msg"; rc=$?
  case $rc in
    0) ghr_log "tripwire warning sent via ALERT_CMD" ;;
    200) ghr_log "ERROR tripwire warning not sent: ALERT_CMD is unset (set ALERT_CMD in the config)"; return 0 ;;
    *) ghr_log "ERROR tripwire warning failed (rc=$rc); retried next heartbeat while the runner is listed"; return 0 ;;
  esac
  { cat "$warned" 2> /dev/null; printf '%s' "$ids"; } | tail -1000 > "$warned.tmp.$$" 2> /dev/null \
    && mv -f "$warned.tmp.$$" "$warned" 2> /dev/null \
    || { rm -f "$warned.tmp.$$" 2> /dev/null; ghr_log "ERROR cannot write $warned: warnings may repeat"; }
}

# tripwire_alert_critical NOW — while the latch file exists and no CRITICAL alert has been delivered
# for it, run `ALERT_CMD critical` (alert_run) with the latch (first rows capped) on stdin. The outcome
# is appended to the latch file as `alert=sent|failed|unset <iso> [rc=N] at=<epoch>`. A failed hook is
# retried on every heartbeat up to ALERT_MAX_ATTEMPTS (1..1000, default 10) failures, then every
# ALERT_RETRY_SECS (60..86400, default 3600); meanwhile every heartbeat logs an ERROR naming the
# latch. A latch from before this feature (no alert line) alerts too.
# WHY retry forever: the alert is the only signal of a latch (nothing routes on the published state).
tripwire_alert_critical() {
  local now=$1 f="$GHR_HB_ROOT/tripwire" last fails max retry last_at msg rc latched
  last=$(grep '^alert=' "$f" 2> /dev/null | tail -1)
  case "$last" in alert=sent*) return 0 ;; esac
  latched=$(sed -n 's/^latched_at=//p' "$f" 2> /dev/null | head -1)
  if [ -z "${ALERT_CMD:-}" ]; then
    ghr_log "ERROR tripwire latched but ALERT_CMD is unset: nobody is notified (set ALERT_CMD in the config)"
    case "$last" in alert=unset*) ;; *) printf 'alert=unset %s at=%s\n' "$(iso_utc "$now")" "$now" >> "$f" 2> /dev/null ;; esac
    return 0
  fi
  max=$(int_or "${ALERT_MAX_ATTEMPTS:-10}" 1 1000 10)
  retry=$(int_or "${ALERT_RETRY_SECS:-3600}" 60 86400 3600)
  fails=$(grep -c '^alert=failed' "$f" 2> /dev/null)
  fails=${fails:-0}
  if [ "$fails" -ge "$max" ]; then
    last_at=$(grep '^alert=failed' "$f" | tail -1 | sed -n 's/.* at=\([0-9][0-9]*\).*/\1/p')
    [[ "$last_at" =~ ^[0-9]+$ ]] || last_at=0
    if [ "$((now - last_at))" -lt "$retry" ]; then
      ghr_log "ERROR tripwire LATCHED since ${latched:-unknown} ($f): alert failed $fails times, nobody is notified; next attempt after $(iso_utc "$((last_at + retry))"); read the file, fix the org, delete it"
      return 0
    fi
  fi
  msg="CRITICAL: $(hostname 2> /dev/null || echo unknown-host): ghr tripwire LATCHED at ${latched:-unknown}; the pool publishes down until an operator deletes $f. Recorded runners:"$'\n'"$(alert_rows_capped "$(grep '^row' "$f" 2> /dev/null)")"
  alert_run critical "$msg"; rc=$?
  if [ "$rc" -eq 0 ]; then
    ghr_log "tripwire alert sent via ALERT_CMD"
    printf 'alert=sent %s at=%s\n' "$(iso_utc "$now")" "$now" >> "$f" 2> /dev/null
    return 0
  fi
  fails=$((fails + 1))
  if [ "$fails" -lt "$max" ]; then
    ghr_log "ERROR tripwire alert failed (rc=$rc, attempt $fails/$max); retried next heartbeat"
  else
    ghr_log "ERROR tripwire alert failed (rc=$rc, attempt $fails, limit $max reached); tripwire LATCHED since ${latched:-unknown} ($f), retrying every ${retry}s"
  fi
  printf 'alert=failed %s rc=%s at=%s\n' "$(iso_utc "$now")" "$rc" "$now" >> "$f" 2> /dev/null
  return 0
}

# ── ios demand probe ──────────────────────────────────────────────────────────

# run_ids_from_json — workflow-runs list JSON on stdin -> one run id per line.
run_ids_from_json() {
  python3 -I -c '
import sys, json
for r in json.load(sys.stdin).get("workflow_runs", []):
    i = r.get("id")
    if isinstance(i, int):
        print(i)
'
}

# jobs_queued_count WANT — run-jobs JSON on stdin -> number of jobs with status "queued" whose label
# set contains every WANT label (comma list, as norm_labels prints) and nothing outside WANT plus
# `self-hosted`. WHY: `runs-on: [self-hosted, ghr-ios]` is the usual spelling and must wake the slot,
# but a job asking for some OTHER label as well could not run on a runner that only carries ours.
jobs_queued_count() {
  python3 -I -c '
import sys, json
want = set(x for x in sys.argv[1].split(",") if x)
n = 0
for j in json.load(sys.stdin).get("jobs", []):
    if j.get("status") != "queued":
        continue
    labels = {str(l).lower() for l in j.get("labels", []) if l}
    if want <= labels <= want | {"self-hosted"}:
        n += 1
print(n)
' "$1"
}

# probe_time_left — 0 while the probe's overall deadline ($PROBE_DEADLINE, epoch) has not passed.
probe_time_left() { [ "$(date -u +%s)" -lt "${PROBE_DEADLINE:-0}" ]; }

# ios_repo_demand REPO WANT — print the number of queued ios jobs in REPO. Returns 1 on any API or
# parse failure (the caller then leaves the demand file alone).
# NOTE: the run status does not say whether the ios job is queued, so three run statuses are scanned
# and the jobs list is the per-run truth:
#   in_progress  earlier jobs of the run are running while its ios job is `queued`.
#   pending      a run with a workflow-level `concurrency` group. While it waits for the group it has
#                no jobs yet, so it counts 0 (no wake for nothing). When the group frees, its job is
#                created `queued` but the run can stay `pending` for many minutes: before this status
#                was listed, such a job was never seen and waited until it was cancelled.
ios_repo_demand() {
  local repo=$1 want=$2 ev st page id ids="" total=0 jobs c
  # NOTE: the run lists are filtered by trigger event (IOS_DEMAND_EVENTS) to keep them short: ios
  # workflows are dispatch- or label-triggered, so an ios job from any other event never wakes the slot.
  # Each event costs 3 list calls per repo per heartbeat, plus one jobs call per distinct run listed.
  for ev in ${IOS_DEMAND_EVENTS:-workflow_dispatch}; do
    for st in queued in_progress pending; do
      probe_time_left || return 1
      page=$(gh_api GET "/repos/${repo}/actions/runs?status=${st}&event=${ev}&per_page=20") || return 1
      ids="$ids $(printf '%s' "$page" | run_ids_from_json)" || return 1
    done
  done
  # a run can move between the listings; count it once
  for id in $(printf '%s\n' $ids | sort -u); do
    probe_time_left || return 1
    jobs=$(gh_api GET "/repos/${repo}/actions/runs/${id}/jobs?filter=latest&per_page=100") || return 1
    c=$(printf '%s' "$jobs" | jobs_queued_count "$want") || return 1
    total=$((total + c))
  done
  echo "$total"
}

# probe_ios_demand NOW — publish or clear $GHR_DEMAND_DIR/ios (see header). Never fatal.
probe_ios_demand() {
  local now=$1 repo want total=0 failed=0 c f="$GHR_DEMAND_DIR/ios"
  [ -n "${IOS_DEMAND_REPOS:-}" ] && [ "${IOS_SLOTS:-0}" -ge 1 ] || return 0
  if ! [ -d "$GHR_DEMAND_DIR" ] || ! [ -w "$GHR_DEMAND_DIR" ]; then
    ghr_log "ERROR ios demand dir $GHR_DEMAND_DIR is missing or not writable: the ios slot will never wake"
    return 0
  fi
  # Overall budget: the probe runs after the state is published and must not stretch a heartbeat run.
  PROBE_DEADLINE=$(( $(date -u +%s) + ${PROBE_BUDGET_SECS:-20} ))
  # NOTE: read by _gh_request (lib/gh-app.sh) in its subshell: per-call curl cap for the probe.
  # shellcheck disable=SC2034
  local GH_MAX_TIME=10
  want=$(norm_labels "${IOS_LABELS:-ghr-ios}")
  # The event names end up in a URL query: only GitHub's lowercase event-name charset is accepted.
  local ev evs="${IOS_DEMAND_EVENTS:-workflow_dispatch}"
  for ev in ${evs//,/ }; do
    [[ "$ev" =~ ^[a-z_]{1,40}$ ]] || { ghr_log "ERROR invalid IOS_DEMAND_EVENTS entry '$ev': ios demand not probed"; return 0; }
  done
  IOS_DEMAND_EVENTS=${evs//,/ }
  for repo in ${IOS_DEMAND_REPOS//,/ }; do
    [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { ghr_log "WARN skipping invalid IOS_DEMAND_REPOS entry: $repo"; continue; }
    if c=$(ios_repo_demand "$repo" "$want"); then
      total=$((total + c))
    else
      failed=1
      ghr_log "WARN ios demand probe failed for $repo"
    fi
  done
  if [ "$total" -gt 0 ]; then
    # Positive evidence is written even if another repo failed. Atomic: the slot loop reads it any time.
    ( umask 022
      printf '%s %s\n' "$now" "$total" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f" ) 2> /dev/null \
      || { rm -f "$f.tmp.$$" 2> /dev/null; ghr_log "WARN cannot write $f"; }
  elif [ "$failed" -eq 0 ]; then
    rm -f "$f" 2> /dev/null
  fi
}

# write_state_var REPO VALUE — PATCH the repo variable, create it on 404.
write_state_var() {
  local repo=$1 value=$2 rc body
  body=$(printf '{"name":"%s","value":"%s"}' "$STATE_VAR_NAME" "$value")
  rc=0
  gh_api PATCH "/repos/${repo}/actions/variables/${STATE_VAR_NAME}" "$body" > /dev/null || rc=$?
  if [ "$rc" -eq 4 ]; then
    rc=0
    gh_api POST "/repos/${repo}/actions/variables" "$body" > /dev/null || rc=$?
  fi
  return "$rc"
}

main() {
  ghr_load_config || exit 1
  gh_app_init "${STATE_APP_ID:-}" "${STATE_INSTALLATION_ID:-}" "${STATE_APP_KEY:-/var/db/_ghrstate/state-app.pem}" || exit 1
  local tmp now state rc=0 repo bad
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/ghr-hb.XXXXXX") || exit 1
  trap 'rm -f "$tmp"' EXIT
  gh_list_runners > "$tmp" || { ghr_log "ERROR cannot list runners; not publishing"; probe_ios_demand "$(date -u +%s)"; exit 1; }
  now=$(date -u +%s)
  state=$(compute_state "$GHR_STATE_DIR" "$now" "$tmp" "$GHR_HB_ROOT/hb")
  ghr_log "state=$state"
  tripwire_observe "$now" < "$tmp"
  # Latched: while the tripwire file exists the pool is not trusted, whatever the slots say.
  if [ -e "$GHR_HB_ROOT/tripwire" ]; then state=down; ghr_log "tripwire latched: publishing down"; fi
  for repo in ${CONSUMER_REPOS//,/ }; do
    [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { ghr_log "WARN skipping invalid repo: $repo"; rc=1; continue; }
    write_state_var "$repo" "${state%%/*}@${now}${state#"${state%%/*}"}" || { ghr_log "ERROR variable write failed: $repo"; rc=1; }
  done
  # AFTER the publish loop and time-boxed (ALERT_TIMEOUT_SECS): the hook never delays the publish.
  tripwire_alert "$now"
  # AFTER the publish loop and time-boxed: the probe never delays or blocks the published state.
  probe_ios_demand "$(date -u +%s)"
  exit "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
