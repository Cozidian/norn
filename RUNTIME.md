# Using Norn 0.3

Build the local executable with `mix escript.build`. Use `./norn` in the checkout or put the executable on your PATH. You need Erlang/OTP 29 on the host. All commands also work through `mix norn` with Elixir 1.20.

## Run a single request

```sh
./norn models codex
export MODEL_ID='replace-with-a-listed-model'
./norn ask --provider codex --model "$MODEL_ID" "What is a supervisor?"
printf 'Summarize these notes.\nOne\nTwo\n' | ./norn ask --provider codex --model "$MODEL_ID"
./norn ask --stream --ephemeral --provider codex --model "$MODEL_ID" "Give me three ideas"
```

`ask` and `run` read one prompt from the arguments or all of stdin. They write the answer to stdout and exit nonzero on a failed run. Use `--stream` to see provisional output. A provider can still fail after emitting text. For scripts that require a complete answer, check the exit status and omit `--stream`.

`chat` starts the interactive terminal. Type `/cancel` while a turn is running to interrupt it, `/branch` to copy the conversation or `/quit` to exit. Use this mode for a single terminal. The service below keeps working after you disconnect.

## Share a running conversation

```sh
./norn start
id=$(./norn session new --name research --provider codex --model "$MODEL_ID")
./norn submit --session "$id" "Suggest three ways to compare two drafts"
./norn sessions
./norn watch "$id"
./norn ask --session "$id" "Which one should I try first?"
./norn session attach "$id"
```

Use the same ID from another terminal. `attach` displays the transcript, follows a running turn and accepts new prompts. `/quit` leaves that client. `watch` follows a single run. `submit` returns the run ID immediately. If a turn is already running, the session reports `busy`. Use `./norn cancel "$id"` from another terminal to interrupt it.

```sh
./norn session info "$id"
./norn logs "$id" --follow
./norn stats "$id"
./norn session branch "$id" --name alternative --turn 1
./norn session close "$id"
./norn stop
```

`logs --follow` keeps running until you interrupt the client. `stats` shows tool counts, failures, elapsed time and usage. A branch copies whole turns and shares the live environment. Turn zero retains system instructions. Branching also works without a workspace.

The foreground version of `start` is `serve`. The service uses a private Unix socket at `$NORN_HOME/norn.sock` and inherits the account and environment of the process that started it. Any program running as that OS user with access to the socket can operate the runtime. Keep the socket local. Stop and restart the service after upgrading.

### Storage and recovery

The default Linux runtime directory is `~/.local/share/norn/runtime`, subject to XDG settings. Override it with an absolute `NORN_HOME` shared by your clients. Use a private directory with mode `0700` outside the workspace. The runtime stores plaintext JSONL files with mode `0600`. They can contain instructions, prompts, file contents, actions and replies. Provider credentials and temporary response blocks are excluded from the stored configuration. Anything you put into a prompt or tool result can still appear in a journal.

- Service sessions live in `sessions/`. Restart the service and use the original ID. First access restores history, recorded usage and limits. An unfinished turn is marked interrupted. Review tool records and the workspace before retrying. A recorded start without a result means the outcome is unknown. No model call or action is replayed.
- Recovery starts with no tools or workspace. To grant them again, use `./norn session open "$id" --workspace /path/to/project` before attaching. Close an already loaded session first. Closing the last client leaves the session live. Explicitly closing the last session using a workspace also closes its environment. Files remain.
- Local `ask` and `chat` store independent journals in `history/`. List them with `./norn history` and inspect one with `./norn history ID`. Export a checkpoint using `./norn history export ID /private/path/copy.norn.json`, then use `--resume /private/path/copy.norn.json` with fresh model and tool settings. `--ephemeral` disables local journaling. The service always journals. Team jobs and SDK sessions are in memory unless an SDK caller supplies `store:`.
- The SDK exposes `Norn.recover(id, store: dir)`, `Norn.branch(id, turn: n)`, `Norn.Journal.events(dir, id)` and `Norn.Journal.stats(dir, id)`. Use one runtime per store. Custom providers must be available when reopening. An explicit model tuple may be supplied again.
- Full logs remain on disk until removed. Keep private backups, and stop the runtime before removing journals. Recovery reads one session's log into memory.

### Client protocol

Use a local stream socket. Send one UTF-8 JSON object followed by a newline per connection. Messages are limited to 8 MiB. A response can contain multiple `event` lines followed by a final `ok` or `error` line. The command dispatcher is in [server.ex](lib/norn/server.ex). A small Python client can list sessions.

```python
import json, os, socket

root = os.environ.get("NORN_HOME", os.path.expanduser("~/.local/share/norn/runtime"))
with socket.socket(socket.AF_UNIX) as client:
    client.connect(os.path.join(root, "norn.sock"))
    client.sendall(b'{"op":"list"}\n')
    for line in client.makefile():
        print(json.loads(line))
```

## Share or isolate files

```sh
editor=$(./norn session new --provider codex --model "$MODEL_ID" --workspace "$PWD" --write --approve)
reader=$(./norn session new --provider codex --model "$MODEL_ID" --share "$editor")
child=$(./norn session fork "$editor" /path/to/new-directory --podman)
./norn session diff "$child"
./norn session merge "$child" lib/example.ex notes.md
```

The editor and reader have independent histories and grants. They see each other's file changes. A fork gets its own copy, including dotfiles and ignored files. Choose a trusted directory free of secrets. Podman requires the [worker image](README.md#rootless-podman-on-linux). The worker has no external network and the selected directory is mounted read-write. `--shell` grants a shell inside that container, including file writes even without `--write`. Codex and trusted host extensions run on the host.

