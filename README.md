# gh-runners

A self-hosted **GitHub Actions runner pool on one Apple Silicon Mac**. Every runner is a single-use
**JIT** runner (one job, then gone), every job runs in a fresh container or VM, and the host is
**outbound-only** (no inbound ports). Everything uses the first-party `actions/runner`. All
org-specific values live in config files; nothing here is tied to one organization.

## How it fits together

```
 consumer repo workflow                       Mac (slots/)
 ┌─────────────────────────┐                  ┌──────────────────────────────────────┐
 │ runs-on: ghr-light      │ ───jobs────────► │ slot loops: mint JIT, run            │
 │   (pinned pool label)   │                  │   1 job per container / VM           │
 │                         │   repo variable  │ heartbeat (every 60 s):              │
 │ (optional router reads  │◄─────────────────│   SELF_HOSTED_STATE ok@<ts> | down@… │
 │  SELF_HOSTED_STATE)     │                  │   tripwire latch -> ALERT_CMD hook   │
 └─────────────────────────┘                  └──────────────────────────────────────┘
```

1. **Jobs** reach the pool by label: a consumer workflow pins `runs-on:` to a pool label (for
   example `ghr-light`). A pinned job has no fallback: while the pool is down it stays queued until
   the pool is back. (A consumer may instead route with a small job of its own that reads the
   `SELF_HOSTED_STATE` repo variable and picks a hosted runner unless the value is a fresh `ok`;
   this repo ships no such router.)
2. **The pool** ([`slots/`](slots/)) runs one launchd loop per slot. Each loop mints a JIT runner
   config through a GitHub App and starts one job, either in a container inside a long-lived Lima VM
   (`light` class), in a per-job Lima VM cloned from a golden image (`supabase` class), or in a
   per-job Tart macOS VM (`ios` class, dormant until an iOS job is queued; the supabase slots make
   room for it). A heartbeat daemon publishes the pool's state to every consumer repo, runs the
   foreign-runner tripwire and reports it through the operator's alert hook (`ALERT_CMD`): a
   warning for an unconfirmed foreign runner, a critical alert when the tripwire latches.
3. **The rescuer** ([`rescuer/`](rescuer/)) is optional and only useful together with a router: on
   another always-on host it cancels and re-runs runs stranded on a pool label so the router sends
   them to hosted runners. With pinned labels it has nothing to re-route. The same directory holds
   the usage ledger (`usage.py`), which is independent of routing.

## Layout

```
gh-runners/
├── slots/        # macOS host: JIT slot loops, Lima pool, heartbeat, installer; Proxmox slot (+ tests/, bats)
├── images/       # runner images: light (container, hosted-parity tool cache), supabase (Lima / Proxmox golden VM), ios (Tart macOS golden VM)
├── rescuer/      # off-pool container: optional re-routing of stranded runs (needs a router), plus the usage ledger (+ tests/, pytest)
├── requirements-dev.txt   # gate deps (pytest, ruff)
├── .pre-commit-config.yaml  .hadolint.yaml  .github/   # gate = CI (same hooks)
└── README.md  LICENSE  .gitignore
```

Each directory has its own README with setup steps, key files and gotchas.

## Optional second host (Proxmox VE)

One extra `supabase`-class slot can run on a Proxmox VE 9 node (x86_64) with the same shape as the
Mac's: a fresh VM linked-cloned from a stopped golden template for every job, the runner natively
inside it, the VM destroyed on every exit path, LAN egress blocked by a per-VM Proxmox firewall file
and proven from inside the guest before the job starts. It carries the same label, runs its own slot
loop (`slots/install-pve.sh`, `slots/launch-pve.sh`, golden built by `images/build-supabase-pve.sh`)
and publishes nothing: the Mac's heartbeat counts it through `REMOTE_SLOTS` as best-effort capacity
that can never turn the state `down`.

## Credentials

Three GitHub Apps, each with one narrow job, so no host holds a broad credential:

| App role | Permissions | Held by | Used for |
|---|---|---|---|
| runner | org self-hosted runners: write | pool host, controller account | minting JIT runner configs, removing stale runners |
| state | Actions variables: write; org self-hosted runners: read; (optional) Actions: read | pool host, heartbeat account | writing `SELF_HOSTED_STATE`, the foreign-runner tripwire, the ios demand probe |
| rescuer (optional) | Actions: write | off-pool host | cancelling and re-running stranded runs (only with a router); the usage ledger reads with it |

The two keys on the pool host belong to separate role accounts. Jobs run as a third account, inside
a VM, with LAN egress blocked by pf.

## Security model

1. **Single-use runners.** A JIT runner takes exactly one job; its container or VM is destroyed
   afterwards. Labels and runner group are fixed at mint time and checked against an allow-list.
2. **Distrust on doubt, and say so.** Any doubt (stale slot, stuck slot, a foreign or out-of-range
   runner in the org) publishes `down`; a router, where one is used, then sends jobs to hosted
   runners. Pinned jobs do not act on `down`, so a foreign runner is also *alerted*, in two tiers.
   A fleet-shaped runner (a pool name and slot number, but wrong labels or a slot above the count,
   which can be the pool's own runner mid-change) sends a WARNING once per runner id and latches the
   tripwire file when foreign runners are listed on two consecutive heartbeats, whatever their ids;
   anything else (a non-pool name, slot 0) latches at once. A latch publishes `down` and sends a
   CRITICAL alert, retried until delivered; the file records each runner's id, status, labels and
   times, and the pool stays `down` until an operator deletes it. So no timing trick suppresses a
   signal, and a false positive costs one warning. Not covered on the host: a dead
   host or heartbeat (it cannot report itself; watch the variable's timestamp from elsewhere) and a
   job queued behind a healthy-looking pool (see `slots/README.md`, gotcha 7).
3. **No secrets on argv.** JIT configs and tokens move through stdin and 0600 files only.
4. **Outbound-only.** Runners poll GitHub; nothing listens on the host.
5. **Don't route untrusted code here.** Fork PRs and other untrusted triggers belong on hosted runners.

## History

The previous generation (a FastAPI token broker on Render, systemd/launchd/Task Scheduler
runner loops for Linux, macOS, Android and Windows, and a fleet self-update mechanism) was removed
after tag [`legacy-fleet-final`](../../tree/legacy-fleet-final). Check out that tag to see it.

## License

MIT — see [`LICENSE`](LICENSE).
