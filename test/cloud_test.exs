defmodule Norn.CloudTest do
  use ExUnit.Case
  alias Norn.{Auth, Providers}

  @moduletag :tmp_dir
  @adapters [
    {"openai", Norn.Models.OpenAI},
    {"openrouter", Norn.Models.OpenRouter},
    {"google", Norn.Models.Gemini},
    {"anthropic", Norn.Models.Anthropic}
  ]

  defmodule Count do
    @behaviour Norn.Tool
    def tools, do: [%{name: "count", description: "Length", fields: %{"text" => "Text"}}]
    def call("count", %{"text" => s}, nil), do: {:ok, Integer.to_string(String.length(s))}
  end

  defmodule Custom do
    @behaviour Norn.Model
    def chat(_, _, opts), do: {:ok, opts[:model]}
    def models(_), do: {:ok, ["private-model"]}
  end

  test "an application can register a model provider without modifying Norn" do
    old = Application.get_env(:norn, :providers)

    on_exit(fn ->
      if old,
        do: Application.put_env(:norn, :providers, old),
        else: Application.delete_env(:norn, :providers)
    end)

    Application.put_env(:norn, :providers, %{"studio" => Custom})
    assert "studio" in Providers.list()
    assert {:ok, ["private-model"]} = Providers.models("studio")
    assert {:ok, id} = Norn.session(provider: "studio", model: "private-model")
    assert {:ok, "private-model"} = Norn.prompt(id, "hello")
    Norn.close(id)
  end

  setup do
    vars = ["NORN_GOOGLE_PROJECT" | Enum.flat_map(Providers.list(), &Auth.variables/1)]
    old = Map.new(vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    System.delete_env("NORN_GOOGLE_PROJECT")

    for {provider, _} <- @adapters do
      System.put_env(hd(Auth.variables(provider)), "fixture-#{provider}")
    end

    :ok
  end

  defp transport(responses) do
    test = self()
    {:ok, queue} = Agent.start_link(fn -> responses end)

    fn method, url, headers, body, _timeout ->
      send(test, {:request, method, url, Map.new(headers), JSON.decode!(JSON.encode!(body))})
      value = Agent.get_and_update(queue, fn [item | rest] -> {item, rest} end)
      {:ok, 200, [{"x-ratelimit-remaining-requests", "42"}], JSON.encode!(value)}
    end
  end

  for {provider, module} <- @adapters do
    test "#{provider} carries a rendered tool image alongside its tool result" do
      provider = unquote(provider)
      module = unquote(module)
      opts = [model: "test", transport: transport([List.last(responses(provider))])]
      bytes = Base.encode64("fixture jpeg")

      messages = [
        %{role: :user, content: "inspect"},
        %{
          role: :assistant,
          calls: [%{name: "view_image", arguments: %{"path" => "icon.svg"}, id: "img"}]
        },
        %{
          role: :tool,
          name: "view_image",
          call_id: "img",
          content: "Rendered icon",
          image: "data:image/jpeg;base64," <> bytes
        }
      ]

      assert {:ok, _, _} = module.chat(messages, [], opts)
      assert_received {:request, :post, _, _, body}
      assert JSON.encode!(body) =~ bytes
      assert JSON.encode!(body) =~ "Rendered icon"
    end

    test "#{provider} image goes to the model without entering the checkpoint", %{tmp_dir: dir} do
      provider = unquote(provider)
      module = unquote(module)
      opts = [model: "test", transport: transport([List.last(responses(provider))])]

      bytes =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

      path = Path.join(dir, "sample.png")
      File.write!(path, Base.decode64!(bytes))
      assert {:ok, url} = Norn.Image.load(path)
      {:ok, id} = Norn.session(model: {module, opts}, image: url)
      assert {:ok, _} = Norn.prompt(id, "inspect")
      assert_received {:request, :post, _, _, body}
      assert JSON.encode!(body) =~ bytes
      file = Path.join(dir, "turn.json")
      assert :ok = Norn.checkpoint(id, file)
      refute File.read!(file) =~ bytes
      Norn.close(id)
    end

    test "#{provider} routes parallel tool results by ID and keeps credentials and opaque state out of checkpoints",
         %{tmp_dir: dir} do
      provider = unquote(provider)
      module = unquote(module)
      model = "test-model"
      assert {:ok, {^module, [model: ^model]}} = Providers.resolve(provider, model)
      opts = [model: model, transport: transport(responses(provider))]
      {:ok, session} = Norn.session(model: {module, opts}, tools: [Count], system: "Be brief")
      on_exit(fn -> Norn.close(session) end)
      {:ok, _} = Norn.attach(session)
      assert {:ok, "Counts are 1 and 3"} = Norn.prompt(session, "Check")
      assert_received {:request, :post, url, headers, first}
      assert_received {:request, :post, ^url, ^headers, second}
      assert first["tools"] != []
      verify(provider, url, headers, second)
      assert_received {:norn, ^session, _, {:usage, _}}
      info = Norn.info(session)
      assert info.selection.provider == provider
      assert info.usage.reports == 2
      assert info.usage.totals.total_tokens == 16
      assert info.usage.limits["x-ratelimit-remaining-requests"] == "42"

      if provider == "openrouter" do
        assert info.usage.totals.cost_usd == 0.002
        assert info.usage.coverage.cost_usd == 1
      else
        refute Map.has_key?(info.usage.totals, :cost_usd)
      end

      assert [
               _,
               _,
               %{calls: [%{id: "a"}, %{id: "b"}]},
               %{call_id: "a", content: "1"},
               %{call_id: "b", content: "3"},
               _
             ] = info.history

      file = Path.join(dir, "session.norn.json")
      assert :ok = Norn.checkpoint(session, file)
      refute File.read!(file) =~ "fixture-"
      refute File.read!(file) =~ "private-block"
      assert {:ok, other} = Norn.resume(file, model: TestModel)
      assert Norn.info(other).history == info.history
      assert Norn.info(other).usage.reports == 0
      Norn.close(other)
    end
  end

  defp calls(fn_call),
    do: Enum.map([{"a", "A"}, {"b", "Bøø"}], fn {id, s} -> fn_call.(id, %{text: s}) end)

  defp responses("openai") do
    tools =
      calls(fn id, args ->
        %{type: "function_call", call_id: id, name: "count", arguments: JSON.encode!(args)}
      end)

    usage = %{input_tokens: 5, output_tokens: 3, total_tokens: 8}

    [
      %{
        status: "completed",
        output: [%{type: "reasoning", encrypted_content: "private-block"} | tools],
        usage: usage
      },
      %{
        status: "completed",
        output: [
          %{type: "message", content: [%{type: "output_text", text: "Counts are 1 and 3"}]}
        ],
        usage: usage
      }
    ]
  end

  defp responses("openrouter") do
    tools =
      calls(fn id, args ->
        %{type: "function", id: id, function: %{name: "count", arguments: JSON.encode!(args)}}
      end)

    usage = %{prompt_tokens: 5, completion_tokens: 3, total_tokens: 8}

    [
      %{
        choices: [
          %{
            finish_reason: "tool_calls",
            message: %{
              role: "assistant",
              tool_calls: tools,
              reasoning_details: [%{data: "private-block"}]
            }
          }
        ],
        usage: Map.put(usage, :cost, 0.002)
      },
      %{
        choices: [%{finish_reason: "stop", message: %{content: "Counts are 1 and 3"}}],
        usage: usage
      }
    ]
  end

  defp responses("google") do
    tools =
      calls(fn id, args ->
        %{functionCall: %{name: "count", id: id, args: args}, thoughtSignature: "private-block"}
      end)

    for parts <- [tools, [%{text: "private-block", thought: true}, %{text: "Counts are 1 and 3"}]] do
      %{
        candidates: [%{finishReason: "STOP", content: %{role: "model", parts: parts}}],
        usageMetadata: %{promptTokenCount: 4, candidatesTokenCount: 2, totalTokenCount: 8}
      }
    end
  end

  defp responses("anthropic") do
    tools = calls(fn id, args -> %{type: "tool_use", name: "count", id: id, input: args} end)
    usage = %{input_tokens: 4, cache_read_input_tokens: 1, output_tokens: 3}

    [
      %{stop_reason: "tool_use", content: tools, usage: usage},
      %{
        stop_reason: "end_turn",
        content: [%{type: "text", text: "Counts are 1 and 3"}],
        usage: usage
      }
    ]
  end

  defp verify("openai", url, headers, body) do
    assert url == "https://api.openai.com/v1/responses"
    assert headers["authorization"] == "Bearer fixture-openai"
    assert body["store"] == false

    assert [
             _,
             _,
             %{"encrypted_content" => "private-block"},
             _,
             _,
             %{"type" => "function_call_output", "call_id" => "a", "output" => "1"},
             %{"call_id" => "b", "output" => "3"}
           ] = body["input"]
  end

  defp verify("openrouter", url, headers, body) do
    assert url == "https://openrouter.ai/api/v1/chat/completions"
    assert headers["authorization"] == "Bearer fixture-openrouter"

    assert [
             _,
             _,
             %{"reasoning_details" => [%{"data" => "private-block"}]},
             %{"tool_call_id" => "a", "content" => "1"},
             %{"tool_call_id" => "b", "content" => "3"}
           ] = body["messages"]
  end

  defp verify("google", url, headers, body) do
    assert url ==
             "https://generativelanguage.googleapis.com/v1beta/models/test-model:generateContent"

    assert headers["x-goog-api-key"] == "fixture-google"
    assert body["systemInstruction"] == %{"parts" => [%{"text" => "Be brief"}]}

    assert [
             _,
             %{"parts" => [%{"thoughtSignature" => "private-block"}, _]},
             %{
               "parts" => [
                 %{"functionResponse" => %{"id" => "a", "response" => %{"output" => "1"}}},
                 %{"functionResponse" => %{"id" => "b", "response" => %{"output" => "3"}}}
               ]
             }
           ] = body["contents"]
  end

  defp verify("anthropic", url, headers, body) do
    assert url == "https://api.anthropic.com/v1/messages"
    assert headers["x-api-key"] == "fixture-anthropic"
    assert headers["anthropic-version"] == "2023-06-01"
    assert body["system"] == "Be brief"

    assert [
             _,
             _,
             %{
               "role" => "user",
               "content" => [
                 %{"tool_use_id" => "a", "content" => "1"},
                 %{"tool_use_id" => "b", "content" => "3"}
               ]
             }
           ] = body["messages"]
  end

  test "provider names select an adapter, with no silent fallback or user-derived atoms" do
    assert {:error, :unknown_provider} = Norn.session(provider: "typo", model: "x")
    assert {:ok, id} = Norn.session(provider: :openrouter, model: "vendor/model")

    assert %{selection: %{provider: "openrouter", model: "vendor/model", kind: :model}} =
             Norn.info(id)

    Norn.close(id)
  end

  test "malformed tool arguments reject a whole batch before it runs" do
    [response, _] = responses("openai")

    broken =
      Map.update!(response, :output, fn calls ->
        List.update_at(calls, -1, &Map.put(&1, :arguments, "bad JSON"))
      end)

    {:ok, s} =
      Norn.session(
        model: {Norn.Models.OpenAI, model: "m", transport: transport([broken])},
        tools: [Count]
      )

    Norn.attach(s)
    assert {:error, :invalid_tool_calls} = Norn.prompt(s, "x")
    refute_received {:norn, ^s, _, {:tool_started, _, _}}
    Norn.close(s)
  end

  test "HTTP failure hides credential echoes and preserves rate limit hints" do
    tx = fn _, _, _, _, _ ->
      {:ok, 429, [{"retry-after", "45"}, {"set-cookie", "private"}], "fixture-openai"}
    end

    assert {:error, {:http, "openai", 429, %{"retry-after" => "45"} = limits}} =
             Providers.models(:openai, transport: tx)

    assert map_size(limits) == 1
  end

  test "catalog pagination, generation filter and quota lookup" do
    row = %{name: "models/test", supportedGenerationMethods: ["generateContent"]}

    tx =
      transport([%{models: [row, %{name: "embed"}], nextPageToken: "page+2"}, %{models: [row]}])

    assert {:ok, ["test"]} = Providers.models("google", transport: tx)
    assert_received {:request, :get, _, _, nil}
    assert_received {:request, :get, next, _, nil}
    assert next =~ "pageToken=page%2B2"
    tx = transport([%{data: [%{id: "x"}], has_more: true, last_id: "x"}, %{data: [%{id: "y"}]}])
    assert {:ok, ["x", "y"]} = Providers.models("anthropic", transport: tx)
    tx = transport([%{data: %{label: "private", limit_remaining: 5}}])
    assert {:ok, quota} = Providers.quota("openrouter", transport: tx)
    assert quota == %{"limit_remaining" => 5}
  end

  test "OpenRouter PKCE uses a fresh S256 challenge, never the key or verifier in the URL" do
    {url, verifier} = Auth.openrouter_url()
    refute url =~ verifier
    refute url =~ "fixture-openrouter"
    refute {url, verifier} == Auth.openrouter_url()
    query = URI.decode_query(URI.parse(url).query)
    assert query["code_challenge_method"] == "S256"

    assert query["code_challenge"] ==
             Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    assert {:ok, "issued"} =
             Auth.exchange("one-use", verifier, transport: transport([%{key: "issued"}]))

    assert_received {:request, :post, "https://openrouter.ai/api/v1/auth/keys", headers,
                     %{
                       "code" => "one-use",
                       "code_verifier" => ^verifier,
                       "code_challenge_method" => "S256"
                     }}

    assert headers == %{}
  end
end
