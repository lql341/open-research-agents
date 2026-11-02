**English** | [中文](usage.zh-CN.md)

# Usage

`agentlab` is the only command required. It runs workers with a **separate Pi
agent directory**, so the daily `pi` configuration remains unchanged.

## 1. Worker Pi profile (one time)

```bash
mkdir -p ~/.pi/agentlab
PI_CODING_AGENT_DIR=~/.pi/agentlab pi /login     # or copy auth.json / models.json
```

Nothing is exported globally. `agentlab` sets `PI_CODING_AGENT_DIR` only for the
child process it starts.

## 2. Configuration (optional)

`~/.config/agentlab/config.toml`:

```toml
[pi]
bin = "pi"
profile = "~/.pi/agentlab"
args = "--model openai/gpt-5"

[runtime]
worktree_root = "~/agentlab-wt"
```

Environment variables `PI_BIN`, `PI_PROFILE`, `PI_ARGS`, and `WT_ROOT` take
precedence over the file.

## 3. Daily workflow

```bash
agentlab doctor                  # check Pi, profile, guard, target repository
agentlab status                  # workstreams, reports, gates, pending decisions

agentlab run <ws>                # one worker: rules -> code -> gate -> commit -> report
agentlab run <ws> --detach       # run it in the background

agentlab status                  # gate and report states updated
agentlab gate <ws>               # gate the worker worktree
agentlab integrate <ws...>       # merge and run the integration gate
```

`agentlab` does not merge the base branch. Review the integration branch and
merge it manually.

## 3.1 Attention inbox (v0.2)

The inbox answers one question: **what needs a human now?**

```bash
agentlab inbox                 # pending and review
agentlab inbox --all           # include fyi
agentlab inbox --json          # machine-readable (decision and ticket per item)
agentlab inbox --category pending,review
agentlab inbox --since 2026-11-01
agentlab decisions             # decisions already recorded (read-only)
agentlab decisions --kind candidate --json
agentlab decide <id> --ack     # acknowledge an item
agentlab decide <id> --approve # approve an RFC
agentlab decide <id> --reject  # reject an RFC
agentlab decide <id> --note "reason for the decision"
```

Sources:

- `reports/*.md` with `status: need_decision` or `status: blocked`;
- `RFC/*.md` with `Status: proposed`;
- the latest gate for each workstream with `FAIL` or `UNVERIFIED`;
- the latest worker log with a recognizable failure.

Categories and policy are configured in `.agentlab/target.env`:

```sh
ATTENTION_NEED_DECISION=pending   # pending | review | fyi | ignore
ATTENTION_RFC=pending
ATTENTION_BLOCKED=pending
ATTENTION_GATE_FAIL=pending
ATTENTION_GATE_UNVERIFIED=review
ATTENTION_REPORT_READY=review
ATTENTION_WORKER_FAILURE=pending
ATTENTION_TICKET=pending
ATTENTION_TICKET_REVIEW=review
ATTENTION_CANDIDATE=pending
ATTENTION_OUTBOX_FAILED=pending
```

`pending` is shown first, then `review`; `fyi` is hidden unless `--all` is used.
`--category` restricts the output to the listed categories and `--since` drops
items older than the given date (items without a timestamp are kept).
`agentlab decide` records the decision under `.agentlab/decisions/`. A decision
applies only to the exact content it was made on; a changed report, RFC, gate, or
log produces a new item. Approving or rejecting an RFC also changes its `Status`
field.

`agentlab decisions` is a read-only view over `.agentlab/decisions/`; it adds no
state. `agentlab inbox --json` carries the last decision and, when one exists, the
ticket id for every item.

## 3.2 Ticket ledger (v0.3)

A ticket is an authorization record for a workstream task. It records why the
task is allowed and which policy snapshot it relied on. It is not an execution
scheduler; workers still use the workstream scope and gate.

```bash
agentlab ticket new <id> --title "..." --workstream <ws>
agentlab ticket list [--status STATUS] [--json]
agentlab ticket show <id> [--json]
agentlab ticket authorize <id>
agentlab ticket reject <id> --reason "..."
agentlab ticket set <id> running|review|blocked|ended --reason "..."
agentlab ticket revalidate <id>
agentlab ticket resume <id>
```

