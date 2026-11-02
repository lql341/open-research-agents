**English** | [中文](living-todo.zh-CN.md)

# Living TODO

Updated: 2026-11-04

This is the short-term handoff for the platform repository. The long-term plan is
[`IMPLEMENTATION_PLAN.md`](../IMPLEMENTATION_PLAN.md). This page records what is
being worked on now, what comes next, and what is explicitly undecided.

## Baseline

```text
platform        main, 137 smoke checks / 27 harness checks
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

## Then — v0.6 Ticket execution (next)

- [ ] `agentlab run <ws> --ticket <id>` validates the ticket, sets it `running`,
      and passes the ticket id to the worker.
- [ ] After the worker exits, set the ticket `review` on success or `blocked` on
      failure; record the commit, report, and session.
- [ ] Per-ticket session/workspace (instead of per-workstream) and follow-up resume.
- [ ] Policy revalidation before resume; a stale ticket cannot start.
- [ ] Tests: authorization refusal, stale refusal, success/failure transitions.

Acceptance: a ticket cannot run without authorization; a stale ticket refuses to
start; restart and follow-up resume preserve the ticket.

## Later

- v0.7: multi-target/workspace registry and one inbox across targets.
- v0.8: campaigns, budgets, and auto-accept only for rules whose observe-mode
  precision is measured and accepted by a human.

## Open decisions

1. **Outbox scope:** only results and questions, or also acknowledgements? Current
   default should be results and questions.
2. **Ticket required for run:** v0.6 should support `TICKET_REQUIRED=0` by default,
   then let a target opt in. Do not break the existing manual workstream flow.
3. **Candidate actor:** GitHub notifications omit the actor. Resolve it from the
   issue/comment API only when the URL is available; otherwise keep `unknown`.
4. **Source admission:** remain `observe` only until v0.6; no automatic ticket.
5. **Multi-target state:** a workspace registry is needed before one inbox can
   aggregate targets. Do not fake it with a global scan.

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
- Installer creates `tickets/candidates/sources/decisions`; `update` merges missing
  env keys without overwriting values.
- One-command attention demo (`scripts/demo-attention.sh`).
