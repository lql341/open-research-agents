#!/usr/bin/env python3
"""Durable outbox for external replies.

Write before send: a record is persisted as `queued`, then `sending`, and only
becomes `sent` with a receipt after the channel confirms. Failed sends become
`retrying` with a backoff or `failed` after the last attempt, and are visible in
`agentlab status` and the inbox.

One Channel: GitHub issue/PR comments through the agent account (`GITHUB_CLI`).
Retries check for an existing identical comment first, so a retry never
duplicates a comment even if the previous attempt was cut off after the POST.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

TERMINAL = ("sent", "withdrawn")
BACKOFF_CAP = 3600
SCOPES = ("result", "question")


def now() -> str:
    return datetime.now(timezone.utc).isoformat()


def parse_time(value: str) -> datetime:
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return datetime.now(timezone.utc)


def repo_root() -> Path:
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False)
    if out.returncode != 0:
        print("outbox: not inside a git repository", file=sys.stderr)
        raise SystemExit(2)
    return Path(out.stdout.strip())


def read_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key, value = key.strip(), value.strip()
        if len(value) >= 2 and value[0] in "\"'" and value[-1] == value[0]:
            value = value[1:-1]
        values[key] = value
    return values


def github_cli(root: Path) -> str:
    if os.environ.get("GITHUB_CLI"):
        return os.environ["GITHUB_CLI"]
    env = read_env(root / ".agentlab" / "domain.env")
    env.update(read_env(root / ".agentlab" / "target.env"))
    return env.get("GITHUB_CLI", "gh")


def gh(root: Path, cli: str, args: list[str], stdin: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run([cli, *args], cwd=root, capture_output=True, text=True,
                          check=False, input=stdin)


def failure(out: subprocess.CompletedProcess) -> str:
    lines = (out.stderr or out.stdout or "").strip().splitlines()
    return lines[-1] if lines else "gh failed"


def outbox_dir(root: Path) -> Path:
    return root / ".agentlab" / "outbox"


def load_all(root: Path) -> list[dict]:
    records: list[dict] = []
    directory = outbox_dir(root)
    if not directory.is_dir():
        return records
    for path in sorted(directory.glob("*.json")):
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(record, dict) and record.get("id"):
            records.append(record)
    records.sort(key=lambda r: str(r.get("created_at", "")))
    return records


def load(root: Path, record_id: str) -> dict:
    path = outbox_dir(root) / f"{safe_id(record_id)}.json"
    if not path.is_file():
        print(f"outbox: no record {record_id}", file=sys.stderr)
        raise SystemExit(2)
    return json.loads(path.read_text(encoding="utf-8"))


def safe_id(record_id: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", record_id)[:120]


def save(root: Path, record: dict) -> None:
    directory = outbox_dir(root)
    directory.mkdir(parents=True, exist_ok=True)
    record["updated_at"] = now()
    (directory / f"{safe_id(record['id'])}.json").write_text(
        json.dumps(record, indent=2, ensure_ascii=False) + "\n")


def thread_from(value: str) -> dict:
    """Parse owner/repo#12 or an issue/PR URL into a thread reference."""
    match = re.search(r"([\w.-]+/[\w.-]+)#(\d+)", value) or \
        re.search(r"github\.com/([\w.-]+/[\w.-]+)/(?:issues|pull)/(\d+)", value)
    if not match:
        raise ValueError("thread must be owner/repo#number or a GitHub issue/PR url")
    repo, number = match.group(1), int(match.group(2))
    return {"kind": "github", "repo": repo, "number": number,
            "url": f"https://github.com/{repo}/issues/{number}"}


def ticket_thread(root: Path, ticket_id: str) -> dict | None:
    path = root / ".agentlab" / "tickets" / f"{ticket_id}.json"
    if not path.is_file():
        raise ValueError(f"no ticket {ticket_id}; a reply needs an authorized task")
    ticket = json.loads(path.read_text(encoding="utf-8"))
    thread = ticket.get("thread") or {}
    if thread.get("repo") and thread.get("number"):
        return {"kind": "github", "repo": thread["repo"], "number": int(thread["number"]),
                "url": thread.get("url", "")}
    return None