A new ticket starts as `proposed` and appears in the inbox as `ticket:<id>`.
`agentlab decide ticket:<id> --approve` authorizes it; `--reject` rejects it.

Ticket fields include:

```text
id, title, workstream
source, sender, strength, rule
policy_version, scope_ref, scope_hash
status, reason, created_at, updated_at, history
```

`policy_version` hashes `AGENTS.md`, contracts, scope files, mode, target, and
base ref. If any of those change, `ticket revalidate` marks the ticket `stale`.
A stale ticket must be authorized again before it can resume.

Lifecycle:

```text
proposed -> authorized -> running -> review -> ended
                   \-> blocked -> running
proposed/authorized/running -> stale -> authorized
any non-terminal -> stopped | rejected
```

`agentlab decide ticket:<id> --ack` is refused: a ticket requires an explicit
approval or rejection.

### 3.2.1 Ticket execution (v0.6)

```bash
agentlab ticket authorize <id>
agentlab run <ws> --ticket <id>
```

`run --ticket` validates the ticket before anything else:

- the ticket must belong to `<ws>`;
- its `policy_version` must still match, otherwise it refuses as stale
  (`agentlab ticket revalidate` records the staleness; `agentlab ticket authorize`
  is what clears it);
- it must be `authorized`, `running`, `review`, `blocked`, or `ended`. A
  `proposed`, `rejected`, or `stopped` ticket is refused, and a refusal creates no
  worktree and changes nothing.

When the worker exits, the platform moves the ticket: `review` on success,
`blocked` on failure or interruption. Each run is appended to `runs` with the
commit, the report path, the session and the log; `last_run` is the newest one.
The worker never edits its own ticket.

The session is per ticket (`agentlab-<ws>-<ticket>`), so a follow-up run resumes
that ticket's history and does not inherit another ticket's context. The worktree
and branch stay per workstream (`agentlab/<ws>`), because the gate, scope check,
and integration are keyed by workstream; the ticket scopes the conversation and
the ledger, not the checkout.

`TICKET_REQUIRED=1` in `.agentlab/target.env` refuses `agentlab run <ws>` without
`--ticket`. The default `0` keeps the manual workstream flow unchanged.

## 3.3 GitHub source (v0.4)

The GitHub source polls the authenticated `gh` CLI and creates **candidates**,
not tickets. Candidates appear in the inbox; a human must approve one before work
is authorized.

```bash
agentlab source github status
agentlab source github poll
agentlab source github poll --repo lql341/OneFLOW --limit 20
agentlab source github poll --input tests/fixtures/github-notifications.json --repo lql341/OneFLOW
```

`--input` reads a saved notification list instead of calling GitHub; it is used by
the platform tests and for offline review. `--limit` stops after N notifications
(default: no limit).

Polling reads every page of notifications (100 per page), so more than 100
notifications are not silently dropped. If a page fails with HTTP 403/429 or any
other error, the poll exits non-zero, reports `rate_limited` / `gh_api_failed` on
stderr, and keeps the counts and `last_ok` from the last successful poll.

The repository defaults to `GITHUB_REPOSITORY` in `.agentlab/target.env`, then to
`<GITHUB_CLI> repo view`. Set `GITHUB_CLI` to the **agent account wrapper**, not
the human account. For example:

```sh
GITHUB_CLI=gh-agent
GITHUB_REPOSITORY=lql341/OneFLOW
```

`agentlab source github status` reports the account identity, so a misconfigured
human account is visible, plus poll health: `last_poll`, `last_ok`, `ok`,
`consecutive_failures`, and `last_error`. Polling is read-only: it does not mark
notifications as read.

One candidate per notification thread: `id` is `gh-<thread id>`. A poll that only
bumps the thread's `updated_at` leaves the record alone, while a material change
(title or subject URL) appends to `updates` and re-opens the candidate as
`pending`. The actor is resolved from the issue/PR when the subject URL allows it
(live polls only) and stays `unknown` otherwise.

