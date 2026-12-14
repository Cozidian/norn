defmodule Norn.StreamingTest do
  use ExUnit.Case, async: true
  alias Norn.Streaming

  defp stream(provider, events) do
    bytes =
      Enum.map_join(events, fn e ->
        "data: " <> if(e == :done, do: "[DONE]", else: JSON.encode!(e)) <> "\r\n\r\n"
      end)

    emit = fn t -> send(self(), {:delta, t}) end

    state =
      for <<byte <- bytes>>, reduce: Streaming.new() do
        state ->
          assert {:ok, next} = Streaming.push(state, provider, <<byte>>, emit)
          next
      end

    Streaming.finish(state, provider, emit)
  end

  test "OpenAI emits UTF-8 across split chunks but requires a completed response" do
    delta = %{type: "response.output_text.delta", delta: "Åse"}
    assert {:error, :incomplete_response} = stream("openai", [delta])
    assert_received {:delta, "Åse"}

    assert {:ok, %{"status" => "completed"}} =
             stream("openai", [
               delta,
               %{type: "response.completed", response: %{status: "completed"}}
             ])
  end

  test "Anthropic joins fragmented tool arguments and usage" do
    events = [
      %{type: "message_start", message: %{usage: %{input_tokens: 2}}},
      %{
        type: "content_block_start",
        index: 0,
        content_block: %{type: "tool_use", id: "one", name: "read_file"}
      },
      %{type: "content_block_delta", index: 0, delta: %{partial_json: ~s({"path":)}},
      %{type: "content_block_delta", index: 0, delta: %{partial_json: ~s("a"})}},
      %{type: "content_block_stop", index: 0},
      %{type: "message_delta", delta: %{stop_reason: "tool_use"}, usage: %{output_tokens: 4}},
      %{type: "message_stop"}
    ]

    assert {:ok,
            %{
              "content" => [%{"input" => %{"path" => "a"}}],
              "usage" => %{"input_tokens" => 2, "output_tokens" => 4}
            }} = stream("anthropic", events)

    assert {:error, _} = stream("anthropic", Enum.drop(events, -1))
  end

  test "Google preserves tool parts, suppresses thought text and tracks usage" do
    assert {:ok,
            %{
              "candidates" => [%{"content" => %{"parts" => [_, _, _]}}],
              "usageMetadata" => %{"totalTokenCount" => 4}
            }} =
             stream("google", [
               %{
                 candidates: [
                   %{content: %{parts: [%{text: "silent", thought: true}, %{text: "hi"}]}}
                 ]
               },
               %{
                 candidates: [
                   %{
                     content: %{parts: [%{functionCall: %{name: "list_files"}}]},
                     finishReason: "STOP"
                   }
                 ],
                 usageMetadata: %{totalTokenCount: 4}
               }
             ])

    assert_received {:delta, "hi"}
    refute_received {:delta, "silent"}
  end

  test "OpenRouter considers later usage and reassembles a tool invocation before returning" do
    events = [
      %{
        choices: [
          %{
            delta: %{
              tool_calls: [
                %{index: 0, id: "req", function: %{name: "list_files", arguments: "{"}}
              ]
            }
          }
        ]
      },
      %{
        choices: [
          %{
            delta: %{tool_calls: [%{index: 0, function: %{arguments: "}"}}]},
            finish_reason: "tool_calls"
          }
        ]
      },
      %{choices: [], usage: %{total_tokens: 8}},
      :done
    ]

    assert {:ok,
            %{
              "choices" => [
                %{
                  "message" => %{
                    "tool_calls" => [%{"id" => "req", "function" => %{"arguments" => "{}"}}]
                  }
                }
              ],
              "usage" => %{"total_tokens" => 8}
            }} = stream("openrouter", events)
  end

  test "real httpc stream delivers Ollama chunks before the HTTP response ends" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5000)
        {:ok, _} = :gen_tcp.recv(socket, 0, 5000)

        :ok =
          :gen_tcp.send(
            socket,
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
          )

        send_chunk = fn msg ->
          bytes = JSON.encode!(msg) <> "\n"
          :gen_tcp.send(socket, [Integer.to_string(byte_size(bytes), 16), "\r\n", bytes, "\r\n"])
        end

        # Keep the headers in their own packet. httpc may buffer a coalesced
        # first chunk until it sees the next one.
        Process.sleep(100)
        send_chunk.(%{message: %{content: "early"}, done: false})

        receive do
          :finish -> :ok
        after
          4000 -> raise "missing early delta"
        end

        send_chunk.(%{
          message: %{content: " tail"},
          done: true,
          prompt_eval_count: 2,
          eval_count: 2
        })

        :gen_tcp.send(socket, "0\r\n\r\n")
        :gen_tcp.close(socket)
      end)

    {:ok, id} =
      Norn.session(model: {Norn.Models.Ollama, model: "offline", port: port}, stream: true)

    on_exit(fn -> Norn.close(id) end)
    Norn.attach(id)
    {:ok, run} = Norn.submit(id, "go")
    assert_receive {:norn, ^id, ^run, {:delta, "early"}}, 3000
    send(server.pid, :finish)
    Task.await(server)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "early tail"}}}, 2000
  end
end
