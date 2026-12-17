#!/usr/bin/env bash
# Exercise independent BEAM processes. The fake Codex helper never uses a network.
set -euo pipefail
cd "$(dirname "$0")/.."
# Resolve the active runtime before isolating the CLI's data directory.
# Otherwise a mise shim can try to build Erlang again under the test root.
otp_bin="$(erl +S 2:2 -noshell -eval 'io:put_chars(filename:join(code:root_dir(), "bin")), halt().')"
export MISE_DATA_DIR="${MISE_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/mise}"
work="$(mktemp -d /tmp/norn-cli-XXXXXXXX)"
export NORN_HOME="$work/runtime" XDG_DATA_HOME="$work/data" NORN_FIXTURE="$PWD/test/fixtures/codex_helper.exs"
export PATH="$work:$otp_bin:$PATH"
cat > "$work/codex" <<'SH'
#!/bin/sh
exec elixir --erl "+S 2:2" "$NORN_FIXTURE" "${NORN_TEST_MODE:-smoke}"
SH
chmod +x "$work/codex"
test "$(command -v codex)" = "$work/codex"
mkdir "$work/project"
mkdir -m 700 "$NORN_HOME"
mkdir -p "$work/skills/fixture"
printf '{"defaults":{"skill_dirs":["%s/skills"]}}\n' "$work" > "$NORN_HOME/config.json"
cat > "$work/skills/fixture/SKILL.md" <<'SKILL'
---
name: fixture
description: >
  Project workflow using a test adapter.
---
Use the fixture instructions.
[Layout guide](layout.md)
SKILL
printf 'A verified layout guide.' > "$work/skills/fixture/layout.md"
./norn skills match 'fixture layout' | grep -q '"guide":"layout.md"'
test "$(./norn skills match --no-skills 'fixture layout')" = '[]'
printf "Norn" > "$work/project/a.md"
./norn memory put global language "Plain text"
./norn memory put project workflow "Use fixtures" --workspace "$work/project"
./norn memory list --workspace "$work/project" | python3 -c '
import sys, json
assert {n["key"] for n in json.load(sys.stdin)} == {"language", "workflow"}'
./norn memory forget global language
test "$(./norn memory list)" = '[]'
trap './norn stop >/dev/null 2>&1 || true' EXIT
# A first background prompt starts its own service and appears in both clients.
queued="$(./norn submit --name 'Queued from CLI' --mode read --workspace "$work/project" --provider codex --model fixture 'fixture layout read a.md')"
background="$(python3 -c 'import json, sys; d=json.load(sys.stdin); assert d["run"]; print(d["session"])' <<< "$queued")"
test "$(./norn watch "$background")" = Norn
./norn graph | python3 -c '
import json, sys
row, = json.load(sys.stdin)
assert row["id"] == sys.argv[1] and row["name"] == "Queued from CLI"
' "$background"
./norn session close "$background"
./norn start
session="$(./norn session new --provider codex --model fixture --workspace "$work/project")"
./norn doctor --service --json | python3 -c '
import sys, json
d = json.load(sys.stdin)
assert d["config"] == "loaded" and d["programs"]["codex"] and d["session"] is None'
./norn doctor --session "$session" --json | python3 -c '
import sys, json
s = json.load(sys.stdin)["session"]
assert s["workspace"] == "local" and s["grants"]["read_file"] == "auto"
assert s["skills"] == 1 and "create_file" not in s["grants"]'
./norn submit --session "$session" "fixture layout read a.md"
test "$(./norn watch "$session")" = Norn
./norn stats "$session" | grep -q '"read_file":1'
./norn context "$session" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert 0 < data["context"]["bytes"] <= data["limits"]["context"]
assert data["usage"]["totals"]["total_tokens"] == 30
assert "history" not in data and "tools" not in data'
./norn transcript "$session" | python3 -c '
import json, sys
p = json.load(sys.stdin)
assert p["turns"] == 1 and p["before"] is None
assert [m["role"] for m in p["messages"]] == ["user","assistant"]'
./norn session info "$session" --recent | grep -q '"history_window"'
next="$(./norn handoff "$session" codex model-b --turn 1)"
./norn graph | python3 -c '
import json, sys
original, copy = json.load(sys.stdin)
assert original["workspace"] and not copy["workspace"]
assert copy["parent"] == original["id"] and copy["relation"] == "handoff"
assert not {"title", "history", "root", "approval"}.intersection(original)'
./norn session info "$next" | python3 -c '
import json, sys
copy = json.load(sys.stdin)
assert copy["mode"] == "chat" and copy["environment"] is None
assert copy["tools"] == [] and copy["skills"] == [] and copy["usage"]["reports"] == 0
assert [m["role"] for m in copy["history"]] == ["user","assistant"]'
./norn session close "$next" > /dev/null
./norn stop
for i in {1..100}; do
  if [ ! -S "$NORN_HOME/norn.sock" ]; then break; fi
  sleep 0.05
done
./norn start
./norn session info "$session" | python3 -c '
import json,sys
s=json.load(sys.stdin)
assert s["history"][-1]["content"]=="Norn" and s["usage"]["totals"]["total_tokens"]==30
assert s["history"][0]["content"]=="fixture layout read a.md"
assert not s["tools"] and s["environment"] is None
assert "verified layout guide" not in json.dumps(s["history"])
'
test "$(printf 'line one\nline two\n' | ./norn ask --ephemeral --provider codex --model fixture --workspace "$work/project")" = Norn
test "$(printf 'line one\nline two\n' | ./norn ask --provider codex --model fixture --workspace "$work/project")" = Norn
source_id="$(./norn history)"
test -n "$source_id"
if ./norn ask --ephemeral --provider codex --model fixture --context-bytes 1 "must fail" > "$work/out" 2>"$work/err"; then
  echo "Failed query exited successfully" >&2
  exit 1
fi
test ! -s "$work/out"
grep -q "context_limit" "$work/err"
NORN_TEST_MODE=tui python3 test/tui_smoke.py "$work/project" "$source_id"
touch -d '40 days ago' "$NORN_HOME/history/$source_id.jsonl"
./norn history prune --days 30 | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert not r["applied"] and r["bytes"] > 0 and r["ids"] == [sys.argv[1]]' "$source_id"
test -f "$NORN_HOME/history/$source_id.jsonl"
./norn history prune --days 30 --apply | python3 -c '
import json, sys
r = json.load(sys.stdin)
assert r["applied"] and r["ids"] == [sys.argv[1]]' "$source_id"
test ! -e "$NORN_HOME/history/$source_id.jsonl"
test -f "$NORN_HOME/sessions/$session.jsonl"
echo "CLI smoke test passed"
