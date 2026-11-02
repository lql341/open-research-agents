#!/usr/bin/env python3
"""Ticket run coupling for `agentlab run <ws> --ticket <id>`.

`start` refuses a ticket that is not authorized, is stale, belongs to another
workstream, or is closed. `finish` moves a running ticket to `review` on success
and `blocked` on failure, and records the commit, report, session, and log.

This is the deterministic half of ticket execution: the worker never edits its
own ticket, and the ledger only changes through explicit transitions.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import tickets

# A human asking for a run is the authorization; everything else is refused.
RUNNABLE = ("authorized", "running", "review", "blocked", "ended")
REFUSAL = 3


def report_path(workstream: str) -> str:
    """The report lives in the worker worktree, so only the path is recorded."""
    return f".agentlab/reports/{workstream}.md"


def stale_refusal(ticket_id: str) -> int:
    print(f"ticket {ticket_id}: stale after a policy change; "
          f"human authorize is required before it can run", file=sys.stderr)
    return REFUSAL


def validate(root: Path, ticket: dict, args: argparse.Namespace, mark_stale: bool = True) -> int:
    """Return 0 when the ticket may run; print the refusal and return 3 otherwise."""
    if ticket.get("workstream") != args.workstream:
        print(f"ticket {args.ticket}: belongs to workstream {ticket.get('workstream')}, "
              f"not {args.workstream}", file=sys.stderr)
        return REFUSAL
    current, _ = tickets.policy_snapshot(root)
    if ticket.get("policy_version") != current:
        if mark_stale and ticket.get("status") != "stale":
            tickets.transition(root, ticket, "stale",
                               f"policy changed {ticket.get('policy_version')} -> {current}", "system")
        return stale_refusal(args.ticket)
    status = ticket.get("status")
    if status not in RUNNABLE:
        hint = ("authorize it first: agentlab ticket authorize " + args.ticket) \
            if status == "proposed" else "it is closed: agentlab ticket show " + args.ticket
        print(f"ticket {args.ticket}: cannot run from {status}; {hint}", file=sys.stderr)
        return REFUSAL
    return 0


def command_check(args: argparse.Namespace) -> int:
    """Validate without touching the ledger, so a refusal costs nothing."""
    root = tickets.repo_root()
    ticket = tickets.load(root, args.ticket)
    return validate(root, ticket, args, mark_stale=False)


def command_start(args: argparse.Namespace) -> int:
    root = tickets.repo_root()
    ticket = tickets.load(root, args.ticket)
    refused = validate(root, ticket, args)
    if refused:
        return refused
    status = ticket.get("status")
    if status != "running":
        tickets.transition(root, ticket, "running", args.reason or "worker started", "system")
    print(f"ticket {args.ticket}: running (policy {ticket.get('policy_version')})")
    return 0



def command_finish(args: argparse.Namespace) -> int:
    root = tickets.repo_root()
    path = root / ".agentlab" / "tickets" / f"{args.ticket}.json"
    if not path.is_file():
        print(f"ticket {args.ticket}: not found; leaving the workstream as is", file=sys.stderr)
        return 0
    ticket = json.loads(path.read_text(encoding="utf-8"))
    if ticket.get("status") != "running":
        print(f"ticket {args.ticket}: status {ticket.get('status')}; not touched by this run",
              file=sys.stderr)
        return 0

    target = "review" if args.rc == 0 else "blocked"
    reason = "worker finished" if args.rc == 0 else f"worker exit {args.rc}"
    runs = list(ticket.get("runs") or [])
    runs.append({
        "at": tickets.now(),
        "number": len(runs) + 1,
        "workstream": args.workstream,
        "status": target,
        "rc": args.rc,
        "commit": args.commit,
        "report": args.report or report_path(args.workstream),
        "session": args.session,
        "log": args.log,
        "reason": reason,
    })
    ticket["runs"] = runs
    ticket["last_run"] = runs[-1]
    ticket["updated_at"] = tickets.now()
    ticket.setdefault("history", []).append({
        "at": ticket["updated_at"], "from": "running", "to": target,
        "actor": "system", "reason": reason,
    })
    ticket["status"] = target
    if args.rc != 0:
        ticket["reason"] = reason
    tickets.save(root, ticket)
    print(f"ticket {args.ticket}: {target} (run {len(runs)} rc={args.rc})")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="agentlab ticket run coupling (internal)")
    sub = parser.add_subparsers(dest="command", required=True)

    check = sub.add_parser("check", help="validate without changing the ledger")
    check.add_argument("--ticket", required=True)
    check.add_argument("--workstream", required=True)
    check.add_argument("--reason", default="")
    check.set_defaults(func=command_check)

    start = sub.add_parser("start", help="validate the ticket and set it running")
    start.add_argument("--ticket", required=True)
    start.add_argument("--workstream", required=True)
    start.add_argument("--reason", default="")
    start.set_defaults(func=command_start)

    finish = sub.add_parser("finish", help="set review on success, blocked on failure")
    finish.add_argument("--ticket", required=True)
    finish.add_argument("--workstream", required=True)
    finish.add_argument("--rc", type=int, required=True)
    finish.add_argument("--commit", default="")
    finish.add_argument("--report", default="")
    finish.add_argument("--session", default="")
    finish.add_argument("--log", default="")
    finish.set_defaults(func=command_finish)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
