# Runtime verification

The checks below define the scope of Norn 0.7. Green means the listed behavior has been exercised. External provider availability is tracked separately.

| Area | Verified behavior | Evidence |
|---|---|---|
| 🟢 Headless runtime | Compile and exercise the runtime without presentation modules. Check compiled dependencies and terminal I/O in CI. | [Architecture tests](test/architecture_test.exs), [CI](.github/workflows/ci.yml) |
| 🟢 Client consistency | Reconnect to a pending approval in a new TUI process. Check shared turn selections, tool events and merge permissions after a downgrade. | [Service tests](test/integration/service_test.exs), [terminal smoke test](test/tui_smoke.py) |
| 🟢 Workspace modes | Live grant changes, approval-gated Bash and edits, globbing, Podman execution and child visibility. | [Access tests](test/access_test.exs), [Podman tests](test/integration/podman_test.exs), [terminal tests](test/presentation/tui_test.exs) |
| 🟢 Memory | Private per-project and global notes, consent, cross-process recall and deletion. | [Access tests](test/access_test.exs), [CLI smoke test](test/cli_smoke.sh) |
| 🟢 Skill handoffs | Linked skill instructions, declared templates, isolated paths and exclusive asset copying. | [Skill tests](test/skills_test.exs) |
| 🟢 OTP supervision | A crashed model leaves the session usable. A killed session can recover from its journal. | [Session tests](test/norn_test.exs), [recovery tests](test/runtime_test.exs) |
| 🟢 Provider adapters | OpenAI, Anthropic, Gemini, OpenRouter, Ollama and Codex handle model messages and tools through their adapters. | [Cloud fixtures](test/cloud_test.exs), [Ollama loopback](test/integration/ollama_test.exs), [Codex fixture](test/integration/codex_test.exs) |
| 🟢 Shared sessions | Independent clients can observe, interrupt and grant actions on the same session. | [Socket tests](test/integration/service_test.exs) |
| 🟢 Isolated environments | A Podman fork can execute independently. A live fork can merge selected text edits with conflict checks. | [Container test](test/integration/podman_test.exs), [merge tests](test/capabilities_test.exs) |
| 🟢 Persistence | A write survives a failed turn with its evidence intact. Branches can copy a chosen number of turns. | [Runtime tests](test/runtime_test.exs) |
| 🟢 Context | Bounded working history keeps whole recent turns. Token and cost limits persist across recovery. | [Runtime tests](test/runtime_test.exs) |
| 🟢 Streaming | Early deltas can arrive before the response ends. Partially received tools are withheld. Runs can be cancelled. | [Stream tests](test/streaming_test.exs), [service tests](test/integration/service_test.exs) |
| 🟢 Tool system | Native and external tools support discovery, typed arguments, optional fields and validation. | [Capabilities](test/capabilities_test.exs) |
| 🟢 Coding | Literal search, numbered reads, syntax checks, atomic single-file patches and fork previews. | [Capabilities](test/capabilities_test.exs) |
| 🟢 Documents and images | DOCX and XLSX round trips, PDF text extraction, artifact checks and image request encoding. | [Office tests](test/capabilities_test.exs), [image fixtures](test/cloud_test.exs), [manual verification](#manual-verification) |
| 🟢 Permissions | Named actions can be denied or approved once. Host programs always require a fresh decision. | [Host tests](test/host_test.exs), [client tests](test/integration/service_test.exs) |
| 🟢 Instructions and skills | Installed skills are indexed, matched per turn and paired with linked guides. Project skills require opt-in. | [Skill tests](test/skills_test.exs), [Codex CLI fixture](test/cli_smoke.sh) |
| 🟢 MCP | A local stdio server advertises a typed tool and accepts a validated call. | [MCP test](test/capabilities_test.exs), [fixture](test/fixtures/mcp.py) |
| 🟢 Subagents | Supervised delegation and parallel dependency graphs with selective result sharing, deadlines and concurrency limits. | [Team tests](test/team_test.exs) |
| 🟢 Observability | Per-run records, replay, usage, timing, interruption markers and tool counts. | [Runtime tests](test/runtime_test.exs), [CLI verification](test/cli_smoke.sh) |
| 🟢 Background service | A client can submit work, exit, reconnect and recover the conversation after a service restart. | [CLI verification](test/cli_smoke.sh) |
| 🟢 CLI | Multiline stdin becomes a single prompt. Failed runs return nonzero. | [CLI verification](test/cli_smoke.sh), [configuration and history](RUNTIME.md) |
| 🟢 Interactive terminal | Model validation, skill preview, file selection, approvals, prompt recall and terminal restoration. | [Keyboard and rendering tests](test/presentation/tui_test.exs), [terminal smoke test](test/tui_smoke.py), [turn permissions](test/skills_test.exs) |

## Manual verification

- A live Codex request through an existing ChatGPT CLI profile returned the requested synthetic text. The other providers were tested with fixtures and local HTTP. **Live inference on those five providers remains unverified.**
- LibreOffice opened Norn-generated Word and spreadsheet files, exported both as PDFs, and preserved the sample text and values. Norn extracted the expected text from the Word document's PDF with Poppler.
- The Podman check uses the rebuilt worker image locally. Standard CI uses offline fixtures and independent CLI processes.

See the [runtime guide](RUNTIME.md) for trust boundaries, limits, platform requirements and usage.
