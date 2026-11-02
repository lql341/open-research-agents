#!/usr/bin/env python3
"""Workspace registry: the targets one attention view may aggregate.

The registry is a plain list of target repository paths, one per line, so it is
diff-friendly and hand-editable. It is read-only metadata: the platform never
writes into a registered target from another target's run, and the inbox only
reads their `.agentlab/` state.

Default location: `$XDG_CONFIG_HOME/agentlab/targets`, override with
`AGENTLAB_TARGETS`.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path


class NotATarget(ValueError):
    pass


def registry_path() -> Path:
    explicit = os.environ.get("AGENTLAB_TARGETS")
    if explicit:
        return Path(explicit).expanduser()
    base = os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config")
    return Path(base) / "agentlab" / "targets"


def repo_name(path: Path) -> str:
    return path.name or str(path)


def describe(path: Path) -> dict:
    env = {}
    target_env = path / ".agentlab" / "target.env"
    if target_env.is_file():
        for raw in target_env.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            env[key.strip()] = value.strip().strip("\"'")
    return {
        "path": str(path),
        "name": repo_name(path),
        "target": env.get("TARGET", ""),
        "exists": path.is_dir(),
        "configured": (path / ".agentlab" / "domain.env").is_file(),
    }


def read_registry(strict: bool = False) -> list[Path]:
    """Registered target paths, in registration order, without duplicates."""
    path = registry_path()
    if not path.is_file():
        if strict:
            print(f"workspace: no registry at {path}; run: agentlab targets add <repo>", file=sys.stderr)
        return []
    seen: set[str] = set()
    targets: list[Path] = []
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        candidate = Path(line).expanduser()
        key = str(candidate.resolve()) if not candidate.is_absolute() else str(candidate)
        if key in seen:
            continue
        seen.add(key)
        targets.append(candidate)
    return targets


def write_registry(targets: list[Path]) -> None:
    path = registry_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    body = "".join(f"{t}\n" for t in targets)
    path.write_text("# agentlab workspace targets (one repository path per line)\n" + body)


def command_add(args: argparse.Namespace) -> int:
    path = Path(args.path or os.getcwd()).expanduser()
    resolved = path.resolve()
    if not (resolved / ".agentlab" / "domain.env").is_file():
        print(f"workspace: {resolved} is not an agentlab target (no .agentlab/domain.env)", file=sys.stderr)
        return 2
    targets = read_registry()
    if resolved in {t.resolve() for t in targets}:
        print(f"workspace: {resolved} is already registered")
        return 0
    targets.append(resolved)
    write_registry(targets)
    print(f"workspace: added {resolved} ({len(targets)} targets)")
    return 0


def command_remove(args: argparse.Namespace) -> int:
    resolved = Path(args.path).expanduser().resolve()
    targets = read_registry()
    kept = [t for t in targets if t.resolve() != resolved]
    if len(kept) == len(targets):
        print(f"workspace: {resolved} is not registered", file=sys.stderr)
        return 2
    write_registry(kept)
    print(f"workspace: removed {resolved} ({len(kept)} targets)")
    return 0


def command_list(args: argparse.Namespace) -> int:
    rows = [describe(t) for t in read_registry()]
    if args.json:
        json.dump({"registry": str(registry_path()), "targets": rows}, sys.stdout, indent=2, ensure_ascii=False)
        print()
        return 0
    print(f"workspace: {registry_path()}")
    if not rows:
        print("  no targets registered; add one with: agentlab targets add <repo>")
        return 0
    for row in rows:
        health = "ok" if row["configured"] else "missing .agentlab/domain.env" if row["exists"] else "missing path"
        print(f"  {row['name']:<20} {row['target'] or '-':<14} {health:<26} {row['path']}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="agentlab workspace registry")
    sub = parser.add_subparsers(dest="command", required=True)

    add = sub.add_parser("add", help="register a target repository")
    add.add_argument("path", nargs="?", help="default: the current directory")
    add.set_defaults(func=command_add)

    remove = sub.add_parser("remove", help="unregister a target repository")
    remove.add_argument("path")
    remove.set_defaults(func=command_remove)

    listing = sub.add_parser("list", help="list registered targets")
    listing.add_argument("--json", action="store_true")
    listing.set_defaults(func=command_list)
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
