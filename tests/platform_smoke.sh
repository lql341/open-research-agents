#!/usr/bin/env bash
# Platform smoke test: no model calls, no network.
# Copies the cfd-mini template into a temp git repo and exercises preflight/gate/scope.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
TARGET="$TMP/cfd-mini"

cp -R "$ROOT/tests/fixtures/mini-target" "$TARGET"
cd "$TARGET"
git init -q -b main
git add .
git commit -q -m "init cfd-mini"

pass=0
fail=0
check() { if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: $*"; fi; }

echo "== preflight"
if "$ROOT/platform/scripts/preflight.sh" spatial >/tmp/agentlab-preflight.log 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); cat /tmp/agentlab-preflight.log
fi

echo "== audit preflight"
if AGENTLAB_MODE=audit "$ROOT/platform/scripts/preflight.sh" spatial >/tmp/agentlab-preflight-audit.log 2>&1; then
  pass=$((pass+1))
else
  fail=$((fail+1)); cat /tmp/agentlab-preflight-audit.log
fi

echo "== audit gate (expect PASS=0)"
set +e
AGENTLAB_MODE=audit "$ROOT/platform/scripts/gate.sh" spatial >/tmp/agentlab-gate-audit.log 2>&1
rc=$?
set -e
[ "$rc" -eq 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "expected 0, got $rc"; tail -20 /tmp/agentlab-gate-audit.log; }
grep -q "GATE PASS (mode: audit" /tmp/agentlab-gate-audit.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "missing audit PASS"; }

echo "== worker gate (expect UNVERIFIED=2)"
set +e
"$ROOT/platform/scripts/gate.sh" spatial >/tmp/agentlab-gate.log 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "expected 2, got $rc"; tail -20 /tmp/agentlab-gate.log; }
grep -q "GATE UNVERIFIED" /tmp/agentlab-gate.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "missing GATE UNVERIFIED"; }

echo "== integration gate (expect UNVERIFIED=2)"
set +e
GATE_MODE=integration "$ROOT/platform/scripts/gate.sh" >/tmp/agentlab-gate-int.log 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "expected 2, got $rc"; tail -20 /tmp/agentlab-gate-int.log; }

echo "== scope check rejects out-of-scope file"
echo hack > core/hack.txt
set +e
"$ROOT/platform/scripts/scope_check.sh" spatial main >/tmp/agentlab-scope.log 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "scope check accepted an out-of-scope file"; }
grep -q "OUT OF SCOPE: core/hack.txt" /tmp/agentlab-scope.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "missing out-of-scope diagnostic"; }
rm -f core/hack.txt