def command_add(args: argparse.Namespace) -> int:
    root = repo_root()
    try:
        thread = thread_from(args.thread) if args.thread else ticket_thread(root, args.ticket)
    except ValueError as error:
        print(f"outbox: {error}", file=sys.stderr)
        return 2
    if not thread:
        print("outbox: the ticket has no source thread; use --thread owner/repo#number", file=sys.stderr)
        return 2
    body = args.body.strip() if args.body else sys.stdin.read().strip()
    if not body:
        print("outbox: empty body", file=sys.stderr)
        return 2

    record_id = f"ob-{args.ticket}-{hashlib.sha256(body.encode('utf-8')).hexdigest()[:8]}"
    existing = load_all(root)
    if any(r["id"] == record_id for r in existing):
        print(f"outbox: {record_id} already queued")
        return 0
    # One reply per ticket/thread unless a new decision explicitly asks for another.
    previous = [r for r in existing if r.get("ticket") == args.ticket and r["status"] in ("queued", "sending", "sent")]
    if previous and not args.force:
        print(f"outbox: {args.ticket} already has {previous[0]['id']} ({previous[0]['status']}); "
              f"record a new decision and use --force for another reply", file=sys.stderr)
        return 2

    record = {
        "id": record_id,
        "ticket": args.ticket,
        "thread": thread,
        "body": body,
        "scope": args.scope,
        "status": "queued",
        "attempts": 0,
        "created_at": now(),
        "updated_at": now(),
        "next_attempt_at": "",
        "last_error": "",
        "receipt": None,
    }
    save(root, record)
    print(f"queued {record_id} for {thread['repo']}#{thread['number']}")
    return 0


def find_comment(root: Path, cli: str, thread: dict, body: str) -> dict | None:
    out = gh(root, cli, ["api", f"repos/{thread['repo']}/issues/{thread['number']}/comments?per_page=100"])
    if out.returncode != 0:
        return None
    try:
        comments = json.loads(out.stdout or "[]")
    except ValueError:
        return None
    if not isinstance(comments, list):
        return None
    for comment in comments:
        if str((comment or {}).get("body", "")).strip() == body.strip():
            return comment
    return None


def post_comment(root: Path, cli: str, thread: dict, body: str) -> tuple[dict, str]:
    out = gh(root, cli, ["api", "--method", "POST",
                         f"repos/{thread['repo']}/issues/{thread['number']}/comments",
                         "--input", "-"], stdin=json.dumps({"body": body}))
    if out.returncode != 0:
        return {}, failure(out)
    try:
        payload = json.loads(out.stdout or "{}")
    except ValueError:
        payload = {}
    return (payload if isinstance(payload, dict) else {}), ""


def receipt_for(payload: dict, thread: dict | None) -> dict:
    url = str(payload.get("html_url") or "")
    if not url and thread:
        url = str(thread.get("url") or "")
    return {"channel": "github", "at": now(),
            "comment_id": str(payload.get("id", "")), "url": url}


def send_one(root: Path, record: dict, thread: dict | None, max_attempts: int,
             backoff: int, force: bool) -> str:
    """Returns sent|waiting|failed|skipped."""
    if record["status"] in TERMINAL:
        return "skipped"
    if not thread:
        record["attempts"] += 1
        record["status"] = "failed"
        record["last_error"] = "no_thread: this reply has no GitHub thread"
        save(root, record)
        return "failed"
    if record.get("next_attempt_at") and not force:
        if parse_time(record["next_attempt_at"]) > datetime.now(timezone.utc):
            return "waiting"

    cli = github_cli(root)
    # Recovery: a previous attempt may have posted before we recorded a receipt.
    if record["attempts"] > 0 or record["status"] == "sending":
        found = find_comment(root, cli, thread, str(record.get("body", "")))
        if found is not None:
            record.update({"status": "sent", "last_error": "", "next_attempt_at": "",
                           "receipt": receipt_for(found, thread)})
            save(root, record)
            return "sent"

    # Write before send.
    record["status"] = "sending"
    save(root, record)
    payload, error = post_comment(root, cli, thread, str(record.get("body", "")))
    if not error:
        record.update({"status": "sent", "last_error": "", "next_attempt_at": "",
                       "receipt": receipt_for(payload, thread)})
        save(root, record)
        return "sent"

    record["attempts"] = int(record.get("attempts") or 0) + 1
    record["last_error"] = error
    if record["attempts"] >= max_attempts:
        record["status"] = "failed"
        record["next_attempt_at"] = ""
    else:
        delay = min(backoff * (2 ** (record["attempts"] - 1)), BACKOFF_CAP)
        record["status"] = "retrying"
        record["next_attempt_at"] = (datetime.now(timezone.utc) + timedelta(seconds=delay)).isoformat()
    save(root, record)
    return "failed" if record["status"] == "failed" else "waiting"


