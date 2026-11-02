**English** | [中文](living-todo.zh-CN.md)

# Living TODO

Updated: 2026-11-06

This is the short-term handoff for the platform repository. The long-term plan is
[`IMPLEMENTATION_PLAN.md`](../IMPLEMENTATION_PLAN.md). This page records what is
being worked on now, what comes next, and what is explicitly undecided.

## Baseline

```text
platform        main, 192 smoke checks / 27 harness checks
target          OneFLOW (local dev), .agentlab installed
source identity lql341-agent through gh-agent
human identity  lql341 (requester and approver)
```

## Now — v0.4.1 source and inbox hardening (done)

Goal: make the attention loop reliable enough for daily use before adding outbound
communication. All six items landed with smoke coverage; the next phase is v0.5.

- [x] Source pagination and rate-limit handling: more than 100 notifications,
      HTTP 403/429, and partial failure. Keep the last successful poll.
- [x] Candidate detail: resolve the actor when possible, keep thread/subject
      identifiers, and avoid creating a new candidate for a trivial update.
- [x] Candidate health: record last error, consecutive failures, and last
      successful poll in `sources/github.json`; surface it in `source status`.
- [x] Inbox filters: `--category`, `--since`, and `--json` output that includes
      decisions and ticket ids. Keep `fyi` hidden by default.
- [x] Decision audit: a read-only `agentlab decisions` view over
      `.agentlab/decisions/`; no new state.
- [x] Tests: pagination, 429, candidate update, decision listing.

Notes from the implementation:

- Candidate ids are now `gh-<thread id>` (previously `gh-<thread>-<timestamp>`),
  so old candidate files are not reused; delete them or re-poll.
- `--limit` now means "stop after N notifications" and defaults to no limit.
- Actor resolution uses one `gh api` call per changed issue/PR and is skipped for
  `--input` fixtures, which stay offline and reproducible.
- Items without a timestamp survive `inbox --since` rather than being dropped.

Acceptance: met by the smoke suite — repeat polls do not duplicate a
candidate, a rate-limited poll keeps the previous counts and `last_ok` while
exiting non-zero, and inbox filters return the same items as `--json`.

## Next — v0.5 Outbox and Channel (done)

- [x] Durable outbox under `.agentlab/outbox/` (JSON records; the volume does not
      justify SQLite yet).
- [x] One Channel: GitHub issue/PR comments through `GITHUB_CLI`.
- [x] Receipts: sent, failed, retrying, withdrawn; retry with backoff.
- [x] One reply per ticket/thread unless a new decision explicitly asks for another
      (`--force` after a new decision).
- [x] No auto-merge, no unsolicited comments, no human-identity posting.

Implementation notes:

- `.agentlab/outbox/<id>.json` with `status`, `attempts`, `next_attempt_at`,
  `receipt`, `last_error`; ids are `ob-<ticket>-<body hash>` so re-adding the same
  body is idempotent.
- Write before send: `queued -> sending -> sent`, so a crash mid-send is visible
  and recoverable.
- Retry recovery reads the thread's comments first; a POST that succeeded without
  a recorded receipt is adopted instead of duplicated.
- Approving a candidate now copies the thread (`repo`, `number`, `url`) onto the
  ticket; `outbox add` refuses a ticket with no thread.
- Failed sends are inbox items `outbox:<id>` (`ATTENTION_OUTBOX_FAILED`) and show
  in `agentlab status` (`outbox=` counts plus each error).

Acceptance: met by the smoke suite — a reply is sent once, a retry does not
duplicate the comment, a failed send is visible in `inbox`/`status`, and a
withdrawn record is never sent.

## Then — v0.6 Ticket execution (done)

- [x] `agentlab run <ws> --ticket <id>` validates the ticket, sets it `running`,
      and passes the ticket id to the worker.
- [x] After the worker exits, set the ticket `review` on success or `blocked` on
      failure; record the commit, report, and session.
