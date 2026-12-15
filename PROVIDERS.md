# Providers in Norn

See the [runtime guide](RUNTIME.md) for standalone queries, streamed output, configuration, budgets and shared sessions. Choose the provider and model separately. The model ID is passed through unchanged, including the slash in an OpenRouter ID.

```sh
mix norn providers
mix norn models openrouter
mix norn --provider openrouter --model VENDOR/MODEL_ID
```

`providers` checks local configuration. `models` lists the provider catalog and follows pagination where available. A listed model can still require an entitlement, payment or a different interface. For workspaces, choose a text model with function calling. The [OpenRouter tool filter](https://openrouter.ai/models?supported_parameters=tools) helps narrow the list.

## Choose an account

### Codex through ChatGPT

Use a recent [Codex CLI](https://developers.openai.com/codex/cli/) with app-server support. The protocol was checked against CLI 0.177.4.

**Already signed in with ChatGPT?** Run `codex login status`, then `mix norn login codex --use-existing`. Codex verifies the account type. Norn saves a local preference and lets Codex use the current CLI profile. It never copies the CLI's tokens. This follows the active CLI account if you switch it, including its configuration, plugins and external tools. Use this option only with a trusted profile. An API key login is rejected.

**Prefer a dedicated profile?** Norn uses a separate `CODEX_HOME` by default, usually `~/.local/share/norn/codex` on Linux. Choose one sign-in method.

```sh
mix norn login codex
mix norn login codex --device
```

If the browser reports `invalid_scope`, use the existing CLI option above or try the device flow. [Device login](https://developers.openai.com/codex/auth/) may need to be enabled in ChatGPT security settings or by your workspace administrator. Do not edit the login URL or share it.

Codex handles authorization, storage and refresh. Use `mix norn providers` to check the selected profile. A successful browser or device login selects the dedicated profile. With the CLI profile selected, `mix norn logout codex` clears the preference and returns to the dedicated profile without signing the CLI out. With the dedicated profile selected, the same command signs out of that profile.

```sh
mix norn models codex
mix norn --provider codex --model MODEL_ID --workspace /path/to/workspace
mix norn quota codex
```

The [Codex app server](https://developers.openai.com/codex/app-server/) owns the agent loop. Norn opens an ephemeral thread for each prompt and supplies prior conversation as text. It requires ChatGPT authentication, requests a read-only sandbox without the default execution environment, and checks sandbox and approval settings before the turn. Norn forwards dynamic tool requests through the session's existing grants. The dynamic tool and environment fields use the experimental protocol. Usage is subject to your ChatGPT account's limits. The five-minute setup deadline ends when Codex starts the turn. Norn then watches for inactivity, pausing during approvals. Text deltas are provisional until the turn completes.

The Codex process runs on the host, even if a Podman worker handles Norn tools. Keep the Codex profile free of additional plugins, external tools and credentials. Treat the installed CLI as trusted host software. Closing a session or cancelling the local run cannot guarantee an upstream request stopped consuming credits.

### OpenRouter

For [browser authorization](https://openrouter.ai/docs/guides/overview/auth/oauth), run `mix norn login openrouter`. Open the URL, choose a credit limit, authorize Norn, and paste the one-time code into the terminal. Norn uses the headless PKCE flow with a new S256 challenge per login. The resulting API key belongs to your OpenRouter account.

Alternatively, set `OPENROUTER_API_KEY` or run `mix norn login openrouter --key`. Check the key's reported usage and balance with `mix norn quota openrouter`. Model requests use [Chat Completions](https://openrouter.ai/docs/guides/features/tool-calling) and may be routed to upstream providers by OpenRouter.

### Direct API access

| Provider | API | Environment variable | Linux keyring command |
| --- | --- | --- | --- |
| OpenAI | [Responses](https://developers.openai.com/api/docs/guides/function-calling) | `OPENAI_API_KEY` | `mix norn login openai` |
| Anthropic | [Messages](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls) | `ANTHROPIC_API_KEY` | `mix norn login anthropic` |
| Gemini | [generateContent](https://ai.google.dev/api/generate-content) | `GEMINI_API_KEY` or `GOOGLE_API_KEY` | `mix norn login google` |

Use your own developer account. The OpenAI API has separate billing from ChatGPT. Anthropic requires a developer key for this integration. A consumer subscription alone does not configure the Gemini API.

For [Google developer OAuth](https://ai.google.dev/gemini-api/docs/oauth), install `gcloud`, enable the Gemini API and obtain a desktop OAuth client JSON file. Keep it outside your workspace.

```sh
mix norn login google --oauth /private/path/client.json
export NORN_GOOGLE_PROJECT=your-quota-project-id
mix norn models google
mix norn --provider google --model MODEL_ID
```

Norn uses a dedicated `gcloud` configuration under its user data directory. Setting `NORN_GOOGLE_PROJECT` explicitly selects OAuth ahead of API keys. Clear it to return to key authentication. To revoke the OAuth grant in this profile, run `mix norn logout google --oauth`.

### Ollama

Run a local [Ollama](https://docs.ollama.com/capabilities/tool-calling) daemon. Use `mix norn models ollama`, then `mix norn --model MODEL_ID`. The CLI connects to port 11434 on loopback.

## Credentials and costs

- Direct API keys can come from environment variables on any platform. Interactive key storage requires Linux Secret Service, a running keyring and `secret-tool`. Norn sends keys to the helper over stdin. Environment variables take precedence over saved API keys.
- Use `mix norn logout PROVIDER` to remove a saved API key locally. Revoke keys with their issuer as needed. Logout cannot unset variables in the calling shell.
- Never put credentials in prompts, model IDs, workspace files or command arguments. Norn keeps provider configuration and temporary response blocks out of checkpoints. A transcript still includes text returned by tools and any secrets pasted into the chat.
- The terminal command `/usage` shows measured totals, the fraction of reports with each measurement and the latest reported limits. Missing reports, interrupted calls and unknown costs can make totals incomplete. OpenRouter can return a USD cost. Norn does not estimate prices.
- `/new PROVIDER MODEL_ID` shares the workspace and granted tools with a fresh conversation. Use this to change providers without sending the previous conversation. Forking inherits the selected provider. Resuming a saved checkpoint with a different provider shares that checkpoint's history on the next prompt.
- The built-in API adapters run tools through Norn. Pass `--stream` to a one-shot request or `stream: true` to an SDK session for incremental output. Norn validates the complete response before dispatching streamed tool calls. Their HTTP timeout defaults to 120 seconds per request. There is no automatic retry or provider fallback by Norn.

## Embed or extend

```elixir
{:ok, ids} = Norn.Providers.models(:openai)
{:ok, session} = Norn.session(provider: :openai, model: "MODEL_ID")
Norn.prompt(session, "Draft a meeting agenda")
Norn.info(session).usage
```

Implement [Norn.Model](lib/norn/model.ex) for a provider driven by Norn's tool loop. Implement `chat/3` or `chat_stream/4`. The streaming form takes a fourth argument that accepts text fragments. Both return `{:ok, text}` or `{:tools, calls}`. Each call supplies a name, arguments and optionally an ID. The extended forms carry usage and transient data for the next request in the turn. A managed runtime can implement [Norn.AgentProvider](lib/norn/agent_provider.ex) to own a full turn. The caller supplies the authorized tool callback.

Return valid UTF-8 for text, stream fragments, tool names, optional call IDs and tool results. Use string keys and JSON values in tool arguments. Norn checks the structure of the call batch before dispatch. A malformed response fails that turn and leaves the session available. A malformed tool result becomes a failed tool message. See the [adapter contract tests](test/adapter_contract_test.exs) for examples.

Usage reports can include nonnegative measurements under the atom keys `:input_tokens`, `:output_tokens`, `:total_tokens` and `:cost_usd`. Use string keys and numeric or text values for `:limits`. Unknown fields are dropped. Missing measurements still count against reporting coverage for enforced budgets.

A module can be passed directly with `Norn.session(model: {MyProvider, model: "id"})`. To make it available by name to the CLI, add it to the host application's configuration.

```elixir
config :norn, :providers, %{"studio" => MyProvider}
```

A named adapter may publish `models(opts)` returning `{:ok, ids}` and `quota(opts)` returning `{:ok, map}`. Built-in names take precedence. Install only trusted Elixir modules. They run on the host and are responsible for their own authentication.

The model picker uses the registry and credentials of the connected runtime. When attached to the service, discovery uses the service's environment, including its Codex executable. Restart the service after changing its environment. Listing providers is local. Looking up models can contact the selected provider without submitting a prompt.

```elixir
endpoint = Norn.Client.service()  # or :local
{:ok, names} = Norn.Client.command(endpoint, nil, "providers")
{:ok, ids} = Norn.Client.command(endpoint, nil, "models", %{"provider" => "studio"})
```
