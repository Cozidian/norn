#!/usr/bin/env bash
# Exercise independent BEAM processes. The fake Codex helper never uses a network.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /tmp/norn-cli-XXXXXXXX)"
export NORN_HOME="$work/runtime" XDG_DATA_HOME="$work/data" NORN_FIXTURE="$PWD/test/fixtures/codex_helper.exs"
export PATH="$work:$PATH"
cat > "$work/codex" <<'SH'
#!/bin/sh
exec elixir --erl "+S 2:2" "$NORN_FIXTURE" smoke
SH
chmod +x "$work/codex"
test "$(command -v codex)" = "$work/codex"
mkdir "$work/project"
printf "Norn" > "$work/project/a.md"
./norn start
trap './norn stop >/dev/null 2>&1 || true' EXIT
session="$(./norn session new --provider codex --model fixture --workspace "$work/project")"
./norn submit --session "$session" "read a.md"
test "$(./norn watch "$session")" = Norn
./norn stats "$session" | grep -q '"read_file":1'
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
assert s["history"][0]["content"]=="read a.md"
assert not s["tools"] and s["environment"] is None
'
test "$(printf 'line one\nline two\n' | ./norn ask --ephemeral --provider codex --model fixture --workspace "$work/project")" = Norn
if ./norn ask --ephemeral --provider codex --model fixture --context-bytes 1 "must fail" > "$work/out" 2>"$work/err"; then
  echo "Failed query exited successfully" >&2
  exit 1
fi
test ! -s "$work/out"
grep -q "context_limit" "$work/err"
echo "CLI smoke test passed"