Only a live fork with its parent environment available supports `diff` and `merge`. The service keeps hashes of the initial text files in memory. `diff` previews the first 500 lines and limits each preview to 2,048 characters. Inspect full files before merging. Explicitly selected new and modified UTF-8 files up to 256 KiB can be applied if the parent still matches the baseline. A conflict blocks the selection. Binary files, deletions, and automatic conflict resolution are outside this operation. Each replacement is atomic individually. An I/O failure midway through a batch can leave earlier files applied.

## Tools and permissions

```sh
./norn tools --workspace . --write
./norn chat --profile developer --provider codex --model "$MODEL_ID" --workspace . \
  --instructions --skill /trusted/SKILL.md --write \
  --policy '{"create_file":"ask","apply_patch":"ask","replace_text":"ask","run_command":"deny"}'
```

- A workspace grants listing, text reads, literal search, numbered line ranges and Elixir/JSON syntax checks. Search inspects up to 5,000 paths and returns up to 100 matches. `--write` adds file creation, unique replacement and ordered exact edits applied together to one file. No changes are made if a patch fails to match.
- `--instructions` reads a trusted `AGENTS.md` from the explicit workspace root. `--skill` adds the contents of one selected Markdown file. Each file is limited to 64 KiB. Neither option runs scripts.
- `--approve` asks before every granted Norn tool. `--policy` accepts a JSON object of tool names mapped to `allow`, `deny` or `ask`. A specific name takes precedence over `*`. Policy cannot grant an absent tool. The default permits granted built-ins. A headless local request denies an action that requires confirmation.
- For a service session, use `./norn sessions` to see pending approvals, then `./norn allow ID REQUEST` or `./norn deny ID REQUEST`. Each decision is valid for one request. SDK observers receive `{:approval, key, name, args}` and call `Norn.decide(id, key, :allow)` or `:deny`.
- For MCP, point `--mcp` at a trusted JSON file containing an executable and arguments, such as `["/absolute/path/to/server", "--stdio"]`. Discovery **executes the server on the host**. Calls use a fresh stdio connection, with tool names prefixed by `mcp_`. MCP tools default to `ask`. This client supports tools, pagination and text results with a structured result fallback. It does not keep server state across calls.
- Native extensions can supply a `schema` using string keys. Norn checks object fields, required and optional properties, arrays, primitive types, enums and numeric ranges. It rejects undeclared fields by default. This is a subset of JSON Schema. Validate application-specific constraints in the tool.

### Documents and images

```sh
./norn chat --provider codex --model "$MODEL_ID" --profile writer --workspace /trusted/drafts --write --approve
./norn ask --provider codex --model "$MODEL_ID" --image chart.png "Describe this chart"
```

Use `--documents` for a trusted local directory. Document tools require Python 3 with the standard library. PDF extraction also requires `pdftotext`. The local helper reads up to 8 MiB per file and returns up to 50,000 characters. PDF text is limited to the first 30 pages. Scanned pages require separate OCR. DOCX paragraphs and XLSX cell values are extracted as text. Spreadsheet formulas are never evaluated.

`--write` with `--documents` adds creation of plain DOCX paragraphs or a single-sheet XLSX from CSV, using literal text cells. `verify_artifact` parses the file and returns its byte count and SHA256. Check formatting and facts separately. Rich template editing is outside these tools.

`--image` sends one PNG or JPEG up to 4 MiB to a vision-capable model on the first turn. The image bytes are omitted from history. Resuming the transcript requires reattaching any image you still need.

## Profiles and budgets

Place personal defaults in `$NORN_HOME/config.json`. Use `./norn start` then `./norn stop` to initialize the private directory. Pick a model returned by `./norn models PROVIDER`.

```json
{
  "defaults": {"provider": "codex", "model": "MODEL_ID", "context_bytes": 196608},
  "profiles": {
    "editor": {"system": "Review for clarity and factual support.", "documents": true}
  }
}
```

The built-in profiles are `developer`, `writer` and `analyst`. Custom profile values override defaults. CLI flags take precedence. Keep credentials in the [provider's designated storage](PROVIDERS.md). Avoid granting writes or shell access globally.

`--context-bytes` bounds the working text transcript. Older complete turns are pruned, with brief excerpts retained when they fit. Long tool results may be clipped. Instructions and the active turn must fit. This is a byte budget for the working text, excluding attachments, provider-specific replay blocks and tool definitions. Full history stays available for replay.

`--max-tokens` and `--max-cost` check reported cumulative tokens and USD cost before each subsequent model call. A single call can cross the limit. If a required measurement is missing, Norn blocks the next call. Each session has its own counters. Codex manages its internal loop and reports usage at turn boundaries. `--max-steps` limits Norn-managed loops, defaulting to 12. `--timeout` caps a turn in milliseconds, defaulting to 360000. Provider timeouts may be shorter. Interrupting local work cannot guarantee an upstream service stopped billing.

## Delegate and coordinate

`--delegate` grants an agent the ability to send a self-contained message to a fresh, tool-free session on its model. This can consume extra model calls. The child does not see its parent's transcript or workspace. Use a policy to request approval for `delegate`.

For a planned workflow, edit [examples/team.json](examples/team.json) and run `./norn team examples/team.json`. This runs three jobs with a real provider. The two independent jobs can run concurrently. Only the editor sees the two results. Use trusted plan files. Each job may override `provider`, `model` and `system`. The plan's top-level `options` select shared workspace grants. Jobs requiring interactive approval are rejected. Each job uses separate accounting.

The SDK provides `Norn.Team.run/2` with per-job session options for private or shared environments. The scheduler validates the graph before dispatch, limits plans to 32 jobs and allows 1–8 simultaneous jobs. Results are passed as explicit dependencies, limited to 128 KiB per receiving job. A failed stage stops dependent work. Each child is supervised and closed after its turn.