echo "== generated repro records do not fail scope"
mkdir -p .agentlab/repro
printf '{}\n' > .agentlab/repro/spatial-manual.json
set +e
"$ROOT/platform/scripts/scope_check.sh" spatial main >/tmp/agentlab-scope-repro.log 2>&1
rc=$?
set -e
[ $rc -eq 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: untracked repro record failed scope"; cat /tmp/agentlab-scope-repro.log; }
rm -f .agentlab/repro/spatial-manual.json

echo "== agentlab CLI"
if "$ROOT/bin/agentlab" version >/tmp/agentlab-version.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab version"; cat /tmp/agentlab-version.log; fi
if "$ROOT/bin/agentlab" config >/tmp/agentlab-config.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab config"; fi
grep -q "pi.bin" /tmp/agentlab-config.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: agentlab config output"; }

if "$ROOT/bin/agentlab" status >/tmp/agentlab-status.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab status"; cat /tmp/agentlab-status.log; fi
grep -q "WORKSTREAM" /tmp/agentlab-status.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status header"; }

if "$ROOT/bin/agentlab" status --json >/tmp/agentlab-status.json 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab status --json"; fi
python3 -c "import json,sys; json.load(open('/tmp/agentlab-status.json'))" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status --json is not valid JSON"; }

if "$ROOT/bin/agentlab" doctor >/tmp/agentlab-doctor.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab doctor"; cat /tmp/agentlab-doctor.log; fi

if "$ROOT/bin/agentlab" --help >/tmp/agentlab-help.txt 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab --help"; fi
grep -q "Target repository" /tmp/agentlab-help.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: help does not explain target resolution"; }
grep -q "current git" /tmp/agentlab-help.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: help does not mention current git"; }

if "$ROOT/bin/agentlab" ticket --help >/tmp/agentlab-ticket-help.txt 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: ticket --help"; fi
grep -q "new" /tmp/agentlab-ticket-help.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket help missing commands"; }

# The CLI must pass a configured Pi profile only to its children.
TMP_PROFILE="$(mktemp -d)"
cat > "$TMP/agentlab-cli.toml" <<TOML
[pi]
bin = "$TMP/fake-pi-profile.sh"
profile = "$TMP_PROFILE"
TOML
cat > "$TMP/fake-pi-profile.sh" <<'SH'
#!/bin/sh
echo "PROFILE=${PI_CODING_AGENT_DIR:-unset}"
SH
chmod +x "$TMP/fake-pi-profile.sh"
if AGENTLAB_CONFIG="$TMP/agentlab-cli.toml" "$ROOT/bin/agentlab" run spatial >/tmp/agentlab-run.log 2>&1 || true; then :; fi
grep -q "PROFILE=$TMP_PROFILE" /tmp/agentlab-run.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: worker did not receive PI_CODING_AGENT_DIR"; tail -5 /tmp/agentlab-run.log; }
if [ -z "${PI_CODING_AGENT_DIR:-}" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: agentlab leaked PI_CODING_AGENT_DIR into the caller"; fi
rm -rf "$TMP_PROFILE"

echo "== install / update / uninstall lifecycle"
LIFE="$(mktemp -d)"
LIFE_REPO="$LIFE/repo"
export LIFE_REPO
# A clean repository with no pre-existing .agentlab: this exercises the
# install path rather than the "keep what is already there" path.
mkdir -p "$LIFE_REPO"
( cd "$LIFE_REPO" && git init -q -b main && echo "# lifecycle" > README.md \
  && git add . && git commit -q -m init ) >/dev/null

if "$ROOT/bin/agentlab" install cfd oneflow "$LIFE_REPO" >/tmp/agentlab-life-install.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: install"; cat /tmp/agentlab-life-install.log; fi
grep -q "installed domain=cfd target=oneflow" /tmp/agentlab-life-install.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: install did not report the pack"; }
[ -f "$LIFE_REPO/.agentlab/.pack" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: .agentlab/.pack missing"; }
[ -f "$LIFE_REPO/.agentlab/AGENTS.md" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: generated AGENTS.md missing"; }
grep -q "# --- target: oneflow ---" "$LIFE_REPO/.agentlab/AGENTS.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: target rules not merged"; }
[ -f "$LIFE_REPO/.agentlab/scope/spatial.txt" ] && { fail=$((fail+1)); echo "FAILED: domain scope survived a target-scoped install"; } || pass=$((pass+1))
[ -d "$LIFE_REPO/.agentlab/tickets" ] && [ -d "$LIFE_REPO/.agentlab/candidates" ] && [ -d "$LIFE_REPO/.agentlab/sources" ] && [ -d "$LIFE_REPO/.agentlab/decisions" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: install did not create inbox/ticket directories"; }

( cd "$LIFE_REPO" && sed -i.bak 's/^BASE_REF=dev/BASE_REF=main/' .agentlab/target.env && rm -f .agentlab/target.env.bak && git add -A && git commit -q -m install ) >/dev/null

# Second install must not add anything.
if "$ROOT/bin/agentlab" install cfd oneflow "$LIFE_REPO" >/tmp/agentlab-life-reinstall.log 2>&1; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: reinstall"; fi
grep -q "added " /tmp/agentlab-life-reinstall.log && { fail=$((fail+1)); echo "FAILED: reinstall added files"; } || pass=$((pass+1))

# update with no platform change reports up to date.
if ( cd "$LIFE_REPO" && "$ROOT/bin/agentlab" update --no-pull >/tmp/agentlab-life-update.log 2>&1 ); then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: update"; cat /tmp/agentlab-life-update.log; fi
grep -q "AGENTS.md is up to date" /tmp/agentlab-life-update.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: update did not compare AGENTS.md"; }

# update adds a missing env key without changing existing values.
python3 - <<'PYCHECK'
from pathlib import Path
import os
p=Path(os.environ['LIFE_REPO']) / '.agentlab' / 'target.env'
s=p.read_text()
p.write_text('\n'.join(line for line in s.splitlines() if not line.startswith('GITHUB_CLI='))+ '\n')
PYCHECK
if ( cd "$LIFE_REPO" && "$ROOT/bin/agentlab" update --no-pull >/tmp/agentlab-life-update-keys.log 2>&1 ); then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: update env merge"; cat /tmp/agentlab-life-update-keys.log; fi
grep -q '^GITHUB_CLI=gh-agent' "$LIFE_REPO/.agentlab/target.env" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: update did not restore GITHUB_CLI"; }
grep -q '^AGENTLAB_MODE=audit' "$LIFE_REPO/.agentlab/target.env" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: update changed an existing env value"; }

# uninstall removes the pack and the generated pointer.
if ( cd "$LIFE_REPO" && "$ROOT/bin/agentlab" uninstall --yes >/tmp/agentlab-life-uninstall.log 2>&1 ); then pass=$((pass+1)); else fail=$((fail+1)); echo "FAILED: uninstall"; cat /tmp/agentlab-life-uninstall.log; fi
[ -d "$LIFE_REPO/.agentlab" ] && { fail=$((fail+1)); echo "FAILED: .agentlab survived uninstall"; } || pass=$((pass+1))
[ -f "$LIFE_REPO/AGENTS.md" ] && { fail=$((fail+1)); echo "FAILED: generated AGENTS.md survived uninstall"; } || pass=$((pass+1))
# uninstall on a clean repo is a no-op success.
( cd "$LIFE_REPO" && "$ROOT/bin/agentlab" uninstall --yes >/dev/null 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: second uninstall should be a no-op"; }
rm -rf "$LIFE"

echo "== worker session guards"
SESS="$TMP/sess"
SESS_REPO="$SESS/repo"
WT="$SESS/wt"
mkdir -p "$SESS_REPO" "$WT/sessions" "$WT/logs"
cp -R "$ROOT/tests/fixtures/mini-target/." "$SESS_REPO/"
( cd "$SESS_REPO" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
cat > "$WT/sessions/2026-01-01T00-00-00-000Z_agentlab-spatial.jsonl" <<'JSONL'
{"type":"session","version":3,"id":"agentlab-spatial"}
{"type":"model_change","provider":"ghost","modelId":"gone-1"}
JSONL
cat > "$SESS/fake-pi.sh" <<'SH'
#!/bin/sh
if [ "$1" = "--list-models" ]; then
  printf 'provider  model                       context  max-out\n'
  printf 'real      good-model                  1M       8K\n'
  exit 0
fi
echo "fake pi ran"
exit 0
SH
chmod +x "$SESS/fake-pi.sh"

set +e
( cd "$SESS_REPO" && WT_ROOT="$WT" PI_BIN="$SESS/fake-pi.sh" "$ROOT/bin/agentlab" run spatial >/tmp/agentlab-pin.log 2>&1 )
rc=$?
set -e
[ $rc -eq 3 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: expected exit 3 for a session pinned to an unavailable model, got $rc"; tail -6 /tmp/agentlab-pin.log; }
grep -q "pinned to an unavailable model" /tmp/agentlab-pin.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no pin diagnostic"; }
grep -q -- "--reset-session" /tmp/agentlab-pin.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no reset hint"; }

set +e
( cd "$SESS_REPO" && WT_ROOT="$WT" PI_BIN="$SESS/fake-pi.sh" "$ROOT/bin/agentlab" run spatial --reset-session >/tmp/agentlab-reset.log 2>&1 )
rc=$?
set -e
[ $rc -ne 3 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: --reset-session still refused (exit 3)"; }
grep -q "cleared the spatial session history" /tmp/agentlab-reset.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: --reset-session did not clear the session"; }
ls "$WT/sessions"/*agentlab-spatial*.jsonl >/dev/null 2>&1 && { fail=$((fail+1)); echo "FAILED: session file survived --reset-session"; } || pass=$((pass+1))

echo "== an available pinned model is not rejected"
cat > "$WT/sessions/2026-01-02T00-00-00-000Z_agentlab-spatial.jsonl" <<'JSONL'
{"type":"session","version":3,"id":"agentlab-spatial"}
{"type":"model_change","provider":"real","modelId":"good-model"}
JSONL
set +e
( cd "$SESS_REPO" && WT_ROOT="$WT" PI_BIN="$SESS/fake-pi.sh" "$ROOT/bin/agentlab" run spatial >/tmp/agentlab-pin-ok.log 2>&1 )
rc=$?
set -e
[ $rc -ne 3 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: rejected an available model (false positive)"; tail -8 /tmp/agentlab-pin-ok.log; }
grep -q "pinned to an unavailable model" /tmp/agentlab-pin-ok.log && { fail=$((fail+1)); echo "FAILED: false-positive pin warning"; } || pass=$((pass+1))

echo "== status surfaces the last worker error"
printf 'preflight: ok\nOpenAI API error (400): model_not_found gpt-5.5\n' > "$WT/logs/spatial-20260101T000000Z.log"
( cd "$SESS_REPO" && WT_ROOT="$WT" "$ROOT/bin/agentlab" status >/tmp/agentlab-status-log.log 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status with logs"; }
grep -q "Recent worker logs" /tmp/agentlab-status-log.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status does not list worker logs"; }
grep -q "OpenAI API error" /tmp/agentlab-status-log.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status does not surface the worker error"; }

echo "== integrate refuses an untracked file"
printf 'scratch\n' > "$SESS_REPO/untracked.txt"
set +e
( cd "$SESS_REPO" && WT_ROOT="$WT" "$ROOT/bin/agentlab" integrate spatial >/tmp/agentlab-integrate-dirty.log 2>&1 )
rc=$?
set -e
[ $rc -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: integrate accepted an untracked file"; }
grep -q "working tree is dirty" /tmp/agentlab-integrate-dirty.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no dirty-tree diagnostic"; }
grep -q -- "--worktree" /tmp/agentlab-integrate-dirty.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no worktree hint"; }
rm -f "$SESS_REPO/untracked.txt"

echo "== attention inbox"
INBOX="$TMP/inbox"
INBOX_WT="$TMP/inbox-wt"
mkdir -p "$INBOX" "$INBOX_WT/logs"
cp -R "$ROOT/tests/fixtures/mini-target/." "$INBOX/"
( cd "$INBOX" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
cat > "$INBOX/.agentlab/reports/spatial.md" <<'REPORT'
# Report: spatial

status: need_decision
updated: 2026-11-01
commit: abc1234
REPORT
cat > "$INBOX/.agentlab/RFC/spatial-test.md" <<'RFC'
# RFC: test

Status: proposed | approved | rejected (only a human changes this)
RFC
cat > "$INBOX/.agentlab/repro/spatial-20261101T000000Z.json" <<'GATE'
{"gate_mode":"worker","gate_status":"unverified","git_commit":"abc1234","time_utc":"2026-11-01T00:00:00Z"}
GATE
printf 'preflight: ok\nOpenAI API error (400): model_not_found\n' > "$INBOX_WT/logs/spatial-20261101T000000Z.log"

set +e
( cd "$INBOX" && WT_ROOT="$INBOX_WT" "$ROOT/bin/agentlab" inbox --json >/tmp/agentlab-inbox.json 2>/tmp/agentlab-inbox.err )
rc=$?
set -e
[ $rc -eq 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox --json"; cat /tmp/agentlab-inbox.err; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox categories"; }
import json
d=json.load(open('/tmp/agentlab-inbox.json'))
items={i['id']:i for i in d['items']}
assert items['report:spatial']['category']=='pending'
assert items['rfc:spatial-test']['category']=='pending'
assert items['worker:spatial:spatial-20261101T000000Z.log']['category']=='pending'
assert items['gate:spatial:spatial-20261101T000000Z.json']['category']=='review'
PYCHECK

( cd "$INBOX" && WT_ROOT="$INBOX_WT" "$ROOT/bin/agentlab" inbox >/tmp/agentlab-inbox.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox text"; }
grep -q "pending (3)" /tmp/agentlab-inbox.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox pending count"; }
grep -q "review (1)" /tmp/agentlab-inbox.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox review count"; }

( cd "$INBOX" && WT_ROOT="$INBOX_WT" "$ROOT/bin/agentlab" decide report:spatial --ack --note "reviewed" >/tmp/agentlab-decide.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decide report"; }
( cd "$INBOX" && WT_ROOT="$INBOX_WT" "$ROOT/bin/agentlab" decide rfc:spatial-test --approve >/tmp/agentlab-decide-rfc.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decide rfc"; }
grep -qi "Status: approved" "$INBOX/.agentlab/RFC/spatial-test.md" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: RFC status not updated"; }
( cd "$INBOX" && WT_ROOT="$INBOX_WT" "$ROOT/bin/agentlab" inbox --json >/tmp/agentlab-inbox-after.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox after decide"; }
python3 - <<'PYCHECK2' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decided items still visible"; }
import json
ids={i['id'] for i in json.load(open('/tmp/agentlab-inbox-after.json'))['items']}
assert 'report:spatial' not in ids
assert 'rfc:spatial-test' not in ids
PYCHECK2
rm -rf "$INBOX" "$INBOX_WT"

echo "== ticket ledger"
TICKET="$TMP/ticket"
mkdir -p "$TICKET"
cp -R "$ROOT/tests/fixtures/mini-target/." "$TICKET/"
( cd "$TICKET" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null

( cd "$TICKET" && "$ROOT/bin/agentlab" ticket new t1 --title "Ticket test" --workstream spatial >/tmp/agentlab-ticket-new.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket new"; cat /tmp/agentlab-ticket-new.txt; }
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket show t1 --json >/tmp/agentlab-ticket.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket show"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket fields"; }
import json
t=json.load(open('/tmp/agentlab-ticket.json'))
assert t['status']=='proposed'
assert len(t['policy_version'])==16
assert t['scope_ref']=='.agentlab/scope/spatial.txt'
PYCHECK

( cd "$TICKET" && "$ROOT/bin/agentlab" inbox --json >/tmp/agentlab-ticket-inbox.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket inbox"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket inbox item"; }
import json
items={i['id']:i for i in json.load(open('/tmp/agentlab-ticket-inbox.json'))['items']}
assert items['ticket:t1']['category']=='pending'
assert items['ticket:t1']['kind']=='ticket'
PYCHECK

( cd "$TICKET" && "$ROOT/bin/agentlab" decide ticket:t1 --approve --note "approved" >/tmp/agentlab-ticket-approve.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket approve"; }
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket show t1 --json >/tmp/agentlab-ticket-authorized.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket show authorized"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket authorized"; }
import json
assert json.load(open('/tmp/agentlab-ticket-authorized.json'))['status']=='authorized'
PYCHECK

printf '\n# policy change\n' >> "$TICKET/.agentlab/scope/spatial.txt"
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket revalidate t1 >/tmp/agentlab-ticket-revalidate.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket revalidate"; }
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket show t1 --json >/tmp/agentlab-ticket-stale.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket show stale"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket stale"; }
import json
assert json.load(open('/tmp/agentlab-ticket-stale.json'))['status']=='stale'
PYCHECK
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket authorize t1 >/tmp/agentlab-ticket-reauth.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket reauthorize"; }
( cd "$TICKET" && "$ROOT/bin/agentlab" ticket set t1 running >/dev/null 2>&1 && "$ROOT/bin/agentlab" ticket set t1 review >/dev/null 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket review transition"; }
( cd "$TICKET" && "$ROOT/bin/agentlab" inbox --json >/tmp/agentlab-ticket-review.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket review inbox"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket review category"; }
import json
items={i['id']:i for i in json.load(open('/tmp/agentlab-ticket-review.json'))['items']}
assert items['ticket:t1']['category']=='review'
assert items['ticket:t1']['kind']=='ticket_review'
PYCHECK
rm -rf "$TICKET"

echo "== github source and candidate approval"
SOURCE="$TMP/source"
mkdir -p "$SOURCE"
cp -R "$ROOT/tests/fixtures/mini-target/." "$SOURCE/"
( cd "$SOURCE" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
( cd "$SOURCE" && "$ROOT/bin/agentlab" source github poll --input "$ROOT/tests/fixtures/github-notifications.json" --repo lql341/OneFLOW --json >/tmp/agentlab-source.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: source poll"; cat /tmp/agentlab-source.json; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: source candidates"; }
import json
r=json.load(open('/tmp/agentlab-source.json'))
assert r['created']==2
assert r['skipped']==1
ids={c['id'] for c in r['candidates']}
assert 'gh-1001' in ids
assert 'gh-1002' in ids
PYCHECK
( cd "$SOURCE" && "$ROOT/bin/agentlab" inbox --json >/tmp/agentlab-source-inbox.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: source inbox"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: candidate inbox item"; }
import json
items={i['id']:i for i in json.load(open('/tmp/agentlab-source-inbox.json'))['items']}
assert items['candidate:gh-1001']['category']=='pending'
assert items['candidate:gh-1002']['category']=='pending'
PYCHECK
( cd "$SOURCE" && "$ROOT/bin/agentlab" decide candidate:gh-1001 --approve --workstream spatial --note "accepted" >/tmp/agentlab-source-approve.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: candidate approve"; cat /tmp/agentlab-source-approve.txt; }
( cd "$SOURCE" && "$ROOT/bin/agentlab" ticket show gh-1001 --json >/tmp/agentlab-source-ticket.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: candidate ticket"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: candidate ticket state"; }
import json
t=json.load(open('/tmp/agentlab-source-ticket.json'))
assert t['status']=='authorized'
assert t['source']=='github'
assert t['strength']=='explicit'
PYCHECK
( cd "$SOURCE" && "$ROOT/bin/agentlab" decide candidate:gh-1002 --reject --note "not now" >/tmp/agentlab-source-reject.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: candidate reject"; }
( cd "$SOURCE" && "$ROOT/bin/agentlab" source github status --json >/tmp/agentlab-source-status.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: source status"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: source status count"; }
import json
r=json.load(open('/tmp/agentlab-source-status.json'))
assert r['pending_candidates']==0
PYCHECK
rm -rf "$SOURCE"

echo "== github source pagination, rate limits, candidate identity"
PAGED="$TMP/paged"
mkdir -p "$PAGED/bin"
cp -R "$ROOT/tests/fixtures/mini-target/." "$PAGED/"
( cd "$PAGED" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
cat > "$PAGED/bin/gh-fake" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
mode = os.environ.get('FAKE_GH_MODE', 'ok')
if args[:2] == ['api', 'user']:
    print('octobot')
    sys.exit(0)
if args[:1] != ['api']:
    sys.exit(1)
path = args[1]
if 'page=' not in path:
    print(json.dumps({'user': {'login': 'octobot'}}))
    sys.exit(0)
page = int(path.rsplit('page=', 1)[1])
if mode == '429' and page == 2:
    print('HTTP 429: rate limit exceeded', file=sys.stderr)
    sys.exit(1)
if page > 2:
    print('[]')
    sys.exit(0)
count = 100 if page == 1 else 50
items = []
for i in range(count):
    n = (page - 1) * 100 + i
    title = 'thread 0 retitled' if (mode == 'material' and n == 0) else 'thread %d' % n
    updated = '2026-11-03T01:00:00Z' if (mode == 'bump' and n == 0) else '2026-11-03T00:00:00Z'
    items.append({
        'id': str(3000 + n),
        'reason': 'mention' if n % 2 == 0 else 'subscribed',
        'updated_at': updated,
        'subject': {'title': title, 'type': 'Issue',
                    'url': 'https://api.github.com/repos/lql341/OneFLOW/issues/%d' % (n + 1)},
        'repository': {'full_name': 'lql341/OneFLOW'},
    })
print(json.dumps(items))
FAKE
chmod +x "$PAGED/bin/gh-fake"
poll_paged() { ( export GITHUB_CLI="$PAGED/bin/gh-fake"; export FAKE_GH_MODE="$1"; cd "$PAGED" && "$ROOT/bin/agentlab" source github poll --repo lql341/OneFLOW --json ); }

poll_paged ok >/tmp/agentlab-paged1.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: paged poll"; cat /tmp/agentlab-paged1.json; }
PAGED="$PAGED" python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: paged counts and actor"; }
import json, os
r = json.load(open('/tmp/agentlab-paged1.json'))
assert r['fetched'] == 150, r
assert r['created'] == 150, r['created']
assert r['updated'] == 0 and r['skipped'] == 0, r
first = r['candidates'][0]
assert all(c['sender'] == 'octobot' for c in r['candidates']), first
assert first['id'] == 'gh-3000' and first['number'] == 1, first
assert os.path.isdir(os.path.join(os.environ['PAGED'], '.agentlab/candidates'))
PYCHECK

poll_paged bump >/tmp/agentlab-paged2.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: repeat poll"; cat /tmp/agentlab-paged2.json; }
PAGED="$PAGED" python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: repeat poll duplicated a candidate"; }
import json, os
r = json.load(open('/tmp/agentlab-paged2.json'))
assert r['created'] == 0 and r['updated'] == 0 and r['skipped'] == 150, r
files = os.listdir(os.path.join(os.environ['PAGED'], '.agentlab/candidates'))
assert len(files) == 150, len(files)
PYCHECK

cp "$PAGED/.agentlab/sources/github.json" /tmp/agentlab-paged-before.json
rc=0
poll_paged 429 >/tmp/agentlab-paged3.json 2>/tmp/agentlab-paged3.err || rc=$?
[ "$rc" -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: rate-limited poll should exit non-zero"; }
grep -q rate_limited /tmp/agentlab-paged3.err && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: rate limit not reported"; cat /tmp/agentlab-paged3.err; }
( cd "$PAGED" && "$ROOT/bin/agentlab" source github status --json >/tmp/agentlab-paged-status.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: paged source status"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: rate limit did not keep the last successful poll"; }
import json
s = json.load(open('/tmp/agentlab-paged-status.json'))
before = json.load(open('/tmp/agentlab-paged-before.json'))
assert s['ok'] is False, s
assert s['consecutive_failures'] == 1, s
assert 'rate_limited' in s['last_error'], s
for key in ('last_ok', 'fetched', 'created', 'updated', 'skipped'):
    assert s[key] == before[key], (key, s[key], before[key])
assert s['last_poll'] > before['last_poll'], s
PYCHECK

poll_paged material >/tmp/agentlab-paged4.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: material update poll"; cat /tmp/agentlab-paged4.json; }
PAGED="$PAGED" python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a material update did not reopen the candidate"; }
import json, os
r = json.load(open('/tmp/agentlab-paged4.json'))
assert r['created'] == 0 and r['updated'] == 1 and r['skipped'] == 149, r
record = json.load(open(os.path.join(os.environ['PAGED'], '.agentlab/candidates/gh-3000.json')))
assert record['status'] == 'pending', record
assert record['title'] == 'thread 0 retitled', record
assert record['first_seen'] and record['updates'], record
assert record['updates'][0]['previous_title'] == 'thread 0', record['updates']
PYCHECK

( cd "$PAGED" && "$ROOT/bin/agentlab" inbox --category pending --since 2020-01-01 --json >/tmp/agentlab-paged-inbox.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox filters"; cat /tmp/agentlab-paged-inbox.json; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox filter result"; }
import json
items = [i for i in json.load(open('/tmp/agentlab-paged-inbox.json'))['items'] if i['kind'] == 'candidate']
assert len(items) == 150, len(items)
assert all(i['category'] == 'pending' for i in items)
assert all(i['decision'] is None for i in items)
assert items[0]['ticket'] is None, items[0]
PYCHECK
( cd "$PAGED" && "$ROOT/bin/agentlab" inbox --category review --json >/tmp/agentlab-paged-review.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox category filter"; }
( cd "$PAGED" && "$ROOT/bin/agentlab" inbox --since 2100-01-01 --json >/tmp/agentlab-paged-future.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox since filter"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox filters leaked items"; }
import json
for name in ('review', 'future'):
    items = [i for i in json.load(open('/tmp/agentlab-paged-%s.json' % name))['items'] if i['kind'] == 'candidate']
    assert items == [], (name, items[:1])
PYCHECK
( cd "$PAGED" && "$ROOT/bin/agentlab" inbox --category nope >/tmp/agentlab-paged-bad.txt 2>&1 ) && { fail=$((fail+1)); echo "FAILED: unknown --category accepted"; } || pass=$((pass+1))

( cd "$PAGED" && "$ROOT/bin/agentlab" decide candidate:gh-3000 --approve --workstream spatial --note "take it" >/tmp/agentlab-paged-approve.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: paged candidate approve"; cat /tmp/agentlab-paged-approve.txt; }
( cd "$PAGED" && "$ROOT/bin/agentlab" inbox --all --json >/tmp/agentlab-paged-decided.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox after approve"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: approved candidate still in the inbox"; }
import json
r = json.load(open('/tmp/agentlab-paged-decided.json'))
assert 'candidate:gh-3000' not in {i['id'] for i in r['items']}
PYCHECK
( cd "$PAGED" && "$ROOT/bin/agentlab" decisions --kind candidate --json >/tmp/agentlab-paged-decisions.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decisions view"; cat /tmp/agentlab-paged-decisions.json; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decision record content"; }
import json
records = json.load(open('/tmp/agentlab-paged-decisions.json'))['decisions']
assert len(records) == 1, records
assert records[0]['id'] == 'candidate:gh-3000', records[0]
assert records[0]['decision'] == 'approved', records[0]
PYCHECK
rm -rf "$PAGED"

echo "== outbox: write before send, receipts, retry without duplicates"
OUTBOX="$TMP/outbox"
export OUTBOX_DIR="$OUTBOX"
export OUTBOX_LOG="$TMP/gh.log"
mkdir -p "$OUTBOX/bin"
cp -R "$ROOT/tests/fixtures/mini-target/." "$OUTBOX/"
( cd "$OUTBOX" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
cat > "$OUTBOX/bin/gh-fake" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
mode = os.environ.get('FAKE_GH_MODE', 'ok')
log = os.environ['FAKE_GH_LOG']
body = os.environ.get('FAKE_GH_BODY', '')


def note(entry):
    with open(log, 'a') as handle:
        handle.write(entry + '\n')


if args[:2] == ['api', 'user']:
    print('octobot')
    sys.exit(0)
if args[:1] != ['api']:
    sys.exit(1)
rest = args[1:]
method = 'GET'
if rest[:1] == ['--method']:
    method = rest[1]
    rest = rest[2:]
path = rest[0]
if method == 'POST':
    payload = json.load(sys.stdin)
    note('POST %s' % payload.get('body', ''))
    if mode == 'fail':
        print('HTTP 502: bad gateway', file=sys.stderr)
        sys.exit(1)
    print(json.dumps({'id': 9001,
                      'html_url': 'https://github.com/lql341/OneFLOW/issues/12#issuecomment-9001'}))
    sys.exit(0)
if path.endswith('/comments?per_page=100'):
    note('GET %s' % path)
    print(json.dumps([{'id': 9001, 'body': body}] if mode == 'present' else []))
    sys.exit(0)
print(json.dumps({'user': {'login': 'octobot'}}))
FAKE
chmod +x "$OUTBOX/bin/gh-fake"
gh_outbox() { ( export GITHUB_CLI="$OUTBOX/bin/gh-fake" FAKE_GH_LOG="$OUTBOX_LOG"; cd "$OUTBOX" && "$ROOT/bin/agentlab" "$@" ); }
posts() { grep -c '^POST' "$OUTBOX_LOG" 2>/dev/null || true; }

gh_outbox source github poll --input "$ROOT/tests/fixtures/github-notifications.json" --repo lql341/OneFLOW >/tmp/agentlab-outbox-poll.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox source poll"; cat /tmp/agentlab-outbox-poll.txt; }
gh_outbox decide candidate:gh-1001 --approve --workstream spatial --note "take it" >/tmp/agentlab-outbox-approve.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox candidate approve"; cat /tmp/agentlab-outbox-approve.txt; }
gh_outbox ticket show gh-1001 --json >/tmp/agentlab-outbox-ticket.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox ticket show"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: approval did not keep the source thread"; }
import json
t = json.load(open('/tmp/agentlab-outbox-ticket.json'))
assert t['thread'] == {'kind': 'github', 'repo': 'lql341/OneFLOW', 'number': 12,
                       'url': 'https://github.com/lql341/OneFLOW/issues/12'}, t.get('thread')
PYCHECK

gh_outbox outbox add --ticket gh-1001 --body "Spatial gate passed; report attached." >/tmp/agentlab-outbox-add.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox add"; cat /tmp/agentlab-outbox-add.txt; }
rc=0
gh_outbox outbox add --ticket gh-1001 --body "Second reply without a new decision." >/tmp/agentlab-outbox-add2.txt 2>&1 || rc=$?
[ "$rc" -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a second reply per ticket was accepted"; }
gh_outbox outbox add --ticket gh-1001 --body "Spatial gate passed; report attached." >/tmp/agentlab-outbox-add3.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox add is not idempotent"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: duplicate outbox record"; }
import glob, json, os
records = [json.load(open(p)) for p in glob.glob(os.environ['OUTBOX_DIR'] + '/.agentlab/outbox/*.json')]
assert len(records) == 1, [r['id'] for r in records]
assert records[0]['status'] == 'queued', records[0]
PYCHECK

gh_outbox outbox send >/tmp/agentlab-outbox-send.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox send"; cat /tmp/agentlab-outbox-send.txt; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: receipt missing or duplicate comment"; }
import glob, json, os
log = open(os.environ['OUTBOX_LOG']).read().splitlines()
assert len([l for l in log if l.startswith('POST')]) == 1, log
record = json.load(open(glob.glob(os.environ['OUTBOX_DIR'] + '/.agentlab/outbox/*.json')[0]))
assert record['status'] == 'sent', record
assert record['receipt']['comment_id'] == '9001', record['receipt']
assert record['receipt']['channel'] == 'github', record['receipt']
PYCHECK

# A retry after a lost receipt must find the existing comment instead of posting again.
python3 - <<'PYCHECK'
import glob, json, os
path = glob.glob(os.environ['OUTBOX_DIR'] + '/.agentlab/outbox/*.json')[0]
record = json.load(open(path))
record.update({'status': 'sending', 'receipt': None, 'attempts': 1})
open(path, 'w').write(json.dumps(record, indent=2) + '\n')
PYCHECK
( export GITHUB_CLI="$OUTBOX/bin/gh-fake" FAKE_GH_LOG="$OUTBOX_LOG" FAKE_GH_MODE=present
  export FAKE_GH_BODY="Spatial gate passed; report attached."
  cd "$OUTBOX" && "$ROOT/bin/agentlab" outbox send ) >/tmp/agentlab-outbox-recover.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: receipt recovery"; cat /tmp/agentlab-outbox-recover.txt; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a retry duplicated the comment"; }
import glob, json, os
log = open(os.environ['OUTBOX_LOG']).read().splitlines()
assert len([l for l in log if l.startswith('POST')]) == 1, log
assert any(l.startswith('GET') for l in log), log
record = json.load(open(glob.glob(os.environ['OUTBOX_DIR'] + '/.agentlab/outbox/*.json')[0]))
assert record['status'] == 'sent' and record['receipt']['comment_id'] == '9001', record
PYCHECK

# A hard failure stops at the attempt limit and needs a human.
gh_outbox outbox add --ticket gh-1001 --body "Retry me." --force >/tmp/agentlab-outbox-add4.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: forced second reply refused"; cat /tmp/agentlab-outbox-add4.txt; }
rc=0
( export GITHUB_CLI="$OUTBOX/bin/gh-fake" FAKE_GH_LOG="$OUTBOX_LOG" FAKE_GH_MODE=fail
  cd "$OUTBOX" && "$ROOT/bin/agentlab" outbox send --max-attempts 1 ) >/tmp/agentlab-outbox-fail.txt 2>&1 || rc=$?
[ "$rc" -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a failed send exited 0"; }
gh_outbox outbox list --status failed --json >/tmp/agentlab-outbox-failed.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox list --status"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: failed record content"; }
import json
records = json.load(open('/tmp/agentlab-outbox-failed.json'))['records']
assert len(records) == 1, records
assert records[0]['attempts'] == 1, records[0]
assert 'bad gateway' in records[0]['last_error'], records[0]
PYCHECK
gh_outbox status --json >/tmp/agentlab-outbox-status.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: status with outbox"; }
gh_outbox inbox --category pending --json >/tmp/agentlab-outbox-inbox.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: inbox with outbox"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a failed send is not visible in status/inbox"; }
import json
status = json.load(open('/tmp/agentlab-outbox-status.json'))
assert status['outbox'].get('failed') == 1, status['outbox']
assert status['outbox'].get('sent') == 1, status['outbox']
items = [i for i in json.load(open('/tmp/agentlab-outbox-inbox.json'))['items'] if i['kind'] == 'outbox_failure']
assert len(items) == 1, items
assert items[0]['id'].startswith('outbox:ob-gh-1001-'), items[0]
PYCHECK
gh_outbox decide "$(python3 -c 'import json; print([i["id"] for i in json.load(open("/tmp/agentlab-outbox-inbox.json"))["items"] if i["kind"] == "outbox_failure"][0])')" --ack --note "will retry manually" >/tmp/agentlab-outbox-ack.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: outbox failure ack"; cat /tmp/agentlab-outbox-ack.txt; }
gh_outbox outbox withdraw "$(python3 -c 'import json; print(json.load(open("/tmp/agentlab-outbox-failed.json"))["records"][0]["id"])')" --reason "thread moved" >/tmp/agentlab-outbox-withdraw.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: withdraw a failed record"; cat /tmp/agentlab-outbox-withdraw.txt; }
gh_outbox outbox send >/tmp/agentlab-outbox-after-withdraw.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: send after withdraw"; }
gh_outbox outbox list --json >/tmp/agentlab-outbox-final.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: final outbox list"; }
python3 - <<'PYTEST' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: withdrawn record was sent"; }
import json, os
records = json.load(open('/tmp/agentlab-outbox-final.json'))['records']
by_body = {r['body']: r for r in records}
assert by_body['Retry me.']['status'] == 'withdrawn', by_body['Retry me.']
assert by_body['Spatial gate passed; report attached.']['status'] == 'sent'
assert len([l for l in open(os.environ['OUTBOX_LOG']).read().splitlines() if l.startswith('POST')]) == 2
PYTEST
rm -rf "$OUTBOX"

echo "== ticket execution: authorization, staleness, review/blocked, resume"
TRUN="$TMP/ticket-run"
export TRUN_DIR="$TRUN"
mkdir -p "$TRUN/bin"
cp -R "$ROOT/tests/fixtures/mini-target/." "$TRUN/"
( cd "$TRUN" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null
export FAKE_PI_ARGS="$TMP/fake-pi-args.txt"
cat > "$TRUN/bin/fake-pi.sh" <<'SH'
#!/bin/sh
case "$1" in
  --list-models)
    printf 'provider  model   context  max-out\n'
    printf 'real      good-model  1M   8K\n'
    exit 0 ;;
esac
echo "$@" > "${FAKE_PI_ARGS:-/tmp/fake-pi-args.txt}"
if [ "${FAKE_PI_COMMIT:-1}" = "1" ]; then
  mkdir -p modules/spatial .agentlab/reports
  echo "work by fake pi" >> modules/spatial/fake.cpp
  printf 'status: ready\ncommit: fake\n' > .agentlab/reports/spatial.md
  git add modules/spatial/fake.cpp .agentlab/reports/spatial.md
  git commit -q -m "worker: fake change"
fi
exit "${FAKE_PI_RC:-0}"
SH
chmod +x "$TRUN/bin/fake-pi.sh"
run_ticket() { ( cd "$TRUN" && WT_ROOT="$TMP/ticket-run-wt" PI_BIN="$TRUN/bin/fake-pi.sh" "$ROOT/bin/agentlab" run spatial "$@" ); }

( cd "$TRUN" && "$ROOT/bin/agentlab" ticket new tr-proposed --title "not authorized" --workstream spatial >/tmp/agentlab-tr-new.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: ticket new for run"; cat /tmp/agentlab-tr-new.txt; }
rc=0
run_ticket --ticket tr-proposed >/tmp/agentlab-tr-proposed.log 2>&1 || rc=$?
[ "$rc" -eq 3 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: an unauthorized ticket ran (exit $rc)"; tail -6 /tmp/agentlab-tr-proposed.log; }
grep -q "agentlab ticket authorize tr-proposed" /tmp/agentlab-tr-proposed.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no authorize hint"; }
[ ! -d "$TMP/ticket-run-wt/spatial" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a refused ticket still created a worktree"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: refused ticket changed state"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-proposed.json'))
assert t['status'] == 'proposed', t['status']
assert not t.get('runs'), t.get('runs')
PYCHECK

( cd "$TRUN" && "$ROOT/bin/agentlab" ticket new tr-run --title "run me" --workstream spatial >/dev/null 2>&1 && "$ROOT/bin/agentlab" ticket authorize tr-run >/tmp/agentlab-tr-auth.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: authorize tr-run"; cat /tmp/agentlab-tr-auth.txt; }
run_ticket --ticket tr-run >/tmp/agentlab-tr-ok.log 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: authorized ticket run"; tail -10 /tmp/agentlab-tr-ok.log; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a successful run did not produce review with a record"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-run.json'))
assert t['status'] == 'review', t['status']
run = t['last_run']
assert run['rc'] == 0 and run['status'] == 'review', run
assert run['commit'] and run['commit'] != 'none', run
assert run['session'] == 'agentlab-spatial-tr-run', run
assert run['log'].endswith('.log'), run
assert run['report'] == '.agentlab/reports/spatial.md', run
assert [h['to'] for h in t['history']][-2:] == ['running', 'review'], t['history']
assert len(t['history']) == 4, t['history']
PYCHECK
grep -q -- "--session-id agentlab-spatial-tr-run" "$FAKE_PI_ARGS" && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the worker did not get a per-ticket session"; cat "$FAKE_PI_ARGS"; }
grep -q "ticket=tr-run" /tmp/agentlab-tr-ok.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the run did not report its ticket"; }
grep -q "ticket tr-run: review" /tmp/agentlab-tr-ok.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the ticket outcome was not recorded"; }

# A follow-up run from review keeps the same ticket and session, and appends a run.
run_ticket --ticket tr-run >/tmp/agentlab-tr-rerun.log 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: follow-up run from review"; tail -8 /tmp/agentlab-tr-rerun.log; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the follow-up did not append a run"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-run.json'))
assert len(t['runs']) == 2, t['runs']
assert {r['session'] for r in t['runs']} == {'agentlab-spatial-tr-run'}, t['runs']
assert t['status'] == 'review'
assert [h['to'] for h in t['history']][-2:] == ['running', 'review'], t['history']
assert [h['actor'] for h in t['history'][-2:]] == ['system', 'system'], t['history']
PYCHECK

# A worker failure blocks the ticket instead of asking for review.
( cd "$TRUN" && "$ROOT/bin/agentlab" ticket new tr-fail --title "fail me" --workstream spatial >/dev/null 2>&1 && "$ROOT/bin/agentlab" ticket authorize tr-fail >/dev/null 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: prepare tr-fail"; }
rc=0
( cd "$TRUN" && WT_ROOT="$TMP/ticket-run-wt" PI_BIN="$TRUN/bin/fake-pi.sh" FAKE_PI_RC=1 "$ROOT/bin/agentlab" run spatial --ticket tr-fail ) >/tmp/agentlab-tr-fail.log 2>&1 || rc=$?
[ "$rc" -ne 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a failing worker exited 0"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a worker failure did not block the ticket"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-fail.json'))
assert t['status'] == 'blocked', t['status']
assert t['last_run']['rc'] == 1, t['last_run']
PYCHECK

# A policy change makes an authorized ticket stale; a stale ticket cannot start.
( cd "$TRUN" && "$ROOT/bin/agentlab" ticket new tr-stale --title "stale me" --workstream spatial >/dev/null 2>&1 && "$ROOT/bin/agentlab" ticket authorize tr-stale >/dev/null 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: prepare tr-stale"; }
echo "# policy change" >> "$TRUN/.agentlab/AGENTS.md"
rc=0
run_ticket --ticket tr-stale >/tmp/agentlab-tr-stale.log 2>&1 || rc=$?
[ "$rc" -eq 3 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a stale ticket started (exit $rc)"; tail -6 /tmp/agentlab-tr-stale.log; }
grep -q "stale after a policy change" /tmp/agentlab-tr-stale.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no stale diagnostic"; tail -4 /tmp/agentlab-tr-stale.log; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a stale ticket changed state or ran"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-stale.json'))
assert t['status'] == 'authorized', t['status']
assert not t.get('runs'), t.get('runs')
PYCHECK
( cd "$TRUN" && "$ROOT/bin/agentlab" ticket revalidate tr-stale >/tmp/agentlab-tr-revalidate.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: revalidate tr-stale"; cat /tmp/agentlab-tr-revalidate.txt; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: revalidate did not mark the ticket stale"; }
import json, os
t = json.load(open(os.environ['TRUN_DIR'] + '/.agentlab/tickets/tr-stale.json'))
assert t['status'] == 'stale', t['status']
PYCHECK

# TICKET_REQUIRED=1 refuses a manual run; the default keeps the manual flow.
( cd "$TRUN" && printf 'TICKET_REQUIRED=1\n' >> .agentlab/target.env )
rc=0
run_ticket >/tmp/agentlab-tr-required.log 2>&1 || rc=$?
[ "$rc" -eq 5 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: TICKET_REQUIRED=1 did not refuse (exit $rc)"; tail -5 /tmp/agentlab-tr-required.log; }
grep -q -- "--ticket" /tmp/agentlab-tr-required.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no --ticket hint"; }
{ grep -v '^TICKET_REQUIRED=1$' "$TRUN/.agentlab/target.env" || true; } > "$TMP/target.env.trim"
mv "$TMP/target.env.trim" "$TRUN/.agentlab/target.env"
rc=0
run_ticket >/tmp/agentlab-tr-manual.log 2>&1 || rc=$?
[ "$rc" -eq 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the default manual flow broke (exit $rc)"; tail -8 /tmp/agentlab-tr-manual.log; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a manual run touched a ticket"; }
import glob, json, os
for path in glob.glob(os.environ['TRUN_DIR'] + '/.agentlab/tickets/*.json'):
    t = json.load(open(path))
    assert t['status'] in ('proposed', 'review', 'blocked', 'stale'), (path, t['status'])
PYCHECK
rm -rf "$TRUN" "$TMP/ticket-run-wt"

echo "== workspace: one inbox across targets, read-only"
WS="$TMP/ws"
mkdir -p "$WS/a" "$WS/b" "$WS/notatarget"
cp -R "$ROOT/tests/fixtures/mini-target/." "$WS/a/"
cp -R "$ROOT/tests/fixtures/mini-target/." "$WS/b/"
for repo in a b; do ( cd "$WS/$repo" && git init -q -b main && git add -A && git commit -q -m init ) >/dev/null; done
export AGENTLAB_TARGETS="$WS/targets.txt"
export WS_DIR="$WS"
printf 'status: need_decision\ncommit: abc123\ndecision needed: which formulation?\n' > "$WS/a/.agentlab/reports/spatial.md"
( cd "$WS/b" && "$ROOT/bin/agentlab" source github poll --input "$ROOT/tests/fixtures/github-notifications.json" --repo lql341/OneFLOW >/dev/null 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace source poll in b"; }

( cd "$WS/a" && "$ROOT/bin/agentlab" targets add >/tmp/agentlab-ws-add-a.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: targets add a"; cat /tmp/agentlab-ws-add-a.txt; }
( cd "$WS/b" && "$ROOT/bin/agentlab" targets add >/tmp/agentlab-ws-add-b.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: targets add b"; cat /tmp/agentlab-ws-add-b.txt; }
( cd "$WS/a" && "$ROOT/bin/agentlab" targets add >/tmp/agentlab-ws-add-dup.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a duplicate targets add was refused"; cat /tmp/agentlab-ws-add-dup.txt; }
grep -q "already registered" /tmp/agentlab-ws-add-dup.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no duplicate diagnostic"; }
rc=0
( cd "$WS" && "$ROOT/bin/agentlab" targets add "$WS/notatarget" ) >/tmp/agentlab-ws-add-bad.txt 2>&1 || rc=$?
[ "$rc" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a non-target was registered (exit $rc)"; }
"$ROOT/bin/agentlab" targets list --json >/tmp/agentlab-ws-list.json 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: targets list"; cat /tmp/agentlab-ws-list.json; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: registry content"; }
import json, os
r = json.load(open('/tmp/agentlab-ws-list.json'))
names = sorted(t['name'] for t in r['targets'])
assert names == ['a', 'b'], names
assert all(t['configured'] for t in r['targets']), r['targets']
assert r['registry'].endswith('targets.txt'), r['registry']
PYCHECK

before_a="$(cd "$WS/a" && git status --porcelain | md5 -q 2>/dev/null || git status --porcelain | md5sum)"
before_b="$(cd "$WS/b" && git status --porcelain | md5 -q 2>/dev/null || git status --porcelain | md5sum)"
before_head_b="$(cd "$WS/b" && git rev-parse HEAD)"
export HEAD_B="$before_head_b"
before_registry="$(md5 -q "$WS/targets.txt" 2>/dev/null || md5sum "$WS/targets.txt")"

( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace --json >/tmp/agentlab-ws-inbox.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace inbox"; cat /tmp/agentlab-ws-inbox.json; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the workspace inbox did not aggregate both targets"; }
import json
r = json.load(open('/tmp/agentlab-ws-inbox.json'))
items = {i['id']: i for i in r['items']}
assert 'report:spatial' in items, list(items)
assert items['report:spatial']['target'] == 'a', items['report:spatial']['target']
assert items['candidate:gh-1001']['target'] == 'b', items['candidate:gh-1001']['target']
assert items['candidate:gh-1002']['target'] == 'b'
assert items['candidate:gh-1001']['target_path'].endswith('/ws/b'), items['candidate:gh-1001']['target_path']
PYCHECK
( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace >/tmp/agentlab-ws-inbox.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace inbox text"; cat /tmp/agentlab-ws-inbox.txt; }
grep -q "^== a " /tmp/agentlab-ws-inbox.txt && grep -q "^== b " /tmp/agentlab-ws-inbox.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace output is not grouped by target"; cat /tmp/agentlab-ws-inbox.txt; }
grep -q "report:spatial" /tmp/agentlab-ws-inbox.txt && grep -q "candidate:gh-1001" /tmp/agentlab-ws-inbox.txt && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace text lost an item"; }

( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace --category review --json >/tmp/agentlab-ws-cat.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace --category"; }
( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace --since 2100-01-01 --json >/tmp/agentlab-ws-since.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace --since"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace filters leaked items"; }
import json
kinds = [i['kind'] for i in json.load(open('/tmp/agentlab-ws-cat.json'))['items']]
assert kinds == [], kinds
items = {i['id']: i for i in json.load(open('/tmp/agentlab-ws-since.json'))['items']}
assert 'candidate:gh-1001' not in items, list(items)
assert 'report:spatial' in items, list(items)  # no timestamp: kept
PYCHECK

# A decision in one target does not hide the same-looking item in another.
( cd "$WS/a" && "$ROOT/bin/agentlab" decide report:spatial --ack --note "decided in a" >/tmp/agentlab-ws-decide.txt 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: decide in a"; cat /tmp/agentlab-ws-decide.txt; }
( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace --json >/tmp/agentlab-ws-inbox2.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace inbox after decide"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: per-target decisions are not isolated"; }
import json, os
ids = {i['id'] for i in json.load(open('/tmp/agentlab-ws-inbox2.json'))['items']}
assert 'report:spatial' not in ids, ids
assert 'candidate:gh-1001' in ids, ids
a_decisions = os.listdir(os.environ['WS_DIR'] + '/a/.agentlab/decisions')
b_dir = os.environ['WS_DIR'] + '/b/.agentlab/decisions'
b_decisions = os.listdir(b_dir) if os.path.isdir(b_dir) else []
assert len(a_decisions) == 1, a_decisions
assert b_decisions in ([], ['.gitkeep']), b_decisions
PYCHECK

# Reading the workspace must not write into any target.
after_a="$(cd "$WS/a" && git status --porcelain | md5 -q 2>/dev/null || git status --porcelain | md5sum)"
after_b="$(cd "$WS/b" && git status --porcelain | md5 -q 2>/dev/null || git status --porcelain | md5sum)"
after_head_b="$(cd "$WS/b" && git rev-parse HEAD)"
after_registry="$(md5 -q "$WS/targets.txt" 2>/dev/null || md5sum "$WS/targets.txt")"
[ "$before_b" = "$after_b" ] && [ "$before_head_b" = "$after_head_b" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the workspace inbox changed target b"; }
[ "$before_registry" = "$after_registry" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: the workspace inbox rewrote the registry"; }

# A worker in a cannot commit into b.
cat > "$WS/fake-pi.sh" <<'SH'
#!/bin/sh
case "$1" in --list-models) printf 'provider  model   context  max-out\n'; printf 'real      good-model  1M   8K\n'; exit 0 ;; esac
mkdir -p modules/spatial .agentlab/reports
echo "work" >> modules/spatial/fake.cpp
echo "status: ready" > .agentlab/reports/spatial.md
git add modules/spatial/fake.cpp .agentlab/reports/spatial.md
git commit -q -m "worker: fake change"
exit 0
SH
chmod +x "$WS/fake-pi.sh"
( cd "$WS/a" && WT_ROOT="$WS/wt-a" PI_BIN="$WS/fake-pi.sh" "$ROOT/bin/agentlab" run spatial >/tmp/agentlab-ws-run.log 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: worker in target a"; tail -6 /tmp/agentlab-ws-run.log; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a worker in target a reached target b"; }
import os, subprocess
ws = os.environ['WS_DIR']
def head(repo):
    return subprocess.run(['git', '-C', os.path.join(ws, repo), 'rev-parse', 'HEAD'],
                          capture_output=True, text=True).stdout.strip()
assert head('b') == os.environ['HEAD_B'], (head('b'), os.environ['HEAD_B'])
log = subprocess.run(['git', '-C', os.path.join(ws, 'b'), 'log', '--oneline'],
                     capture_output=True, text=True).stdout.splitlines()
assert len(log) == 1, log
PYCHECK

"$ROOT/bin/agentlab" targets remove "$WS/b" >/tmp/agentlab-ws-remove.txt 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: targets remove"; cat /tmp/agentlab-ws-remove.txt; }
( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace --json >/tmp/agentlab-ws-inbox3.json 2>&1 ) && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: workspace inbox after remove"; }
python3 - <<'PYCHECK' && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: a removed target is still aggregated"; }
import json
items = json.load(open('/tmp/agentlab-ws-inbox3.json'))['items']
assert {i['target'] for i in items} <= {'a'}, {i['target'] for i in items}
PYCHECK
rc=0
"$ROOT/bin/agentlab" targets remove "$WS/b" >/tmp/agentlab-ws-remove2.txt 2>&1 || rc=$?
[ "$rc" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: removing an unregistered target exited $rc"; }
rm -f "$WS/targets.txt"
rc=0
( cd "$WS/a" && "$ROOT/bin/agentlab" inbox --workspace ) >/tmp/agentlab-ws-empty.log 2>&1 || rc=$?
[ "$rc" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: an empty registry exited $rc"; }
grep -q "targets add" /tmp/agentlab-ws-empty.log && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAILED: no registry hint"; }
unset AGENTLAB_TARGETS
rm -rf "$WS"

echo "----"
echo "smoke: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
