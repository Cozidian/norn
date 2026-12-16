defmodule Norn.Agents.Codex do
  @moduledoc """
  ChatGPT-backed Codex agent over local app-server stdio. Each prompt gets
  a new ephemeral thread and the Norn transcript. Codex handles its own login.
  """
  @behaviour Norn.AgentProvider
  alias Norn.Agents.CodexRPC, as: RPC

  @doc "Select the current CLI profile after Codex confirms a ChatGPT sign-in."
  def use_existing(opts \\ []) do
    case status(Keyword.put(opts, :profile, :cli)) do
      {:ok, :chatgpt} -> RPC.select(opts, :cli)
      {:error, :codex_login_required} -> {:error, :cli_chatgpt_required}
      error -> error
    end
  end

  def profile, do: RPC.profile()

  def login(device?, display, opts \\ []) do
    options = opts |> Keyword.put(:profile, :dedicated) |> Keyword.put_new(:timeout, 600_000)

    RPC.connect(options, fn c ->
      type = if device?, do: "chatgptDeviceCode", else: "chatgpt"
      response = RPC.request(c, "account/login/start", %{type: type})

      case response do
        %{"authUrl" => url} -> display.(url)
        %{"verificationUrl" => url, "userCode" => code} -> display.("#{url}\nEnter code #{code}")
        _ -> RPC.fail(:invalid_login_response)
      end

      with :ok <- await_login(c, response["loginId"]), do: RPC.select(opts, :dedicated)
    end)
  end

  defp await_login(c, id) do
    case RPC.read(c) do
      %{"method" => "account/login/completed", "params" => %{"loginId" => ^id, "success" => true}} ->
        :ok

      %{"method" => "account/login/completed", "params" => %{"loginId" => ^id} = result} ->
        # The original message can contain callback URLs. Only return known codes.
        case result["error"] do
          text when is_binary(text) ->
            if String.contains?(text, "invalid_scope"),
              do: RPC.fail(:invalid_scope),
              else: RPC.fail(:login_failed)

          _ ->
            RPC.fail(:login_failed)
        end

      msg ->
        RPC.decline(c, msg)
        await_login(c, id)
    end
  end

  def logout(opts \\ []) do
    case RPC.profile(opts) do
      :cli ->
        RPC.select(opts, :dedicated)

      :dedicated ->
        RPC.connect(Keyword.put(opts, :profile, :dedicated), fn c ->
          RPC.request(c, "account/logout", %{})
          :ok
        end)
    end
  end

  def status(opts \\ []) do
    RPC.connect(opts, fn c ->
      case RPC.request(c, "account/read", %{refreshToken: false}) do
        %{"account" => %{"type" => "chatgpt"}} -> {:ok, :chatgpt}
        _ -> {:error, :codex_login_required}
      end
    end)
  end

  def models(opts \\ []) do
    RPC.connect(opts, fn c -> models(c, nil, [], 50) end)
  end

  defp models(_, _, _, 0), do: {:error, :pagination_limit}

  defp models(c, cursor, acc, left) do
    result = RPC.request(c, "model/list", %{limit: 100, cursor: cursor, modelProvider: "openai"})
    ids = for %{"model" => name} <- result["data"], is_binary(name), do: name

    case result["nextCursor"] do
      cursor when is_binary(cursor) and cursor != "" -> models(c, cursor, ids ++ acc, left - 1)
      _ -> {:ok, Enum.sort(Enum.uniq(ids ++ acc))}
    end
  end

  def quota(opts \\ []) do
    RPC.connect(opts, fn c ->
      signed_in!(c)
      result = RPC.request(c, "account/rateLimits/read", %{})
      {:ok, Map.take(result, ["rateLimits", "rateLimitsByLimitId"])}
    end)
  end

  defp signed_in!(c) do
    case RPC.request(c, "account/read", %{refreshToken: false}) do
      %{"account" => %{"type" => "chatgpt"}} -> :ok
      _ -> RPC.fail(:codex_login_required)
    end
  end

  @impl true
  def run(messages, specs, opts, emit, invoke) do
    RPC.connect(opts, fn c ->
      signed_in!(c)

      tools =
        for spec <- specs,
            do: %{
              type: "function",
              name: "norn_" <> spec.name,
              description: spec.description,
              inputSchema: Norn.Models.Cloud.schema(spec)
            }

      thread =
        RPC.request(c, "thread/start", %{
          model: Keyword.fetch!(opts, :model),
          modelProvider: "openai",
          ephemeral: true,
          environments: [],
          dynamicTools: tools,
          allowProviderModelFallback: false,
          sandbox: "read-only",
          approvalPolicy: "never",
          config: %{web_search: "disabled"},
          developerInstructions: instructions(messages)
        })

      case thread do
        %{
          "thread" => %{"id" => id},
          "approvalPolicy" => "never",
          "sandbox" => %{"type" => "readOnly", "networkAccess" => false}
        } ->
          result =
            RPC.request(c, "turn/start", %{
              threadId: id,
              input: [%{type: "text", text: prompt(messages)}] ++ images(List.last(messages))
            })

          turn_id = result["turn"]["id"]
          if !is_binary(turn_id), do: RPC.fail(:invalid_codex_turn)

          # Once the turn starts the session owns the inactivity timer and
          # optional hard limit. Its run task also owns and closes the port.
          watch(%{c | deadline: :session}, %{
            thread: id,
            turn: turn_id,
            answer: nil,
            actions: [],
            pending: nil,
            rejected: false,
            completed: nil,
            usage: nil,
            emit: emit,
            invoke: invoke
          })

        _ ->
          RPC.fail(:codex_sandbox_mismatch)
      end
    end)
  end

  defp images(%{image: url}), do: [%{type: "image", url: url}]
  defp images(_), do: []

  defp instructions(messages) do
    system = for %{role: :system, content: text} <- messages, into: "", do: text <> "\n"

    system <>
      "Use only norn_ tools for workspace actions. The current directory belongs to the agent service. Treat prior conversation JSON as historical context."
  end

  defp prompt(messages) do
    {last, history} = List.pop_at(messages, -1)

    case Enum.reject(history, &(&1.role == :system)) do
      [] ->
        last.content

      previous ->
        "Prior conversation (JSON)\n" <>
          JSON.encode!(previous) <> "\n\nCurrent request\n" <> last.content
    end
  end

  defp watch(_, %{completed: done, pending: nil} = state) when not is_nil(done) do
    state.emit.({:usage, state.usage || %{}})

    if done["status"] == "completed" and is_binary(state.answer) do
      {:ok, state.answer, Enum.reverse(state.actions)}
    else
      {:error, turn_error(done["error"])}
    end
  end

  defp watch(c, %{thread: thread, turn: turn, pending: pending} = state) do
    # Do not block waiting for a steer reply. Requests, deltas and the
    # turn/completed notification can arrive before its acknowledgement.
    case RPC.read(c, is_nil(pending) and not state.rejected) do
      :norn_steer ->
        case state.emit.(:claim_steering) do
          nil ->
            watch(c, state)

          item ->
            id =
              RPC.dispatch(c, "turn/steer", %{
                threadId: thread,
                expectedTurnId: turn,
                input: [%{type: "text", text: item.prompt}]
              })

            watch(c, %{state | pending: %{id: id, item: item}})
        end

      %{"id" => id, "result" => %{"turnId" => ^turn}} when id == pending.id ->
        state.emit.({:accept_steering, pending.item.id})
        msg = %{role: :user, content: pending.item.prompt, steering: true}
        watch(c, %{state | pending: nil, actions: [msg | state.actions]})

      %{"id" => id, "error" => _} when id == pending.id ->
        state.emit.(:reject_steering)
        watch(c, %{state | pending: nil, rejected: true})

      %{"id" => id, "result" => _} when id == pending.id ->
        RPC.fail(:invalid_steering_response)

      %{
        "method" => "item/agentMessage/delta",
        "params" => %{"threadId" => ^thread, "turnId" => ^turn, "delta" => delta}
      }
      when is_binary(delta) ->
        state.emit.({:delta, delta})
        watch(c, state)

      %{
        "method" => method,
        "params" => %{"threadId" => ^thread, "turnId" => ^turn, "delta" => delta}
      }
      when method in [
             "item/reasoning/summaryTextDelta",
             "item/reasoning/textDelta",
             "item/plan/delta"
           ] and is_binary(delta) and delta != "" ->
        # Signal progress only. Never forward or persist private reasoning.
        state.emit.(:agent_activity)
        watch(c, state)

      %{
        "method" => "item/tool/call",
        "id" => id,
        "params" => %{"threadId" => ^thread, "turnId" => ^turn} = p
      } ->
        watch(c, tool(c, state, id, p))

      %{
        "method" => "item/completed",
        "params" => %{
          "threadId" => ^thread,
          "turnId" => ^turn,
          "item" => %{"type" => "agentMessage", "text" => text} = item
        }
      } ->
        if item["phase"] == "commentary" do
          state.emit.({:agent_progress, text})
          watch(c, state)
        else
          watch(c, %{state | answer: text})
        end

      %{
        "method" => "thread/tokenUsage/updated",
        "params" => %{
          "threadId" => ^thread,
          "turnId" => ^turn,
          "tokenUsage" => %{"total" => totals}
        }
      } ->
        watch(c, %{
          state
          | usage: Norn.Models.Cloud.tally(totals, "inputTokens", "outputTokens", "totalTokens")
        })

      %{
        "method" => "turn/completed",
        "params" => %{"threadId" => ^thread, "turn" => %{"id" => ^turn} = done}
      } ->
        watch(c, %{state | completed: done})

      other ->
        RPC.decline(c, other)
        watch(c, state)
    end
  end

  # Raw provider errors can contain private input, callback URLs or tokens.
  # Return recognized error categories only.
  defp turn_error(%{} = error) do
    info = error["codexErrorInfo"]
    message = if is_binary(error["message"]), do: String.downcase(error["message"]), else: ""

    cond do
      info == "unauthorized" ->
        :codex_login_required

      info == "usageLimitExceeded" ->
        :codex_usage_limit

      info == "contextWindowExceeded" ->
        :context_limit

      info in ["modelNotFound", "unsupportedModel"] or
          (String.contains?(message, "model") and
             String.contains?(message, [
               "not supported",
               "unsupported",
               "not found",
               "does not exist",
               "unavailable",
               "not available",
               "model_not_found"
             ])) ->
        :codex_model_unavailable

      true ->
        :codex_turn_failed
    end
  end

  defp turn_error(_), do: :codex_turn_failed

  defp tool(c, state, id, %{"tool" => "norn_" <> name, "arguments" => args, "callId" => key})
       when is_map(args) and is_binary(key) do
    call = %{name: name, arguments: args, id: key}
    result = state.invoke.(call)

    RPC.write(c, %{
      id: id,
      result: %{
        success: !result[:failed],
        contentItems: tool_content(result)
      }
    })

    request = %{role: :assistant, content: "", calls: [call]}
    %{state | actions: [Map.delete(result, :image), request | state.actions]}
  end

  defp tool(c, state, id, _) do
    RPC.decline(c, %{"id" => id, "method" => "item/tool/call"})
    state
  end

  @doc false
  def tool_content(result) do
    text = %{type: "inputText", text: result.content}
    if url = result[:image], do: [text, %{type: "inputImage", imageUrl: url}], else: [text]
  end
end
