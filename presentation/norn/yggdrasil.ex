defmodule Norn.Yggdrasil do
  @moduledoc "Optional browser companion. No HTTP listener runs until explicitly requested."
  alias Norn.Yggdrasil.{Bridge, Server}

  @usage """
  norn yggdrasil [--demo | --control] [--open]

  Observe live service sessions and their activity on this computer.
  --demo     Explore four disposable sessions with an offline model.
  --control  Read conversations and act on the live service as your user.
  --open     Open the private link in your default browser.
  """

  def run(["--help"]), do: IO.puts(@usage)

  def run(args) do
    cond do
      args -- ~w(--control --demo --open) != [] or ("--demo" in args and "--control" in args) ->
        {:error, @usage}

      "--demo" in args ->
        with {:ok, demo} <- Norn.Demo.open() do
          try do
            serve(
              %Bridge{
                endpoint: :local,
                anchor: demo.anchor,
                access: :demo,
                realms: demo.realms,
                demo_root: demo.root
              },
              args
            )
          after
            Norn.Demo.close(demo.root)
          end
        end

      true ->
        access = if "--control" in args, do: :control, else: :observe
        serve(%Bridge{endpoint: Norn.Client.service(), access: access}, args)
    end
  end

  # A companion is owned by its terminal process, without linking failures
  # back into the terminal. It uses the exact same endpoint and journal scope.
  def companion(endpoint, id, access) when access in [:observe, :control] do
    with {:ok, _} <- Norn.Client.graph(endpoint, id),
         do: Server.start(%Bridge{endpoint: endpoint, anchor: id, access: access})
  end

  def stop(nil), do: :ok

  def stop(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  def link(nil), do: :unavailable

  def link(pid) do
    {:ok, Server.url(pid)}
  catch
    :exit, _ -> :unavailable
  end

  def launch(pid) do
    with {:ok, url} <- link(pid), do: open(url)
  end

  defp serve(bridge, args) do
    with {:ok, _} <- Norn.Client.graph(bridge.endpoint, bridge.anchor),
         {:ok, server} <- Server.start_link(bridge) do
      try do
        url = Server.url(server)
        IO.puts("Yggdrasil · #{label(bridge.access)}")
        IO.puts("Keep this link private. It grants access until the viewer stops.")
        IO.puts(url)
        if "--open" in args, do: open(url)
        wait()
      after
        GenServer.stop(server)
      end
    else
      {:error, :runtime_unavailable} ->
        {:error, "Start the service with norn start, or try norn yggdrasil --demo."}

      {:error, "invalid_request"} ->
        {:error,
         "This service predates the session graph. Restart it with the new executable when your work is saved."}

      error ->
        error
    end
  end

  defp label(:demo), do: "Offline demo · temporary files only"

  defp label(:control),
    do: "Control · prompts can use your account and approvals can run host tools"

  defp label(:observe), do: "Read only · live service"

  defp wait do
    if :io.getopts()[:stdin] == true do
      IO.gets("Press Enter to stop the viewer. ")
      :ok
    else
      receive do
        :stop -> :ok
      end
    end
  end

  defp open(url) do
    opener = if match?({:unix, :darwin}, :os.type()), do: "open", else: "xdg-open"
    # Keep the capability out of the browser launcher's command line.
    token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    file = Path.join(System.tmp_dir!(), "norn-open-#{token}.html")

    case File.write(file, "", [:exclusive]) do
      :ok ->
        File.chmod!(file, 0o600)
        File.write!(file, ~s(<meta http-equiv="refresh" content="0;url=#{url}">))

        Task.start(fn ->
          try do
            System.cmd(opener, [file], stderr_to_stdout: true)
            Process.sleep(10_000)
          rescue
            _ -> :ok
          after
            File.rm(file)
          end
        end)

      _ ->
        :ok
    end
  end
end