def command_send(args: argparse.Namespace) -> int:
    root = repo_root()
    records = [load(root, args.id)] if args.id else load_all(root)
    results: list[dict] = []
    for record in records:
        try:
            thread = record.get("thread") or ticket_thread(root, str(record.get("ticket", "")))
        except ValueError:
            thread = None
        outcome = send_one(root, record, thread, args.max_attempts, args.backoff, args.force)
        results.append({"id": record["id"], "ticket": record.get("ticket", ""),
                        "status": record["status"], "outcome": outcome,
                        "attempts": record.get("attempts", 0),
                        "last_error": record.get("last_error", "")})
    if args.json:
        json.dump({"results": results}, sys.stdout, indent=2, ensure_ascii=False)
        print()
    else:
        for row in results:
            note = f"  {row['last_error']}" if row["last_error"] else ""
            print(f"{row['id']:<32} {row['status']:<10} {row['outcome']}{note}")
    failures = [r for r in results if r["status"] == "failed"]
    for row in failures:
        print(f"outbox: {row['id']} failed; see agentlab inbox", file=sys.stderr)
    return 1 if failures else 0


def command_withdraw(args: argparse.Namespace) -> int:
    root = repo_root()
    record = load(root, args.id)
    if record["status"] == "sent":
        print(f"outbox: {args.id} was already sent; a receipt cannot be withdrawn", file=sys.stderr)
        return 2
    record["status"] = "withdrawn"
    record["last_error"] = args.reason or record.get("last_error", "")
    save(root, record)
    print(f"withdrew {args.id}")
    return 0


def command_list(args: argparse.Namespace) -> int:
    root = repo_root()
    records = load_all(root)
    if args.status:
        records = [r for r in records if r["status"] == args.status]
    counts: dict[str, int] = {}
    for record in records:
        counts[record["status"]] = counts.get(record["status"], 0) + 1
    if args.json:
        json.dump({"records": records, "counts": counts}, sys.stdout, indent=2, ensure_ascii=False)
        print()
    elif not records:
        print("outbox: empty")
    else:
        for record in records:
            thread = record.get("thread") or {}
            target = f"{thread.get('repo', '-')}#{thread.get('number', '-')}"
            note = f"  {record['last_error']}" if record.get("last_error") else ""
            print(f"{record['id']:<32} {record['status']:<10} {record.get('ticket', '-'):<20} "
                  f"{target} attempts={record.get('attempts', 0)}{note}")
        print("counts: " + " ".join(f"{k}={v}" for k, v in sorted(counts.items())))
    return 0


def command_show(args: argparse.Namespace) -> int:
    record = load(repo_root(), args.id)
    json.dump(record, sys.stdout, indent=2, ensure_ascii=False)
    print()
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="agentlab durable outbox")
    sub = parser.add_subparsers(dest="command", required=True)

    add = sub.add_parser("add", help="queue one reply (write before send)")
    add.add_argument("--ticket", required=True)
    add.add_argument("--body", help="reply text; stdin is used when omitted")
    add.add_argument("--thread", help="owner/repo#number; defaults to the ticket's source thread")
    add.add_argument("--scope", default="result", choices=SCOPES)
    add.add_argument("--force", action="store_true", help="allow a second reply to the same ticket")
    add.set_defaults(func=command_add)

    send = sub.add_parser("send", help="send queued or retrying records")
    send.add_argument("id", nargs="?")
    send.add_argument("--json", action="store_true")
    send.add_argument("--force", action="store_true", help="ignore the backoff timer")
    send.add_argument("--max-attempts", type=int, default=3)
    send.add_argument("--backoff", type=int, default=60, help="base backoff in seconds")
    send.set_defaults(func=command_send)

    listing = sub.add_parser("list", help="list outbox records")
    listing.add_argument("--json", action="store_true")
    listing.add_argument("--status")
    listing.set_defaults(func=command_list)

    show = sub.add_parser("show", help="print one record as JSON")
    show.add_argument("id")
    show.set_defaults(func=command_show)

    withdraw = sub.add_parser("withdraw", help="withdraw a record that was not sent")
    withdraw.add_argument("id")
    withdraw.add_argument("--reason", default="")
    withdraw.set_defaults(func=command_withdraw)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
