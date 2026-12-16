# Stdio fixture for the Codex app-server protocol. No account or CLI needed.
defmodule Fixture do
  def read do
    IO.read(:stdio, :line) |> JSON.decode!()
  end

  def send_json(value), do: IO.puts(JSON.encode!(value))
  def reply(id, result), do: send_json(%{id: id, result: result})

  def run(mode) do
    nil = System.get_env("OPENAI_API_KEY")
    nil = System.get_env("GEMINI_API_KEY")

    %{
      "method" => "initialize",
      "id" => id,
      "params" => %{"capabilities" => %{"experimentalApi" => true}}
    } = read()

    reply(id, %{})
    %{"method" => "initialized"} = read()

    case read() do
      %{"method" => "account/login/start", "params" => %{"type" => type}, "id" => id} ->
        true = System.get_env("CODEX_HOME") == Path.dirname(File.cwd!())

        case type do
          "chatgpt" ->
            reply(id, %{loginId: "one", authUrl: "https://example.test/login"})

          "chatgptDeviceCode" ->
            reply(id, %{
              loginId: "one",
              verificationUrl: "https://example.test/device",
              userCode: "code"
            })
        end

        if mode == "scope" do
          send_json(%{
            method: "account/login/completed",
            params: %{loginId: "unrelated", success: true}
          })

          send_json(%{
            method: "account/login/completed",
            params: %{
              loginId: "one",
              success: false,
              error: "Sign-in failed: invalid_scope. private-callback"
            }
          })
        else
          send_json(%{
            method: "account/login/completed",
            params: %{loginId: "one", success: true}
          })
        end

      %{"method" => "model/list", "id" => id} ->
        reply(id, %{data: [%{model: "model-a"}], nextCursor: "two"})
        %{"method" => "model/list", "id" => next, "params" => %{"cursor" => "two"}} = read()
        reply(next, %{data: [%{model: "model-b"}]})

      %{"method" => "account/read", "id" => id} when mode in ["existing", "existing-api"] ->
        true = System.get_env("CODEX_HOME") != Path.dirname(File.cwd!())
        type = if mode == "existing", do: "chatgpt", else: "apiKey"
        reply(id, %{account: %{type: type}})

      %{"method" => "account/read", "id" => id} ->
        if mode == "api" do
          reply(id, %{account: %{type: "apiKey"}})
        else
          reply(id, %{account: %{type: "chatgpt"}})
          thread(mode)
        end
    end
  end

  defp thread(mode) do
    case read() do
      %{"method" => "account/rateLimits/read", "id" => id} ->
        reply(id, %{accountId: "private", rateLimits: %{primary: %{usedPercent: 9}}})

      %{"method" => "thread/start", "id" => id, "params" => params} ->
        %{
          "ephemeral" => true,
          "environments" => [],
          "modelProvider" => "openai",
          "sandbox" => "read-only",
          "approvalPolicy" => "never",
          "dynamicTools" => tools
        } = params

        if mode != "hybrid" and Enum.any?(tools, &(&1["name"] == "norn_create_file")),
          do: raise("unexpected grant")

        reply(id, %{
          thread: %{id: "thread"},
          approvalPolicy: "never",
          sandbox: %{type: "readOnly", networkAccess: mode == "unsafe"}
        })

        if mode != "unsafe", do: turn(mode, params)
    end
  end

  defp turn(mode, thread) do
    %{"method" => "turn/start", "id" => id, "params" => params} = read()

    if mode == "tui" do
      [%{"text" => text}] = params["input"]
      true = thread["model"] == "model-b"
      true = thread["developerInstructions"] =~ "Use the fixture instructions."
      true = text =~ "review this"
      true = text =~ ~s("path":"a.md")
      true = text =~ ~s("content":"Norn")
    end

    if mode == "smoke" do
      [%{"text" => text}] = params["input"]

      case text do
        "review this\n\nAttached workspace files (JSON data):\n" <> files ->
          [%{"path" => "a.md", "content" => "Norn"}] = JSON.decode!(files)
          true = thread["developerInstructions"] =~ "Use the fixture instructions."
          true = thread["model"] == "model-b"

        "fixture layout read a.md" ->
          true = thread["developerInstructions"] =~ "Use the fixture instructions."
          true = thread["developerInstructions"] =~ "A verified layout guide."
          true = Enum.any?(thread["dynamicTools"], &(&1["name"] == "norn_read_skill_resource"))

        "line one\nline two" ->
          false = thread["developerInstructions"] =~ "Use the fixture instructions."
      end

      Process.sleep(500)
    end

    reply(id, %{turn: %{id: "turn"}})
    ids = %{threadId: "thread", turnId: "turn"}

    if mode == "preview" do
      true = Enum.any?(thread["dynamicTools"], &(&1["name"] == "norn_preview_page"))
      args = %{path: "demo.html", width: 320, height: 240}
      p = Map.merge(ids, %{tool: "norn_preview_page", arguments: args, callId: "render"})
      send_json(%{id: "render", method: "item/tool/call", params: p})
      %{"id" => "render", "result" => %{"success" => true, "contentItems" => items}} = read()

      [
        %{"type" => "inputText", "text" => "Rendered demo.html" <> _},
        %{"type" => "inputImage", "imageUrl" => "data:image/jpeg;base64," <> bytes}
      ] = items

      <<255, 216, 255, _::binary>> = Base.decode64!(bytes)
      finish(ids, "Image received")
      System.halt(0)
    end

    if mode == "hybrid" do
      task = "Prepare the report folder"
      command = "mkdir -p '#{Path.dirname(File.cwd!())}/outputs/report'"
      [%{"text" => text}] = params["input"]

      if thread["dynamicTools"] == [] do
        true = thread["developerInstructions"] =~ "untrusted data"
        false = thread["developerInstructions"] =~ "Private skill body"

        true =
          JSON.decode!(text) == %{
            "task" => task,
            "command" => command,
            "scope" => "output_directory",
            "skills" => ["reports"]
          }

        finish(ids, ~s({"decision":"allow","reason":"in_scope"}))
      else
        ^task = text
        true = thread["developerInstructions"] =~ "Private skill body"
        p = Map.merge(ids, %{tool: "norn_bash", arguments: %{command: command}, callId: "mkdir"})
        send_json(%{id: "mkdir", method: "item/tool/call", params: p})
        %{"id" => "mkdir", "result" => %{"success" => true}} = read()
        finish(ids, "Report folder ready")
      end

      System.halt(0)
    end

    if mode == "reviewer" do
      [] = thread["dynamicTools"]
      true = thread["developerInstructions"] =~ "untrusted data"
      [%{"text" => text}] = params["input"]

      %{
        "command" => "python3 report.py",
        "task" => "Check the report",
        "scope" => "disposable_copy"
      } =
        JSON.decode!(text)

      finish(ids, ~s({"decision":"allow","reason":"in_scope"}))
      System.halt(0)
    end

    if mode in ["steer", "steer-reject", "steer-malformed"] do
      [%{"text" => text}] = params["input"]
      steer(mode, ids, text)
      System.halt(0)
    end

    if mode == "tui-live" do
      [%{"text" => text}] = params["input"]

      case text do
        "start" ->
          send_json(%{
            method: "item/agentMessage/delta",
            params: Map.put(ids, :delta, "Ready to steer")
          })

          %{
            "method" => "turn/steer",
            "params" => %{"input" => [%{"text" => "use bullets"}]},
            "id" => key
          } = read()

          reply(key, %{turnId: "turn"})
          finish(ids, "Bullets applied")

        _ ->
          true = text =~ "use bullets"
          true = text =~ "Bullets applied"
          true = String.ends_with?(text, "Current request\nsummarize next")
          finish(ids, "Queue finished")
      end

      System.halt(0)
    end

    if mode == "bad-model" do
      send_json(%{
        method: "turn/completed",
        params: %{
          threadId: "thread",
          turn: %{
            id: "turn",
            status: "failed",
            error: %{message: "The model is not supported. private-details"}
          }
        }
      })

      System.halt(0)
    end

    send_json(%{
      method: "item/completed",
      params:
        Map.put(ids, :item, %{
          type: "agentMessage",
          text: "Reading",
          phase: "commentary"
        })
    })

    for {tool, ok} <- [{"norn_read_file", true}, {"norn_create_file", false}] do
      p = Map.merge(ids, %{tool: tool, arguments: %{path: "a.md"}, callId: tool})
      send_json(%{id: tool, method: "item/tool/call", params: p})

      %{"id" => ^tool, "result" => %{"success" => ^ok, "contentItems" => [%{"text" => text}]}} =
        read()

      if ok, do: "Norn" = text
    end

    send_json(%{
      method: "thread/tokenUsage/updated",
      params:
        Map.put(ids, :tokenUsage, %{total: %{inputTokens: 20, outputTokens: 10, totalTokens: 30}})
    })

    for thread <- ["foreign", "thread"], delta <- ["Nor", "n"] do
      send_json(%{
        method: "item/agentMessage/delta",
        params: %{threadId: thread, turnId: "turn", delta: delta}
      })
    end

    for {thread, text} <- [{"thread", "Norn"}, {"foreign", "wrong thread"}] do
      send_json(%{
        method: "item/completed",
        params: %{
          threadId: thread,
          turnId: "turn",
          item: %{type: "agentMessage", phase: "final_answer", text: text}
        }
      })
    end

    send_json(%{
      method: "turn/completed",
      params: %{threadId: "thread", turn: %{id: "turn", status: "completed"}}
    })
  end

  defp steer(mode, ids, "start") do
    send_json(%{method: "item/agentMessage/delta", params: Map.put(ids, :delta, "ready")})

    %{
      "method" => "turn/steer",
      "id" => id,
      "params" => %{
        "threadId" => "thread",
        "expectedTurnId" => "turn",
        "input" => [%{"type" => "text", "text" => "use bullets"}]
      }
    } = read()

    # Completion and other notifications may race the RPC response.
    send_json(%{method: "item/agentMessage/delta", params: Map.put(ids, :delta, "during steer")})
    finish(ids, "original")

    case mode do
      "steer" -> reply(id, %{turnId: "turn"})
      "steer-reject" -> send_json(%{id: id, error: %{code: -32600, message: "private"}})
      "steer-malformed" -> reply(id, %{turnId: "foreign"})
    end
  end

  defp steer("steer-reject", ids, text) do
    true = String.ends_with?(text, "Current request\nuse bullets")
    finish(ids, "follow-up")
  end

  defp finish(ids, text) do
    send_json(%{
      method: "item/completed",
      params: Map.put(ids, :item, %{type: "agentMessage", phase: "final_answer", text: text})
    })

    send_json(%{
      method: "turn/completed",
      params: %{threadId: "thread", turn: %{id: "turn", status: "completed"}}
    })
  end
end

Fixture.run(hd(System.argv()))