A candidate is approved with an explicit workstream:

```bash
agentlab inbox
agentlab decide candidate:<id> --approve --workstream <ws> --note "..."
```

`--approve` creates an authorized ticket with `source=github`; `--reject` marks
the candidate rejected. `--ack` is refused because a candidate requires an
explicit decision.

Source state is stored in `.agentlab/sources/github.json`; candidates are stored
in `.agentlab/candidates/`.

## 3.4 Outbox and Channel (v0.5)

Outbound replies go through a durable outbox: the record is written **before** the
send, so a crash never loses a reply, and it is only `sent` once the channel
returns a receipt.

```bash
agentlab outbox add --ticket <id> --body "result or question"
agentlab outbox add --ticket <id> --thread owner/repo#12 --body "..."
agentlab outbox list [--status failed] [--json]
agentlab outbox show <id>
agentlab outbox send [<id>] [--max-attempts 3] [--backoff 60] [--force]
agentlab outbox withdraw <id> --reason "why"
```

The thread comes from the ticket (`--thread` overrides it), which comes from the
approved candidate. A ticket without a thread cannot be replied to: there are no
unsolicited comments and no guessed targets.

Rules and states:

- one reply per ticket/thread; a second one needs a new decision and `--force`;
- the same body for the same ticket is idempotent (same `ob-<ticket>-<hash>` id);
- `queued -> sending -> sent | retrying -> failed | withdrawn`;
- retries use exponential backoff (`--backoff`, capped at one hour) and start from
  `retrying`; after `--max-attempts` the record becomes `failed`;
- a retry first reads the thread's comments, so a send that posted but lost its
  receipt is recovered instead of duplicated;
- `sent` records cannot be withdrawn.

Channel: GitHub issue/PR comments through `GITHUB_CLI` (the agent account).
`agentlab status` prints outbox counts and every `failed` error; a failed reply is
also an inbox item `outbox:<id>` (`ATTENTION_OUTBOX_FAILED`, default `pending`).
There is no auto-merge and no posting as the human account.

## 3.5 Workspace: one inbox across targets (v0.7)

A workspace is a list of target repositories. The registry is a plain file (one
absolute path per line) at `$XDG_CONFIG_HOME/agentlab/targets`, outside every
repository, so no target owns it.

```bash
agentlab targets add            # register the current repository
agentlab targets add ~/work/OneFLOW
agentlab targets list [--json]
agentlab targets remove ~/work/OneFLOW
agentlab inbox --workspace [--all] [--category L] [--since D] [--json]
```

`inbox --workspace` reads every registered target's `.agentlab/` state and groups
the result by target, then by attention category. It is strictly read-only: it
never writes into a target, never rewrites the registry, and skips a target that is
missing or has no `.agentlab/domain.env` (with a warning on stderr).

Decisions stay per target: `agentlab decide` runs inside that target's repository,
and one target's decision never hides an item in another. `--json` adds `target`
and `target_path` to every item. `AGENTLAB_TARGETS` overrides the registry path,
which is what the platform tests use.

A worker in target A cannot reach target B: the worktree, branch, scope check, and
gate are all rooted in A, and the workspace view only reads.

## 3.6 One-command demo

```bash
bash scripts/demo-attention.sh
```

It creates a temporary target repository, polls a saved GitHub notification
fixture, shows the inbox, approves one candidate, and prints the authorized
ticket. It calls no model and does not touch GitHub.

## 4. Long runs and interruption

A worker using `thinking=high` can take several minutes. Do not block the terminal:

```bash
agentlab run <ws> --detach
```

The command prints a pid, a log path, and returns immediately. Follow it with:

```bash
agentlab status          # shows "Running in background: <ws> pid NNNN"
tail -f <repo>-wt/logs/<ws>-detached-*.log
kill <pid>               # or kill -TERM <pid> for a clean interruption
```

When a foreground worker is interrupted with Ctrl-C, `run_worker` prints the
worktree state before exiting:

