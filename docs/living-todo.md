**English** | [中文](living-todo.zh-CN.md)

# Living TODO

Updated: 2026-11-07

Short-term handoff for the platform repository. The long-term plan is
[`IMPLEMENTATION_PLAN.md`](../IMPLEMENTATION_PLAN.md). This page records what is
being worked on now, what comes next, and what is explicitly undecided.

## Baseline

```text
platform        main, 192 smoke checks / 27 harness checks
target          OneFLOW (local dev), .agentlab installed
source identity lql341-agent through gh-agent
human identity  lql341 (requester and approver)
```

## Status — nothing in flight

Everything planned through v0.7 is shipped and covered by tests (16/16 checkboxes
closed). There is no open implementation task. Pick this repository up again for
**evaluation**, not for more features: the next milestone is gated on measured
evidence, not on code.

## Next up (in this order)

1. **Decide open question #4 — source admission after v0.6.** Recommendation: keep
   the source in `observe` mode (candidates need a human approval) until there are
   real numbers. Changing this is a policy decision, not a code change.
2. **Run the loop for real on OneFLOW for 1–2 weeks** without adding features:

   ```bash
   cd ~/OneFLOW
   agentlab source github status         # health of the last poll
   agentlab source github poll           # candidates only, nothing else
   agentlab inbox                        # what needs a human today
   agentlab decisions                    # what was already decided
   agentlab ticket list --json
   agentlab status
   ```

   Each approved candidate becomes a ticket (`agentlab decide candidate:<id>
   --approve --workstream <ws>`), runs with `agentlab run <ws> --ticket <id>`, and
   replies through `agentlab outbox add` → `agentlab outbox send`.
3. **Write the numbers down** (candidates/day, approve/reject ratio, how many
   candidates were noise, how often a retry or a stale ticket was needed). Keep
   them in a short note, not in this page.
4. **Only then design v0.8** (campaign, budget, auto-accept) against those numbers.
   Do not implement auto-accept before the precision of the observe-mode rules is
   measured and accepted by a human.

## Done (with evidence)

| Phase | Shipped | Commit |
|---|---|---|
| v0.4.1 source and inbox hardening | pagination, 403/429 handling that keeps the last good poll, one candidate per thread, actor resolution, poll health, inbox `--category/--since`, read-only `agentlab decisions` | `40bf4b2` |
| v0.5 outbox and channel | durable `.agentlab/outbox/`, write-before-send, GitHub comment channel, receipts, backoff retries without duplicates, withdraw, failures in `inbox`/`status` | `7c8f1f6` |
| v0.6 ticket execution | `run --ticket`, authorization and staleness refusals, `review`/`blocked`, per-ticket sessions, `runs[]` records, `TICKET_REQUIRED` | `69c794d` |
| v0.7 workspace | `agentlab targets add\|list\|remove`, `agentlab inbox --workspace`, per-target decisions, strictly read-only aggregation | `c1d013c` |
| v0.1–v0.4 | manual worker harness/gate/report/repro, attention inbox, ticket ledger, GitHub source in observe mode | earlier history |

Details live in [`docs/usage.md`](usage.md), [`docs/workflow.md`](workflow.md), and
the `Current implementation` line of each phase in `IMPLEMENTATION_PLAN.md`. Do not
restate them here.

Migration notes worth remembering:

- Candidate ids are `gh-<thread id>`; files from the timestamp-id era are not
  reused (delete them or re-poll).
- `source github poll --limit` means "stop after N notifications" (default: all).
- Sessions are per ticket (`agentlab-<ws>-<ticket>`); worktrees and branches stay
  per workstream (`agentlab/<ws>`), because gate, scope, and integration are keyed
  by workstream.
- `TICKET_REQUIRED` defaults to `0`; a target opts in with `1`.

## Open decisions

1. **Outbox scope — open.** Today replies are `--scope result|question`; an
   acknowledgement kind does not exist. Decide before adding one: an ack is noise
   unless a thread expects one.
2. **Ticket required for run — resolved in v0.6.** `TICKET_REQUIRED=0` by default,
   a target opts in.
3. **Candidate actor — standing rule.** GitHub notifications omit the actor;
   resolve it from the issue/PR API when the URL allows it, otherwise `unknown`.
4. **Source admission — due.** The plan said "observe only until v0.6", and v0.6 is
   done. Either restate "observe until measured evidence exists" (recommended) or
   allow automatic tickets. Nothing in the code changes until this is decided.
5. **Multi-target state — resolved in v0.7.** One explicit registry file outside
   every repository; no global scan, no per-target duplication.

## How to pick up

```bash
cd ~/open-research-agents
git pull --ff-only
agentlab doctor
bash tests/platform_smoke.sh        # expect: 192 passed, 0 failed
bash scripts/validate-harness.sh    # expect: 27 passed, 0 failed
bash scripts/demo-attention.sh      # end-to-end attention demo, no network
```

Read, in order:

1. `docs/workflow.md` — the current process.
2. `docs/usage.md` — every command and its state.
3. `IMPLEMENTATION_PLAN.md` Section 8 — the roadmap and phase acceptances.
4. `platform/docs/target-pack-spec.md` — target configuration.
5. `targets/oneflow/README.md` — the current target.

If you do start a new phase: add the test first, keep the smoke suite green, and
update this page, `IMPLEMENTATION_PLAN.md`, and `docs/usage.md` together.
