defmodule Norn.OllamaTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "local HTTP round trip with multiple tool calls and their results", %{tmp_dir: root} do
    File.write!(Path.join(root, "hello.md"), "Hei Åse")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :http_bin])

    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        first =
          answer(listener, %{
            content: "",
            tool_calls: [
              %{function: %{name: "read_file", arguments: %{path: "hello.md"}}},
              %{function: %{name: "read_file", arguments: %{path: "missing"}}}
            ]
          })

        second = answer(listener, %{content: "Read the document."})
        {first, second}
      end)

    {:ok, env} = Norn.environment(root)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(
        model: {Norn.Models.Ollama, model: "test", port: port, timeout: 5_000},
        tools: [Norn.Tools.Read],
        environment: env
      )

    assert {:ok, "Read the document."} = Norn.prompt(id, "Read this")
    {first, second} = Task.await(server)
    assert first["model"] == "test"
    assert first["stream"] == false
    assert Enum.map(first["tools"], & &1["function"]["name"]) == ["list_files", "read_file"]

    assert [
             %{"role" => "user"},
             %{"role" => "assistant", "tool_calls" => [_, _]},
             %{"role" => "tool", "tool_name" => "read_file", "content" => "Hei Åse"},
             %{"role" => "tool", "content" => "Error: :enoent"}
           ] = second["messages"]
  end

  defp answer(listener, message) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    {:ok, {:http_request, :POST, {:abs_path, "/api/chat"}, _}} = :gen_tcp.recv(socket, 0, 5_000)
    size = headers(socket, nil)
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, body} = :gen_tcp.recv(socket, size, 5_000)
    response = JSON.encode!(%{message: Map.put(message, :role, "assistant"), done: true})

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/json\r\n",
        "Content-Length: #{byte_size(response)}\r\n\r\n",
        response
      ])

    :gen_tcp.close(socket)
    JSON.decode!(body)
  end

  defp headers(socket, size) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} ->
        size

      {:ok, {:http_header, _, :"Content-Length", _, value}} ->
        headers(socket, String.to_integer(value))

      {:ok, {:http_header, _, _, _, _}} ->
        headers(socket, size)
    end
  end
end
