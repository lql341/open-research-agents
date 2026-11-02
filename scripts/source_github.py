#!/usr/bin/env python3
"""GitHub notification source (read-only intake).

Polls GitHub notifications through the authenticated `gh` CLI, or reads a saved
JSON fixture with `--input`. Notifications are paginated; a rate-limited or
partially failed poll keeps the last successful state. Each thread becomes one
candidate in `.agentlab/candidates/`; it does not create a ticket until a human
approves it.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

EXPLICIT_REASONS = {"mention", "review_requested", "assign", "team_mention"}
ADMITTED_REASONS = EXPLICIT_REASONS | {"comment", "ci_activity", "state_change", "subscribed"}
PAGE_SIZE = 100
MAX_PAGES = 50
RATE_LIMIT = re.compile(r"\b(403|429)\b|rate limit", re.IGNORECASE)
SUBJECT_URL = re.compile(r"api\.github\.com/repos/([^/]+/[^/]+)/(issues|pulls)/(\d+)")


def now() -> str:
    return datetime.now(timezone.utc).isoformat()


def repo_root() -> Path:
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False)
    if out.returncode != 0:
        print("source github: not inside a git repository", file=sys.stderr)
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


def target_env(root: Path) -> dict[str, str]:
    env = read_env(root / ".agentlab" / "domain.env")
    env.update(read_env(root / ".agentlab" / "target.env"))
    return env


def github_cli(root: Path) -> str:
    return os.environ.get("GITHUB_CLI") or target_env(root).get("GITHUB_CLI", "gh")


def resolve_repo(root: Path, explicit: str | None, cli: str) -> str:
    if explicit:
        return explicit
    configured = target_env(root).get("GITHUB_REPOSITORY")
    if configured:
        return configured
    out = subprocess.run(
        [cli, "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
        cwd=root, capture_output=True, text=True, check=False,
    )
    return out.stdout.strip() if out.returncode == 0 else ""


def identity(cli: str, cwd: Path) -> str:
    out = subprocess.run([cli, "api", "user", "--jq", ".login"],
                         cwd=cwd, capture_output=True, text=True, check=False)
    return out.stdout.strip() if out.returncode == 0 else "unknown"


def describe_failure(out: subprocess.CompletedProcess) -> str:
    lines = (out.stderr or out.stdout or "").strip().splitlines()
    message = lines[-1] if lines else "gh api failed"
    kind = "rate_limited" if RATE_LIMIT.search(message) else "gh_api_failed"
    return f"{kind}: {message}"


def load_fixture(path: str) -> list[dict]:
    payload = json.loads(Path(path).read_text(encoding="utf-8"))
    if isinstance(payload, dict):
        payload = payload.get("notifications", [])
    if not isinstance(payload, list):
        raise ValueError("--input must contain a notification list")
    return payload


def fetch_notifications(cli: str, cwd: Path, limit: int) -> tuple[list[dict], str]:
    """Read notifications page by page.

    Returns (notifications, error). Notifications from pages that succeeded are
    kept even when a later page fails, so a partial poll still records what it
    saw. error is "" when every page was read.
    """
    notifications: list[dict] = []
    for page in range(1, MAX_PAGES + 1):
        out = subprocess.run(
            [cli, "api", f"/notifications?all=true&per_page={PAGE_SIZE}&page={page}"],
            cwd=cwd, capture_output=True, text=True, check=False,
        )
        if out.returncode != 0:
            return notifications, describe_failure(out)
        try:
            batch = json.loads(out.stdout or "[]")
        except ValueError as error:
            return notifications, f"invalid_json: {error}"
        if not isinstance(batch, list):
            return notifications, "invalid_payload: gh api did not return a list"
        notifications.extend(batch)
        if len(batch) < PAGE_SIZE:
            return notifications, ""
        if limit and len(notifications) >= limit:
            return notifications, ""
    return notifications, f"pagination_cap: stopped after {MAX_PAGES} pages"


def html_url(api_url: str) -> str:
    if not api_url:
        return ""
    url = api_url.replace("api.github.com/repos/", "github.com/")
    return url.replace("/pulls/", "/pull/")


def strength_for(reason: str) -> str:
    return "explicit" if reason in EXPLICIT_REASONS else "inferred"


def resolve_actor(cli: str, cwd: Path, api_url: str, cache: dict[str, str]) -> str:
    """Best-effort actor for an issue/PR subject. GitHub notifications omit it."""
    match = SUBJECT_URL.search(api_url or "")
    if not match:
        return "unknown"
    path = f"repos/{match.group(1)}/{match.group(2)}/{match.group(3)}"
    if path in cache:
        return cache[path]
    out = subprocess.run([cli, "api", path], cwd=cwd, capture_output=True, text=True, check=False)
    actor = ""
    if out.returncode == 0:
        try:
            actor = str((json.loads(out.stdout or "{}").get("user") or {}).get("login") or "")
        except (ValueError, AttributeError):
            actor = ""
    cache[path] = actor or "unknown"
    return cache[path]


def candidate_from(notification: dict, repo: str) -> dict | None:
    if notification.get("repository", {}).get("full_name") not in (None, repo):
        return None
    reason = str(notification.get("reason", "subscribed"))
    if reason not in ADMITTED_REASONS:
        return None
    subject = notification.get("subject") or {}
    notification_id = str(notification.get("id", ""))
    updated = str(notification.get("updated_at", ""))
    if not notification_id or not updated:
        return None
    subject_api = str(subject.get("latest_comment_url") or subject.get("url") or "")
    number = SUBJECT_URL.search(subject_api)
    return {
        "id": f"gh-{notification_id}",
        "source": "github",
        "repo": repo,
        "thread_id": notification_id,
        "notification_id": notification_id,
        "number": int(number.group(3)) if number else None,
        "reason": reason,
        "subject_type": str(subject.get("type") or "Notification"),
        "title": str(subject.get("title") or "Untitled notification"),
        "url": html_url(subject_api),
        "subject_url": subject_api,
        "strength": strength_for(reason),
        "sender": "unknown",
        "status": "pending",
        "observed_at": now(),
        "updated_at": updated,
    }


def save_candidate(root: Path, candidate: dict) -> str:
    """Persist one thread. Returns created|updated|"" (unchanged).

    One candidate per thread: a poll that only bumps `updated_at` leaves the
    record alone, while a material change (title or subject url) re-opens it for
    attention and appends to `updates`.
    """
    directory = root / ".agentlab" / "candidates"
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{candidate['id']}.json"
    if not path.exists():
        path.write_text(json.dumps(candidate, indent=2, ensure_ascii=False) + "\n")
        return "created"
    try:
        existing = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        path.write_text(json.dumps(candidate, indent=2, ensure_ascii=False) + "\n")
        return "created"
    material = (existing.get("title"), existing.get("subject_url")) != (
        candidate["title"], candidate["subject_url"])
    if not material:
        existing["observed_at"] = candidate["observed_at"]
        existing["updated_at"] = max(str(existing.get("updated_at", "")), candidate["updated_at"])
        existing["reason"] = candidate["reason"] or existing.get("reason", "")
        path.write_text(json.dumps(existing, indent=2, ensure_ascii=False) + "\n")
        return ""
    candidate["first_seen"] = existing.get("first_seen") or existing.get("observed_at")
    candidate["updates"] = list(existing.get("updates") or []) + [{
        "at": candidate["observed_at"],
        "title": candidate["title"],
        "url": candidate["url"],
        "previous_title": existing.get("title"),
        "previous_url": existing.get("url"),
    }]
    path.write_text(json.dumps(candidate, indent=2, ensure_ascii=False) + "\n")
    return "updated"


def write_state(root: Path, repo: str, account: str, error: str, counts: dict[str, int],
                partial: bool = False) -> None:
    """Record poll health. A failed poll never overwrites the last good counts."""
    directory = root / ".agentlab" / "sources"
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / "github.json"
    state: dict = {}
    if path.is_file():
        try:
            state = json.loads(path.read_text(encoding="utf-8"))
        except ValueError:
            state = {}
    stamp = now()
    state.update({"source": "github", "repo": repo, "account": account,
                  "last_poll": stamp, "partial": partial})
    if error:
        state["ok"] = False
        state["last_error"] = error
        state["consecutive_failures"] = int(state.get("consecutive_failures") or 0) + 1
    else:
        state.update({"ok": True, "last_ok": stamp, "last_error": "",
                      "consecutive_failures": 0, **counts})
    path.write_text(json.dumps(state, indent=2, ensure_ascii=False) + "\n")


def command_poll(args: argparse.Namespace) -> int:
    root = repo_root()
    cli = github_cli(root)
    repo = resolve_repo(root, args.repo, cli)
    if not repo:
        print("source github: repository not configured; use --repo owner/name or GITHUB_REPOSITORY", file=sys.stderr)
        return 2

    error = ""
    if args.input:
        try:
            notifications = load_fixture(args.input)
        except (OSError, ValueError) as failure:
            print(f"source github: {failure}", file=sys.stderr)
            return 1
    else:
        notifications, error = fetch_notifications(cli, root, args.limit)
    if args.limit:
        notifications = notifications[: args.limit]

    account = "fixture" if args.input else identity(cli, root)
    actors: dict[str, str] = {}
    counts = {"fetched": len(notifications), "created": 0, "updated": 0, "skipped": 0}
    candidates: list[dict] = []
    for notification in notifications:
        candidate = candidate_from(notification, repo)
        if not candidate:
            counts["skipped"] += 1
            continue
        outcome = save_candidate(root, candidate)
        if outcome:
            # Resolve the actor only for records that need attention; fixtures
            # stay offline so tests do not depend on GitHub.
            if not args.input:
                candidate["sender"] = resolve_actor(cli, root, candidate["subject_url"], actors)
                path = root / ".agentlab" / "candidates" / f"{candidate['id']}.json"
                path.write_text(json.dumps(candidate, indent=2, ensure_ascii=False) + "\n")
            counts[outcome] += 1
            candidates.append(candidate)
        else:
            counts["skipped"] += 1

    write_state(root, repo, account, error, counts, partial=bool(error and candidates))
    result = {"repo": repo, "account": account, **counts, "candidates": candidates}
    if error:
        result["error"] = error
    if args.json:
        json.dump(result, sys.stdout, indent=2, ensure_ascii=False)
        print()
    else:
        print(f"github source: repo={repo} account={account} fetched={counts['fetched']} "
              f"created={counts['created']} updated={counts['updated']} skipped={counts['skipped']}")
        for candidate in candidates:
            print(f"  candidate:{candidate['id']}  {candidate['title']}")
            print(f"       reason={candidate['reason']} strength={candidate['strength']} {candidate['url']}")
        if not error and (counts["created"] or counts["updated"]):
            print("Review with: agentlab inbox")
            print("Approve with: agentlab decide candidate:<id> --approve --workstream <ws>")
    if error:
        print(f"github source: {error}; kept the last successful poll", file=sys.stderr)
    return 1 if error else 0


def command_status(args: argparse.Namespace) -> int:
    root = repo_root()
    state_path = root / ".agentlab" / "sources" / "github.json"
    state: dict = {}
    if state_path.is_file():
        try:
            state = json.loads(state_path.read_text(encoding="utf-8"))
        except ValueError:
            state = {}
    pending = 0
    directory = root / ".agentlab" / "candidates"
    if directory.is_dir():
        for path in directory.glob("*.json"):
            try:
                candidate = json.loads(path.read_text(encoding="utf-8"))
            except ValueError:
                continue
            if candidate.get("status") == "pending":
                pending += 1
    result = {"configured": bool(state), "cli": github_cli(root), **state, "pending_candidates": pending}
    if args.json:
        json.dump(result, sys.stdout, indent=2, ensure_ascii=False)
        print()
    else:
        health = "ok" if state.get("ok") else "failing" if state else "-"
        print(f"github source: repo={state.get('repo', '-')} account={state.get('account', '-')} "
              f"health={health} last_poll={state.get('last_poll', '-')} "
              f"last_ok={state.get('last_ok', '-')} failures={state.get('consecutive_failures', 0)} "
              f"pending_candidates={pending}")
        if state.get("last_error"):
            print(f"  last_error: {state['last_error']}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="agentlab GitHub source")
    sub = parser.add_subparsers(dest="command", required=True)
    github = sub.add_parser("github", help="GitHub notification source")
    gsub = github.add_subparsers(dest="github_command", required=True)

    poll = gsub.add_parser("poll", help="read notifications and create candidates")
    poll.add_argument("--repo", help="owner/name; defaults to GITHUB_REPOSITORY or gh repo view")
    poll.add_argument("--input", help="read notifications from a JSON fixture instead of gh")
    poll.add_argument("--limit", type=int, default=0, help="stop after N notifications (default: no limit)")
    poll.add_argument("--json", action="store_true")
    poll.set_defaults(func=command_poll)

    status = gsub.add_parser("status", help="show source state and last poll health")
    status.add_argument("--json", action="store_true")
    status.set_defaults(func=command_status)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
