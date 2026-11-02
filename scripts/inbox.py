#!/usr/bin/env python3
"""Attention inbox: show only items that need a human.

Reads the target repository's .agentlab state and the worker worktree logs.
Deterministic; no model calls.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import tickets
import workspace

CATEGORIES = ("pending", "review", "fyi")
PRIORITY = {"pending": "P1", "review": "P2", "fyi": "P3"}
DEFAULT_POLICY = {
    "need_decision": "pending",
    "rfc": "pending",
    "blocked": "pending",
    "gate_fail": "pending",
    "gate_unverified": "review",
    "report_ready": "review",
    "worker_failure": "pending",
    "ticket": "pending",
    "ticket_review": "review",
    "candidate": "pending",
    "outbox_failure": "pending",
}
ERROR_MARKERS = (
    "OpenAI API error",
    "API error",
    "Error:",
    "error:",
    "FAILED:",
    "worker made no commit",
    "pinned to an unavailable model",
    "Cannot read",
)


def repo_root() -> Path:
    out = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False
    )
    if out.returncode != 0:
        print("inbox: not inside a git repository", file=sys.stderr)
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
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] in "\"'" and value[-1] == value[0]:
            value = value[1:-1]
        values[key] = value
    return values


def policy_from_env(env: dict[str, str]) -> dict[str, str]:
    policy = dict(DEFAULT_POLICY)
    mapping = {
        "ATTENTION_NEED_DECISION": "need_decision",
        "ATTENTION_RFC": "rfc",
        "ATTENTION_BLOCKED": "blocked",
        "ATTENTION_GATE_FAIL": "gate_fail",
        "ATTENTION_GATE_UNVERIFIED": "gate_unverified",
        "ATTENTION_REPORT_READY": "report_ready",
        "ATTENTION_WORKER_FAILURE": "worker_failure",
        "ATTENTION_TICKET": "ticket",
        "ATTENTION_TICKET_REVIEW": "ticket_review",
        "ATTENTION_CANDIDATE": "candidate",
        "ATTENTION_OUTBOX_FAILED": "outbox_failure",
    }
    for key, kind in mapping.items():
        value = env.get(key, "").strip().lower()
        if value in CATEGORIES or value == "ignore":
            policy[kind] = value
    return policy


def fingerprint(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8", errors="replace")).hexdigest()[:16]


def short(text: str, limit: int = 96) -> str:
    text = re.sub(r"\s+", " ", text).strip()
    return text if len(text) <= limit else text[: limit - 1] + "…"


def heading(text: str) -> str:
    for line in text.splitlines():
        if line.startswith("#"):
            return short(line.lstrip("#").strip(), 80)
    return ""


def field(text: str, name: str) -> str:
    pattern = re.compile(r"^\s*" + re.escape(name) + r"\s*:\s*(.*)$", re.IGNORECASE | re.MULTILINE)
    match = pattern.search(text)
    return match.group(1).strip() if match else ""


def report_item(path: Path, policy: dict[str, str]) -> dict[str, object] | None:
    text = path.read_text(encoding="utf-8", errors="replace")
    status = field(text, "status").lower()
    kind = {"need_decision": "need_decision", "blocked": "blocked", "ready": "report_ready"}.get(status)
    if not kind:
        return None
    category = policy.get(kind, "pending")
    if category == "ignore":
        return None
    return {
        "id": f"report:{path.stem}",
        "kind": kind,
        "category": category,
        "title": heading(text) or path.stem,
        "detail": f"status={status} commit={field(text, 'commit') or '-'}",
        "at": field(text, "updated"),
        "path": str(path),
        "fingerprint": fingerprint(text),
    }


def rfc_item(path: Path, policy: dict[str, str]) -> dict[str, object] | None:
    text = path.read_text(encoding="utf-8", errors="replace")
    raw_status = field(text, "status").lower()
    # Older RFC templates write "proposed | approved | rejected (...)". Treat
    # the first word as the status.
    status = raw_status.split()[0] if raw_status.split() else ""
    if status != "proposed":
        return None
    category = policy.get("rfc", "pending")
    if category == "ignore":
        return None
    return {
        "id": f"rfc:{path.stem}",
        "kind": "rfc",
        "category": category,
        "title": heading(text) or path.stem,
        "detail": f"status={status}",
        "at": "",
        "path": str(path),
        "fingerprint": fingerprint(text),
    }


def latest_repro(repro_dir: Path, workstream: str) -> Path | None:
    if not repro_dir.is_dir():
        return None
    files = sorted(repro_dir.glob(f"{workstream}-*.json"), key=lambda p: p.name)
    return files[-1] if files else None


def gate_item(path: Path, workstream: str, policy: dict[str, str]) -> dict[str, object] | None:
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    status = str(record.get("gate_status", "")).lower()
    kind = "gate_fail" if status in ("fail", "failed") else "gate_unverified" if status == "unverified" else None
    if not kind:
        return None
    category = policy.get(kind, "pending")
    if category == "ignore":
        return None
    return {
        "id": f"gate:{workstream}:{path.name}",
        "kind": kind,
        "category": category,
        "title": f"{workstream} gate {status}",
        "detail": f"mode={record.get('gate_mode', '-')} commit={str(record.get('git_commit', ''))[:9] or '-'}",
        "at": record.get("time_utc", ""),
        "path": str(path),
        "fingerprint": fingerprint(path.read_text(encoding="utf-8", errors="replace")),
    }


def latest_log(wt_root: Path, workstream: str) -> Path | None:
    log_dir = wt_root / "logs"
    if not log_dir.is_dir():
        return None
    files = sorted(log_dir.glob(f"{workstream}-*.log"), key=lambda p: p.name)
    return files[-1] if files else None


def worker_item(path: Path, workstream: str, policy: dict[str, str]) -> dict[str, object] | None:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    error = ""
    for line in lines:
        stripped = line.strip()
        if stripped.startswith(ERROR_MARKERS):
            error = stripped
    if not error:
        return None
    category = policy.get("worker_failure", "pending")
    if category == "ignore":
        return None
    tail = "\n".join(lines[-200:])
    return {
        "id": f"worker:{workstream}:{path.name}",
        "kind": "worker_failure",
        "category": category,
        "title": f"{workstream} worker failed",
        "detail": short(error, 120),
        "at": "",
        "path": str(path),
        "fingerprint": fingerprint(tail),
    }


def ticket_items(agentlab: Path, policy: dict[str, str]) -> list[dict[str, object]]:
    items: list[dict[str, object]] = []
    directory = agentlab / "tickets"
    if not directory.is_dir():
        return items
    for path in sorted(directory.glob("*.json")):
        try:
            ticket = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        status = ticket.get("status")
        if status in ("proposed", "stale", "blocked"):
            kind = "ticket"
        elif status == "review":
            kind = "ticket_review"
        else:
            continue
        category = policy.get(kind, "pending")
        if category == "ignore":
            continue
        items.append({
            "id": f"ticket:{ticket.get('id', path.stem)}",
            "kind": kind,
            "category": category,
            "title": str(ticket.get("title", path.stem)),
            "detail": f"status={status} workstream={ticket.get('workstream', '-')} policy={ticket.get('policy_version', '-')}",
            "at": ticket.get("updated_at", ""),
            "path": str(path),
            "fingerprint": fingerprint(path.read_text(encoding="utf-8", errors="replace")),
        })
    return items


def candidate_items(agentlab: Path, policy: dict[str, str]) -> list[dict[str, object]]:
    items: list[dict[str, object]] = []
    directory = agentlab / "candidates"
    if not directory.is_dir():
        return items
    for path in sorted(directory.glob("*.json")):
        try:
            candidate = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if candidate.get("status") != "pending":
            continue
        category = policy.get("candidate", "pending")
        if category == "ignore":
            continue
        items.append({
            "id": f"candidate:{candidate.get('id', path.stem)}",
            "kind": "candidate",
            "category": category,
            "title": str(candidate.get("title", path.stem)),
            "detail": f"repo={candidate.get('repo', '-')} reason={candidate.get('reason', '-')} strength={candidate.get('strength', '-')}",
            "at": candidate.get("updated_at", ""),
            "path": str(path),
            "fingerprint": fingerprint(path.read_text(encoding="utf-8", errors="replace")),
        })
    return items


def outbox_items(agentlab: Path, policy: dict[str, str]) -> list[dict[str, object]]:
    items: list[dict[str, object]] = []
    directory = agentlab / "outbox"
    if not directory.is_dir():
        return items
    for path in sorted(directory.glob("*.json")):
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if record.get("status") != "failed":
            continue
        category = policy.get("outbox_failure", "pending")
        if category == "ignore":
            continue
        thread = record.get("thread") or {}
        items.append({
            "id": f"outbox:{record.get('id', path.stem)}",
            "kind": "outbox_failure",
            "category": category,
            "title": f"reply to {record.get('ticket', '?')} not sent",
            "detail": f"attempts={record.get('attempts', 0)} thread="
                      f"{thread.get('repo', '-')}#{thread.get('number', '-')} "
                      f"error={short(str(record.get('last_error', '')), 60)}",
            "at": record.get("updated_at", ""),
            "path": str(path),
            "fingerprint": fingerprint(path.read_text(encoding="utf-8", errors="replace")),
        })
    return items


def load_decisions(decisions_dir: Path) -> list[dict[str, object]]:
    records: list[dict[str, object]] = []
    if not decisions_dir.is_dir():
        return records
    for path in decisions_dir.glob("*.json"):
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(record.get("id"), str):
            records.append(record)
    records.sort(key=lambda r: str(r.get("at", "")))
    return records


def decided(items: list[dict[str, object]], records: list[dict[str, object]]) -> list[dict[str, object]]:
    """Drop items a human (or worker) already decided for their current fingerprint."""
    decided_pairs = {(str(r.get("id")), str(r.get("fingerprint"))) for r in records}
    return [i for i in items if (str(i["id"]), str(i["fingerprint"])) not in decided_pairs]


def annotate(items: list[dict[str, object]], records: list[dict[str, object]], agentlab: Path) -> None:
    """Attach the last decision and the ticket id (when one exists) to each item."""
    last: dict[str, dict[str, object]] = {}
    for record in records:
        last[str(record["id"])] = record
    ticket_dir = agentlab / "tickets"
    for item in items:
        record = last.get(str(item["id"]))
        item["decision"] = ({"decision": record.get("decision"), "at": record.get("at", ""),
                             "note": record.get("note", "")} if record else None)
        stem = str(item["id"]).split(":", 1)[-1]
        item["ticket"] = stem if (ticket_dir / f"{stem}.json").is_file() else None


def parse_time(value: str | None) -> str:
    """Normalise YYYY-MM-DD or ISO timestamps for lexicographic comparison."""
    value = (value or "").strip()
    if not value:
        return ""
    if len(value) == 10:
        return value + "T00:00:00"
    return value.replace("Z", "+00:00")


def collect(root: Path) -> tuple[dict[str, str], list[dict[str, object]]]:
    agentlab = root / ".agentlab"
    env = read_env(agentlab / "domain.env")
    env.update(read_env(agentlab / "target.env"))
    policy = policy_from_env(env)
    modules = env.get("MODULES", "").split()
    wt_root = Path(os.environ.get("WT_ROOT") or (root.parent / f"{root.name}-wt"))
    records = load_decisions(agentlab / "decisions")

    items: list[dict[str, object]] = []
    for path in sorted((agentlab / "reports").glob("*.md")):
        item = report_item(path, policy)
        if item:
            items.append(item)
    for path in sorted((agentlab / "RFC").glob("*.md")):
        item = rfc_item(path, policy)
        if item:
            items.append(item)
    items.extend(ticket_items(agentlab, policy))
    items.extend(candidate_items(agentlab, policy))
    items.extend(outbox_items(agentlab, policy))
    for ws in modules:
        path = latest_repro(agentlab / "repro", ws)
        if path:
            item = gate_item(path, ws, policy)
            if item:
                items.append(item)
        log = latest_log(wt_root, ws)
        if log:
            item = worker_item(log, ws, policy)
            if item:
                items.append(item)

    items = [i for i in items if i["category"] != "ignore"]
    annotate(items, records, agentlab)
    visible = decided(items, records)
    visible.sort(key=lambda i: (CATEGORIES.index(str(i["category"])), str(i["id"])))
    return policy, visible


def filter_items(items: list[dict[str, object]], categories: list[str], since: str) -> list[dict[str, object]]:
    """Apply --category and --since. Items without a timestamp survive --since."""
    cutoff = parse_time(since)
    chosen = [i for i in items if not categories or str(i["category"]) in categories]
    if not cutoff:
        return chosen
    return [i for i in chosen if not str(i.get("at", "")) or parse_time(str(i["at"])) >= cutoff]


DECIDE_HINT = "Decide: agentlab decide <id> --ack|--approve|--reject --note \"...\""


def print_categories(shown: list[dict[str, object]]) -> None:
    for category in CATEGORIES:
        group = [i for i in shown if i["category"] == category]
        if not group:
            continue
        print(f"{category} ({len(group)})")
        for item in group:
            print(f"  [{PRIORITY[category]}] {str(item['id']):<38} {str(item['kind']):<16} {item['title']}")
            if item["detail"]:
                print(f"       {item['detail']}")
        print()


def print_items(root: Path | str, policy: dict[str, str], items: list[dict[str, object]],
                show_all: bool, header: bool = True, hint: bool = True) -> None:
    shown = [i for i in items if show_all or i["category"] != "fyi"]
    if header:
        print(f"Attention Inbox — {root}")
        print("policy: " + " ".join(f"{k}={v}" for k, v in sorted(policy.items())))
        print()
    if not shown:
        if header:
            print("No items need attention.")
        return
    print_categories(shown)
    if hint:
        print(DECIDE_HINT)


def collect_workspace() -> tuple[list[dict[str, object]], dict[str, dict[str, str]], int]:
    """Read every registered target. Read-only: the registry is never written."""
    items: list[dict[str, object]] = []
    policies: dict[str, dict[str, str]] = {}
    targets = workspace.read_registry()
    if not targets:
        print(f"inbox: no targets registered in {workspace.registry_path()}; "
              f"run: agentlab targets add <repo>", file=sys.stderr)
        return items, policies, 0
    for target in targets:
        info = workspace.describe(target)
        if not info["configured"]:
            print(f"inbox: skipping {info['name']}: {info['path']} is {info['exists'] and 'not a target' or 'missing'}",
                  file=sys.stderr)
            continue
        name = info["target"] or info["name"]
        try:
            policy, found = collect(Path(info["path"]))
        except SystemExit as error:
            print(f"inbox: skipping {name}: {error}", file=sys.stderr)
            continue
        policies[name] = policy
        for item in found:
            item["target"] = name
            item["target_path"] = info["path"]
        items.extend(found)
    return items, policies, len(targets)


def command_inbox(args: argparse.Namespace) -> int:
    categories = [c.strip() for c in (args.category or "").split(",") if c.strip()]
    unknown = [c for c in categories if c not in CATEGORIES]
    if unknown:
        print(f"inbox: unknown category {unknown[0]}; expected {', '.join(CATEGORIES)}", file=sys.stderr)
        return 2

    if args.workspace:
        items, policies, registered = collect_workspace()
        if not registered:
            return 2
        items = filter_items(items, categories, args.since)
        items.sort(key=lambda i: (str(i.get("target", "")), CATEGORIES.index(str(i["category"])), str(i["id"])))
        if args.json:
            json.dump({"registry": str(workspace.registry_path()), "items": items},
                      sys.stdout, indent=2, ensure_ascii=False)
            print()
            return 0
        names: list[str] = []
        for item in items:
            if str(item.get("target")) not in names:
                names.append(str(item.get("target")))
        shown = [i for i in items if args.all or i["category"] != "fyi"]
        print(f"Attention Inbox — workspace: {registered} targets, {len(shown)} open items")
        if not shown:
            print()
            print("No items need attention.")
            return 0
        print("Decide inside the target: cd <target> && agentlab decide <id> ...")
        for name in names:
            group = [i for i in shown if str(i.get("target")) == name]
            if not group:
                continue
            print()
            print(f"== {name}  {group[0].get('target_path', '')}")
            print_items(group[0]["target_path"], policies.get(name, {}), group, True,
                        header=False, hint=False)
        return 0

    root = repo_root()
    if not (root / ".agentlab" / "domain.env").is_file():
        print("inbox: .agentlab/ not found; run: agentlab install <domain> <target> <repo>", file=sys.stderr)
        return 2
    policy, items = collect(root)
    items = filter_items(items, categories, args.since)
    if args.json:
        json.dump({"repo": str(root), "policy": policy, "items": items}, sys.stdout, indent=2, ensure_ascii=False)
        print()
    else:
        print_items(root, policy, items, args.all)
    return 0



def command_decisions(args: argparse.Namespace) -> int:
    """Read-only view over .agentlab/decisions/. Never writes state."""
    root = repo_root()
    records = load_decisions(root / ".agentlab" / "decisions")
    if args.kind:
        records = [r for r in records if str(r.get("kind", "")) == args.kind]
    if args.since:
        cutoff = parse_time(args.since)
        records = [r for r in records if parse_time(str(r.get("at", ""))) >= cutoff]
    records.reverse()
    if args.json:
        json.dump({"repo": str(root), "decisions": records}, sys.stdout, indent=2, ensure_ascii=False)
        print()
    elif not records:
        print("decisions: none recorded")
    else:
        for record in records:
            note = f"  {record['note']}" if record.get("note") else ""
            print(f"{str(record.get('at', '-'))[:19]:<19} {str(record.get('kind', '-')):<14} "
                  f"{str(record.get('decision', '-')):<12} {record.get('id')}{note}")
    return 0


def command_decide(args: argparse.Namespace) -> int:
    root = repo_root()
    agentlab = root / ".agentlab"
    if not (agentlab / "domain.env").is_file():
        print("decide: .agentlab/ not found", file=sys.stderr)
        return 2
    policy, items = collect(root)
    item = next((i for i in items if i["id"] == args.id), None)
    if not item:
        print(f"decide: no open item with id {args.id}", file=sys.stderr)
        return 2
    decision = "approved" if args.approve else "rejected" if args.reject else "acknowledged"

    if item["kind"] == "candidate":
        candidate_id = str(item["id"]).split(":", 1)[1]
        path = agentlab / "candidates" / f"{candidate_id}.json"
        try:
            candidate = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            print(f"decide: cannot read candidate {candidate_id}", file=sys.stderr)
            return 2
        if decision == "approved":
            if not args.workstream:
                print("decide: candidate approval requires --workstream <ws>", file=sys.stderr)
                return 2
            ticket_id = candidate_id
            try:
                thread = None
                if candidate.get("repo") and candidate.get("number"):
                    thread = {"kind": "github", "repo": str(candidate["repo"]),
                              "number": int(candidate["number"]), "url": str(candidate.get("url", ""))}
                tickets.create(
                    root, ticket_id, str(candidate.get("title", ticket_id)), args.workstream,
                    source="github", sender=str(candidate.get("sender", "unknown")),
                    strength=str(candidate.get("strength", "inferred")), rule="github",
                    reason=args.note or "approved from attention inbox", status="authorized",
                    thread=thread,
                )
            except ValueError as error:
                print(f"decide: {error}", file=sys.stderr)
                return 2
            candidate["status"] = "accepted"
            candidate["ticket"] = ticket_id
        elif decision == "rejected":
            candidate["status"] = "rejected"
            candidate["reason"] = args.note or "rejected from attention inbox"
        else:
            print("decide: a candidate requires --approve or --reject", file=sys.stderr)
            return 2
        candidate["decided_at"] = __import__("datetime").datetime.now(__import__("datetime").timezone.utc).isoformat()
        path.write_text(json.dumps(candidate, indent=2, ensure_ascii=False) + "\n")
    elif item["kind"] == "ticket":
        ticket_id = str(item["id"]).split(":", 1)[1]
        if decision == "approved":
            tickets.transition(root, tickets.load(root, ticket_id), "authorized",
                               args.note or "attention inbox approval", "human")
        elif decision == "rejected":
            tickets.transition(root, tickets.load(root, ticket_id), "rejected",
                               args.note or "attention inbox rejection", "human")
        else:
            print("decide: a ticket requires --approve or --reject", file=sys.stderr)
            return 2
    elif item["kind"] == "ticket_review" and decision != "acknowledged":
        print("decide: a ticket review requires --ack", file=sys.stderr)
        return 2

    if item["kind"] == "rfc" and decision in ("approved", "rejected"):
        path = Path(str(item["path"]))
        text = path.read_text(encoding="utf-8")
        updated = re.sub(r"(?im)^(\s*status\s*:\s*).*$", r"\1" + decision, text, count=1)
        if updated == text:
            print("decide: RFC has no Status field; not modified", file=sys.stderr)
            return 2
        path.write_text(updated)

    decisions_dir = agentlab / "decisions"
    decisions_dir.mkdir(parents=True, exist_ok=True)
    safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", args.id)[:120]
    record = {
        "id": args.id,
        "kind": item["kind"],
        "decision": decision,
        "note": args.note or "",
        "fingerprint": item["fingerprint"],
        "at": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).isoformat(),
        "path": item["path"],
    }
    (decisions_dir / f"{safe}.json").write_text(json.dumps(record, indent=2, ensure_ascii=False) + "\n")
    print(f"decided {args.id}: {decision}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="agentlab attention inbox")
    sub = parser.add_subparsers(dest="command", required=True)

    inbox = sub.add_parser("inbox", help="show items that need a human")
    inbox.add_argument("--json", action="store_true")
    inbox.add_argument("--all", action="store_true", help="include fyi items")
    inbox.add_argument("--category", help="comma list: pending,review,fyi")
    inbox.add_argument("--since", help="only items at or after this date (YYYY-MM-DD or ISO)")
    inbox.add_argument("--workspace", action="store_true",
                       help="one inbox across every target registered with agentlab targets")
    inbox.set_defaults(func=command_inbox)

    history = sub.add_parser("decisions", help="list recorded decisions (read-only)")
    history.add_argument("--json", action="store_true")
    history.add_argument("--kind", help="filter by item kind, e.g. candidate, ticket, rfc")
    history.add_argument("--since", help="only decisions at or after this date")
    history.set_defaults(func=command_decisions)

    decide = sub.add_parser("decide", help="record a decision for one item")
    decide.add_argument("id")
    group = decide.add_mutually_exclusive_group()
    group.add_argument("--approve", action="store_true")
    group.add_argument("--reject", action="store_true")
    decide.add_argument("--ack", action="store_true", help="acknowledge without changing an RFC")
    decide.add_argument("--workstream", help="workstream used when approving a candidate")
    decide.add_argument("--note", default="")
    decide.set_defaults(func=command_decide)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