- [x] Per-ticket session (instead of per-workstream) and follow-up resume.
- [x] Policy revalidation before resume; a stale ticket cannot start.
- [x] Tests: authorization refusal, stale refusal, success/failure transitions.

Implementation notes:

- `run --ticket` validates twice: `check` before preflight (so a refusal creates no
  worktree) and `start` right before the worker launches (so nothing that can abort
  leaves the ticket `running`). Both live in `scripts/ticket_run.py`.
- `finish` records `runs[]` (`commit`, `report`, `session`, `log`, `rc`) and sets
  `review`/`blocked`; an interrupt is recorded as `blocked` with `rc=130`.
- Sessions are `agentlab-<ws>-<ticket>`; the worktree and branch stay
  `agentlab/<ws>` because gate, scope, and integration are keyed by workstream.
  This is the one deliberate deviation from "per-ticket workspace": a per-ticket
  worktree would change the gate/integrate contract, which this phase forbids.
- A stale ticket is refused without writing; `ticket revalidate` records the
  staleness and `ticket authorize` clears it.
- `TICKET_REQUIRED=1` opts a target in; the default `0` keeps the manual flow.

Acceptance: met by the smoke suite — a ticket cannot run without authorization, a
stale ticket refuses to start, a failed run blocks it, and a follow-up resumes the
same ticket and session.

## Later

- v0.7 (done): multi-target/workspace registry and one inbox across targets.
  `agentlab targets add|list|remove`, `agentlab inbox --workspace`, per-target
  decisions, read-only aggregation, `AGENTLAB_TARGETS` override. The registry is a
  plain path list outside every repository, so no target owns it and a worker in
  one target cannot reach another.
- v0.8 (not started): campaigns, budgets, and auto-accept only for rules whose
  observe-mode precision is measured and accepted by a human. This stays gated on
  evidence; the attention and authorization layers must be used daily first.

## Open decisions

1. **Outbox scope:** only results and questions, or also acknowledgements? Current
   default should be results and questions.
2. **Ticket required for run:** resolved in v0.6 — `TICKET_REQUIRED=0` default, a
   target opts in with `1`; the manual workstream flow is unchanged.
3. **Candidate actor:** GitHub notifications omit the actor. Resolve it from the
   issue/comment API only when the URL is available; otherwise keep `unknown`.
4. **Source admission:** remain `observe` only until v0.6; no automatic ticket.
5. **Multi-target state:** resolved in v0.7 — an explicit registry file outside
   every repository; no global scan, no per-target duplication.

## How to pick up

```bash
cd ~/open-research-agents
git pull --ff-only
agentlab doctor
bash tests/platform_smoke.sh
bash scripts/validate-harness.sh
```

Read, in order:

1. `docs/workflow.md` — the current process.
2. `IMPLEMENTATION_PLAN.md` Section 8 — the roadmap.
3. `platform/docs/target-pack-spec.md` — target configuration.
4. `targets/oneflow/README.md` — the current target.

Then pick the first unchecked item under **Now**, add a test first, implement, and
update this page. Do not start v0.5 before v0.4.1 acceptance.

## Recently done

- v0.1 manual worker harness, gate, report, repro.
- v0.2 Attention Inbox.
- v0.3 Ticket ledger.
- v0.4 GitHub Source in observe mode; agent account through `gh-agent`.
- v0.4.1 source/inbox hardening: pagination, rate limits, poll health, one
  candidate per thread, inbox filters, `agentlab decisions`.
- v0.5 durable outbox: write-before-send, GitHub comment channel, receipts,
  backoff retries without duplicate comments, withdraw, failure visibility.
- v0.6 ticket execution: `run --ticket`, authorization and staleness refusals,
  review/blocked transitions, per-ticket sessions, run records, `TICKET_REQUIRED`.
- v0.7 workspace: `agentlab targets`, `agentlab inbox --workspace`, per-target
  decisions, strictly read-only aggregation.
- Installer creates `tickets/candidates/sources/decisions`; `update` merges missing
  env keys without overwriting values.
- One-command attention demo (`scripts/demo-attention.sh`).
