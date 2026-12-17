defmodule Norn.TUI do
  @moduledoc "Full-screen terminal client. All inference and approvals belong to Norn sessions."
  alias Norn.TUI.{Input, State, View}

  def available? do
    opts = :io.getopts()
    opts[:stdin] == true and opts[:stdout] == true and System.get_env("TERM") != "dumb"
  end

  def start(%{"session" => _, "ephemeral" => true}), do: {:error, :service_requires_journal}

  def start(flags) do
    if available?() do
      with {:ok, state} <- init(flags), do: raw(fn -> run(state) end)
    else
      {:error, "The TUI needs a terminal. Use norn chat --plain or norn ask."}
    end
  end

  defp init(%{"ephemeral" => true} = flags) do
    with {:ok, config} <- Norn.Client.prepare(flags),
         do: {:ok, State.init(config, flags["resume"], State.setup?(flags))}
  end

  defp init(flags) do
    with {:ok, _} <- Norn.CLI.Service.ensure() do
      case flags do
        %{"session" => id} -> State.connect(id)
        %{"resume_history" => target} -> State.resume(target, Norn.Client.service())
        _ -> State.shared(flags, State.setup?(flags))
      end
    end
  end

  defp raw(fun) do
    with :ok <- :shell.start_interactive({:noshell, :raw}) do
      try do
        # OTP raw mode leaves ISIG enabled on Linux. Receive Ctrl-C as input
        # so a cancellation can unwind through the normal session API.
        input = "/proc/#{System.pid()}/fd/0"

        if File.exists?(input) && System.find_executable("stty") do
          System.cmd("stty", ["-F", input, "-isig", "-ixon", "-iexten"], stderr_to_stdout: true)
        end

        # Request SGR mouse reports while the alternate screen is active.
        # Otherwise many terminals turn wheel motion into prompt-history keys.
        IO.write("\e[?1049h\e[?2004h\e[?1006h\e[?1000h\e[2J")
        fun.()
      after
        :shell.start_interactive({:noshell, :cooked})
        IO.write("\e[0m\e[?25h\e[?1000l\e[?1006l\e[?2004l\e[?1049l")
      end
    end
  end

  defp run(state) do
    owner = self()
    reader = spawn_link(fn -> Input.read(owner) end)
    {:ok, timer} = :timer.send_interval(80, :tick)
    display = %{size: size(), tick: 0, color: is_nil(System.get_env("NO_COLOR")), previous: []}

    try do
      loop(state, draw(state, display), "", nil, false)
    after
      :timer.cancel(timer)
      Process.unlink(reader)
      Process.exit(reader, :kill)
    end
  end

  defp loop(s, display, buffer, timer, dirty) do
    receive do
      :tick ->
        size = size()
        changed = display.size != size
        display = %{display | size: size, tick: display.tick + 1}
        display = if changed, do: %{display | previous: []}, else: display
        refreshed = State.refresh(s, display.tick)

        display =
          if dirty || changed || (s.run && !s.approval) || s.job || refreshed != s,
            do: draw(refreshed, display),
            else: display

        s = refreshed
        loop(s, display, buffer, timer, false)

      {:input, bytes} ->
        if timer, do: :erlang.cancel_timer(timer)
        {keys, pending} = Input.decode(buffer <> bytes)

        timer =
          if pending == "\e",
            do: :erlang.start_timer(60, self(), :escape)

        dispatch(keys, s, display, pending, timer)

      {:timeout, ref, :escape} when ref == timer ->
        dispatch([:escape], s, display, "", nil)

      :eof ->
        State.key(s, :quit)
        :ok

      {:open_viewer, pid} ->
        if s.viewer == pid, do: Norn.Yggdrasil.launch(pid)
        loop(s, display, buffer, timer, dirty)

      event ->
        loop(State.event(s, event), display, buffer, timer, true)
    end
  end

  defp dispatch(keys, s, display, buffer, timer) do
    result =
      Enum.reduce_while(keys, s, fn key, state ->
        key =
          if key in [:page_up, :page_down, :wheel_up, :wheel_down],
            do: {key, display.size},
            else: key

        case State.key(state, key) do
          :quit -> {:halt, :quit}
          updated -> {:cont, updated}
        end
      end)

    if result == :quit do
      :ok
    else
      display = if :redraw in keys, do: %{display | previous: []}, else: display
      loop(result, display, buffer, timer, true)
    end
  end

  defp size do
    with {:ok, cols} when cols > 0 <- :io.columns(),
         {:ok, rows} when rows > 0 <- :io.rows() do
      {cols, rows}
    else
      _ -> {80, 24}
    end
  end

  defp draw(state, display) do
    {rows, {y, x}} = View.frame(state, display.size, display.tick, display.color)

    updates =
      for {line, i} <- Enum.with_index(rows), line != Enum.at(display.previous, i) do
        ["\e[#{i + 1};1H\e[2K", line]
      end

    cursor = if state.approval && !state.menu, do: "", else: "\e[#{y};#{x}H\e[?25h"
    IO.write(["\e[?25l", updates, cursor])
    %{display | previous: rows}
  end
end
