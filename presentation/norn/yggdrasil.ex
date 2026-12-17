defmodule Norn.Yggdrasil do
  @moduledoc "The browser client. No HTTP listener runs until explicitly requested."
  alias Norn.Yggdrasil.{Bridge, Server}

  @usage """
  norn yggdrasil [--no-open] [--demo]

  Start or reuse Norn and open your live conversations in the browser.
  --no-open  Print the private link without launching a browser.
  --demo     Explore a disposable workspace with an offline model.
  """

  def run(["--help"]), do: IO.puts(@usage)

  def run(args) do
    cond do
      args -- ~w(--control --demo --open --no-open) != [] or
        ("--open" in args and "--no-open" in args) or ("--demo" in args and "--control" in args) ->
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
        with {:ok, _} <- Norn.CLI.Service.ensure() do
          serve(%Bridge{endpoint: Norn.Client.service(), access: :control}, args)
        end
    end
  end

  # A companion is owned by its terminal process, without linking failures
  # back into the terminal. It uses the exact same endpoint and journal scope.
  def companion(endpoint, id) do
    with {:ok, _} <- Norn.Client.graph(endpoint, id),
         do: Server.start(%Bridge{endpoint: endpoint, anchor: id, access: :control})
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
        IO.puts("Keep this link private. It grants control until the browser server stops.")
        IO.puts(url)
        unless "--no-open" in args, do: open(url)
        wait()
      after
        GenServer.stop(server)
      end
    else
      {:error, :runtime_unavailable} ->
        {:error, "The Norn service disconnected. Run norn yggdrasil to reconnect."}

      {:error, "invalid_request"} ->
        {:error,
         "This service predates the session graph. Restart it with the new executable when your work is saved."}

      error ->
        error
    end
  end

  defp label(:demo), do: "Offline demo · temporary files only"

  defp label(:control),
    do: "Live sessions · prompts can use your account and approvals can run host tools"

  defp wait do
    if :io.getopts()[:stdin] == true do
      IO.gets("Press Enter to stop the browser server. ")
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
