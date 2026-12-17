# Runtime verification

The checks below define the scope of Norn 0.16. Green means the listed behavior has been exercised. External provider availability is tracked separately.

| Area | Verified behavior | Evidence |
|---|---|---|
| 🟢 Session graph | Store boundaries, shared environments, branch, fork, handoff and continuation, recovery without merge rights, bounded journal pages and closed sessions | [Graph tests](test/graph_test.exs), [service tests](test/integration/service_test.exs) |
| 🟢 Large client messages | Multilingual requests, event subscriptions, snapshots and dialogue across socket buffers, including rejection of oversized replies | [Service tests](test/integration/service_test.exs) |
| 🟢 Shared sessions | One-command startup, two-way browser and terminal control, background submissions, shared workspaces with independent grants, archive and recovery | [Service tests](test/integration/service_test.exs), [Browser and PTY](test/yggdrasil_shared.mjs), [CLI](test/cli_smoke.sh) |
| 🟢 Yggdrasil | Private loopback link and live stream, approval races, queue controls, journal replay, delegations and the non-WebGL list | [Browser boundary](test/presentation/yggdrasil_test.exs), [Chromium checks](test/yggdrasil_smoke.mjs) |
| 🟢 History privacy | Visible ephemeral mode, clean close records, preview and explicit deletion, live journal protection and service separation. | [Retention tests](test/retention_test.exs), [CLI checks](test/cli_smoke.sh), [terminal checks](test/tui_smoke.py) |
| 🟢 Distribution | A production escript reports its version and passes SHA-256 verification before the CLI smoke tests. | [Packaging](scripts/package.sh), [CI](.github/workflows/ci.yml) |
| 🟢 Folder permissions | Live preview and export scopes, exact approvals, reset, client reconnection, unchanged exports and conflict checks | [Artifact tests](test/artifacts_test.exs), [socket tests](test/integration/service_test.exs), [terminal tests](test/presentation/tui_test.exs) |
| 🟢 Visual checks | Offline Chromium, keyboard input, theme and viewport changes, SVG rendering and transient image results. A synthetic workflow uses four decisions for a dependency import, two folder grants and a launch request. | [Offline replay](test/artifacts_test.exs) with Node, Chromium and `mix test --include bubblewrap`, [provider fixtures](test/cloud_test.exs) |
| 🟢 Larger edits | Undoable template copies, exact edits of session-created files and interrupted receipt chains | [Skill tests](test/skills_test.exs), [approval tests](test/approval_test.exs) |
| 🟢 Local inspections | Public variables, scoped listings, installed script links, missing paths, short-circuit behavior and expandable terminal output | [Inspection tests](test/inspection_test.exs), [terminal tests](test/presentation/tui_test.exs) |
| 🟢 Linux Auto | Desktop inspection without prompts, Git index preservation, isolated tests, discarded writes and blocked external network | [Bubblewrap tests](test/sandbox_test.exs) with `mix test --include bubblewrap` |
| 🟢 AI review | Same-model review without tools, isolated version and help checks, scoped directory creation, observation and enforcement, budgets, steering, cancellation and timeout | [Reviewer tests](test/reviewer_test.exs), [Codex protocol fixture](test/integration/codex_test.exs) |
| 🟢 Headless runtime | Compile and exercise the runtime without presentation modules. Check compiled dependencies and terminal I/O in CI. | [Architecture tests](test/architecture_test.exs), [CI](.github/workflows/ci.yml) |
| 🟢 Diagnostics | Inspect effective grants, configuration and local programs without invoking providers or opening saved sessions. | [Runtime checks](test/diagnostics_test.exs), [socket tests](test/integration/service_test.exs), [terminal checks](test/tui_smoke.py) |
| 🟢 Client consistency | Reconnect to a pending approval in a new TUI process. Check shared turn selections, tool events and merge permissions after a downgrade. | [Service tests](test/integration/service_test.exs), [terminal smoke test](test/tui_smoke.py) |
| 🟢 Workspace modes | Live grant changes, approval-gated Bash and edits, globbing, Docker and Podman execution and child visibility. | [Access tests](test/access_test.exs), [Container tests](test/integration/container_test.exs), [terminal tests](test/presentation/tui_test.exs) |
| 🟢 Memory | Private per-project and global notes, consent, cross-process recall and deletion. | [Access tests](test/access_test.exs), [CLI smoke test](test/cli_smoke.sh) |
| 🟢 Skill handoffs | Linked skill instructions, declared templates, isolated paths and exclusive asset copying. | [Skill tests](test/skills_test.exs) |
| 🟢 OTP supervision | A crashed model leaves the session usable. A killed session can recover from its journal. | [Session tests](test/norn_test.exs), [recovery tests](test/runtime_test.exs) |
| 🟢 Provider adapters | OpenAI, Anthropic, Gemini, OpenRouter, Ollama and Codex handle model messages and tools through their adapters. | [Cloud fixtures](test/cloud_test.exs), [Ollama loopback](test/integration/ollama_test.exs), [Codex fixture](test/integration/codex_test.exs) |
| 🟢 Shared sessions | Independent clients can observe, interrupt and grant actions on the same session. | [Socket tests](test/integration/service_test.exs) |
| 🟢 Isolated environments | Docker and Podman forks run independently with named workers and shared file ownership. A live fork can merge selected text edits with conflict checks. | [Container test](test/integration/container_test.exs), [merge tests](test/capabilities_test.exs) |
| 🟢 Persistence | A write survives a failed turn with its evidence intact. Branches can copy a chosen number of turns. | [Runtime tests](test/runtime_test.exs) |
| 🟢 Context | Bounded working history keeps whole recent turns. Token and cost limits persist across recovery. | [Runtime tests](test/runtime_test.exs) |
| 🟢 Streaming | Early deltas can arrive before the response ends. Partially received tools are withheld. Runs can be cancelled. | [Stream tests](test/streaming_test.exs), [service tests](test/integration/service_test.exs) |
| 🟢 Tool system | Native and external tools support discovery, typed arguments, optional fields and validation. | [Capabilities](test/capabilities_test.exs) |
| 🟢 Coding | Literal search, numbered reads, syntax checks, atomic single-file patches and fork previews. | [Capabilities](test/capabilities_test.exs) |
| 🟢 Documents and images | DOCX and XLSX round trips, PDF text extraction, artifact checks and image request encoding. | [Office tests](test/capabilities_test.exs), [image fixtures](test/cloud_test.exs), [manual verification](#manual-verification) |
| 🟢 Permissions | Auto checks routine edits, likely credential paths and shell-free probes. Reviews support Yes, No and exact session exceptions with reset. | [Approval tests](test/approval_test.exs), [host tests](test/host_test.exs), [client tests](test/integration/service_test.exs), [team tests](test/team_test.exs) |
| 🟢 Instructions and skills | Installed skills are indexed, matched per turn and paired with linked guides. Project skills require opt-in. | [Skill tests](test/skills_test.exs), [Codex CLI fixture](test/cli_smoke.sh) |
| 🟢 MCP | A local stdio server advertises a typed tool and accepts a validated call. | [MCP test](test/capabilities_test.exs), [fixture](test/fixtures/mcp.py) |
| 🟢 Subagents | Supervised delegation and parallel dependency graphs with selective result sharing, deadlines and concurrency limits. | [Team tests](test/team_test.exs) |
| 🟢 Observability | Per-run records, replay, usage, timing, interruption markers and tool counts. | [Runtime tests](test/runtime_test.exs), [CLI verification](test/cli_smoke.sh) |
| 🟢 Background service | A client can submit work, exit, reconnect and recover the conversation after a service restart. | [CLI verification](test/cli_smoke.sh) |
| 🟢 CLI | Multiline stdin becomes a single prompt. Failed runs return nonzero. | [CLI verification](test/cli_smoke.sh), [configuration and history](RUNTIME.md) |
| 🟢 Interactive terminal | Model validation, skill preview, file selection, approvals, prompt recall and terminal restoration. | [Keyboard and rendering tests](test/presentation/tui_test.exs), [terminal smoke test](test/tui_smoke.py), [turn permissions](test/skills_test.exs) |
| 🟢 Steering and queues | Correct active work, pause, edit, recover and resume pending turns with fresh access checks. | [Queue tests](test/inbox_test.exs), [Codex fixture](test/integration/codex_test.exs) |
| 🟢 Background commands | Enforce deadlines and cancellation, bound output and clean up jobs when a session exits. | [Job tests](test/job_test.exs), [Container tests](test/integration/container_test.exs) |
| 🟢 Changes | Preview approved text operations and refuse undo if another writer changed the file. | [Edit tests](test/edits_test.exs) |
| 🟢 Navigation and handoff | Paginate large histories, track peers and copy only completed dialogue to a new model. | [Directory](test/directory_test.exs), [transcripts](test/transcript_test.exs), [handoff](test/handoff_test.exs) |
| 🟢 Context and persistence | Fit large tool outputs into the byte budget and recover incrementally from private journals. | [Context](test/context_test.exs), [journal](test/journal_test.exs) |
| 🟢 SDK extensions | Detach observers independently, reject malformed responses and keep durable sessions usable. | [Event streams](test/event_stream_test.exs), [adapter contracts](test/adapter_contract_test.exs) |

## Manual verification

All 0.16 provider checks use offline fixtures or loopback servers. Live logins, account entitlements and model performance remain unverified for this version.

Earlier 0.8 verification results follow.

- A synthetic 0.7.0 journal and checkpoint with a tool call and multilingual text reopened in 0.8.0. The recovered transcript matched the checkpoint, usage totals survived, and the original workspace and tools stayed disconnected.
- An offline workload exercised 512 sessions in groups of 16, split between local and Unix socket clients. Each session started with 16 queued turns. All 8,192 results matched their IDs in order. Recovery preserved the prompts and usage totals. No client tasks, run tasks or job workers remained after shutdown.
- A test VM halted with 64 active turns after each had created one file in a shared temporary workspace. A new VM recovered the journals with no workspace grants. Each journal recorded exactly one creation and an interrupted turn. Each follow-up remained paused until explicitly resumed.

Earlier manual checks are recorded here for context.

- A live Codex request through an existing ChatGPT CLI profile returned the requested synthetic text. The other providers were tested with fixtures and local HTTP. **Live inference on those five providers remains unverified.**
- LibreOffice opened Norn-generated Word and spreadsheet files, exported both as PDFs, and preserved the sample text and values. Norn extracted the expected text from the Word document's PDF with Poppler.

Separate CI jobs build the worker from the checkout and run the same isolated integration tests with Docker and rootless Podman. The main job uses offline fixtures, independent CLI processes and the Yggdrasil demo in Chromium with and without WebGL. Bubblewrap and page preview checks run separately on Linux with `mix test --include bubblewrap`.

See the [runtime guide](RUNTIME.md) for trust boundaries, limits, platform requirements and usage.