```text
run_worker: interrupted
run_worker: worktree state: head=abc1234 commits_since_main=1 uncommitted=0
run_worker: the work is committed; only the report or the final gate may be missing
```

A detached worker removes its pid file on exit, so `status` stops reporting it.

## 5. Debugging a worker

`agentlab status` lists the newest worker log and its last recognizable error
line. A resumed session keeps the model recorded in its history. If that model is
no longer available, every turn fails inside the provider call:

```text
OpenAI API error (400): model_not_found
```

`agentlab run` detects this before spending a turn:

```text
run_worker: the <ws> session is pinned to an unavailable model: <provider>/<model>
run_worker: fix it with: agentlab run <ws> --reset-session
```

Resolve it with:

```bash
agentlab run <ws> --reset-session     # clears only that workstream's session
agentlab pi <ws> --reset-session      # same, then opens interactive Pi
```

To continue in the worker's session and worktree:

```bash
agentlab pi <ws>
```

## 6. Gate the correct checkout

`agentlab gate <ws>` runs in the **worker worktree** by default. The base
checkout may still contain the unimplemented stub, so gating it can produce a
misleading `UNVERIFIED`.

To force the current checkout:

```bash
agentlab gate <ws> --here
```

`agentlab integrate` refuses a dirty base checkout. Untracked records under
`.agentlab/repro/`, `.agentlab/decisions/`, `.agentlab/tickets/`,
`.agentlab/candidates/`, `.agentlab/sources/`, and `.agentlab/outbox/` are the only
exception; they are
committed with the integration.

`agentlab status` shows `WORKTREE=repro` when the only uncommitted files are
generated repro or decision records. `clean` means nothing is uncommitted.

## 7. Session hygiene

`--reset-session` clears only that workstream's Pi session:

```bash
agentlab run <ws> --reset-session
agentlab pi <ws> --reset-session
```

Use it when a session is pinned to an unavailable model, or when a new task
requires a clean context.

## 8. Install, update, uninstall

```bash
agentlab install <domain> <target> <repo>   # add a pack; never overwrites
agentlab update                             # update the tool, then re-apply the pack here
agentlab update --no-pull                   # re-apply the pack only
agentlab uninstall                          # remove .agentlab from this repository
agentlab uninstall --force --yes            # also when worktrees still exist
```

`update` performs four steps:

1. `git pull --ff-only` on the tool repository (skipped when dirty or with
   `--no-pull`);
2. re-runs `install` with the domain and target recorded in `.agentlab/.pack`,
   adding only files that do not exist;
3. adds missing keys from the current target and domain packs to
   `.agentlab/target.env` and `.agentlab/domain.env`; existing values are not
   overwritten;
4. rebuilds `.agentlab/AGENTS.md`; if it differs, writes
   `.agentlab/AGENTS.md.new` and a diff instead of overwriting local edits.

`uninstall` removes `.agentlab/` and the generated root `AGENTS.md` pointer. It
keeps `agent/*` branches, `<repo>-wt/logs`, and the worker Pi profile.

## 9. Boundaries

`agentlab` never:

- edits `~/.pi/agent` (the daily Pi configuration);
- installs extensions or writes global Pi settings;
- modifies the target repository's source, build, or test layout by itself;
- pushes, merges protected branches, or submits cluster jobs.

## 10. Files written

| Path | Contents |
|---|---|
| `<repo>/.agentlab/reports/` | One report per workstream |
| `<repo>/.agentlab/RFC/` | Proposals awaiting a human |
| `<repo>/.agentlab/repro/` | Gate and run evidence |
| `<repo>-wt/<ws>/` | The worker's git worktree |
| `<repo>-wt/logs/` | One log per worker run |
| `<repo>-wt/sessions/` | Worker Pi sessions |
| `<repo>-wt/run/` | Detached-worker pid files |

## 11. Modes

`AGENTLAB_MODE` in `.agentlab/target.env`:

| Mode | Worker may write | Gate runs |
|---|---|---|
| `audit` | reports, RFCs, repro only | scope only |
| `worker` | its scope paths | scope + build + tests + verification |

`integration` and `release` are gate modes, not worker modes.
