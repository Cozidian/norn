defmodule Norn do
  @moduledoc """
  Run, observe and fork sessions on a single BEAM node.

  Sessions own conversations. Environments own workspaces. A session needs
  neither a filesystem nor any tools unless its caller grants them.
  """
  alias Norn.{Environment, Session, Tool}
  @type session :: String.t()

  @doc "Open an existing directory once. Pass the returned pid to sessions that share it."
  def environment(path, opts \\ []) do
    opts = Keyword.validate!(opts, [:backend])
    Environment.open(path, Keyword.get(opts, :backend, :local))
  end

  @doc """
  Start a supervised conversation. Provide a model module or {module, options}.
  Optional keys are :environment, :tools, :system and :max_steps (default 12).
  """
  def session(opts) do
    opts = Keyword.validate!(opts, [:environment, :provider, :model, :system, :tools, :max_steps])

    history =
      case Keyword.get(opts, :system) do
        nil -> []
        text when is_binary(text) -> [%{role: :system, content: text}]
      end

    open_session(opts, history)
  end

  @doc "Save completed turns of an idle session to a new private JSON file."
  def checkpoint(id, path) do
    case info(id) do
      %{active: nil, history: messages} -> Norn.Checkpoint.save(path, messages)
      %{active: _} -> {:error, :busy}
      error -> error
    end
  end

  @doc "Open a saved conversation with a fresh model, environment and tool grants."
  def resume(path, opts) do
    opts = Keyword.validate!(opts, [:environment, :provider, :model, :tools, :max_steps])
    with {:ok, history} <- Norn.Checkpoint.load(path), do: open_session(opts, history)
  end

  defp open_session(opts, history) do
    env = Keyword.get(opts, :environment)
    steps = Keyword.get(opts, :max_steps, 12)

    with {:ok, model} <- resolve_model(opts[:provider], opts[:model]),
         true <- is_integer(steps) and steps > 0,
         :ok <- check_environment(env),
         {:ok, catalog} <- Tool.catalog(Keyword.get(opts, :tools, [])) do
      start(%{model: model, environment: env, catalog: catalog, max_steps: steps}, history)
    else
      false -> {:error, :invalid_max_steps}
      error -> error
    end
  end

  defp resolve_model(nil, nil), do: {:error, :missing_model}
  defp resolve_model(nil, m) when is_atom(m), do: {:ok, {m, []}}
  defp resolve_model(nil, {m, args}) when is_atom(m) and is_list(args), do: {:ok, {m, args}}
  defp resolve_model(provider, model), do: Norn.Providers.resolve(provider || "ollama", model)

  @doc "Run one prompt and wait for its final answer."
  def prompt(id, text) when is_binary(text), do: call(id, {:prompt, text, :sync})

  @doc "Start a prompt and return its run reference. Attach first to receive events."
  def submit(id, text) when is_binary(text), do: call(id, {:prompt, text, :async})

  @doc "Return a snapshot and subscribe the caller to {:norn, session_id, run_ref, event} messages."
  def attach(id), do: call(id, :attach)

  @doc "Unsubscribe this caller without interrupting a run."
  def detach(id), do: call(id, :detach)

  @doc "Get the session's tool names, environment pid, completed history and active run."
  def info(id), do: call(id, :info)

  @doc "Stop the model loop. Previously dispatched environment operations may finish."
  def cancel(id), do: call(id, :cancel)

  @doc "Live session IDs on this node."
  def sessions do
    Registry.select(Norn.Registry, [{{{:session, :"$1"}, :_, :_}, [], [:"$1"]}])
  end

  @doc """
  Branch an idle session into a new directory. Copy regular files, including
  uncommitted edits. Skip .git, symlinks and special files. Preserve the parent
  backend unless :backend is set. Pass context: :empty to keep only system text.
  """
  def fork(id, opts) do
    opts = Keyword.validate!(opts, [:into, :backend, :context])
    into = Keyword.fetch!(opts, :into)
    context = Keyword.get(opts, :context, :inherit)

    with true <- context in [:inherit, :empty],
         {:ok, config, history, backend} <- call(id, {:fork, into}),
         {:ok, env} <- environment(into, backend: Keyword.get(opts, :backend, backend)) do
      messages =
        if context == :inherit, do: history, else: Enum.filter(history, &(&1.role == :system))

      case start(%{config | environment: env}, messages) do
        {:error, _} = error ->
          close_environment(env)
          error

        result ->
          result
      end
    else
      false -> {:error, :invalid_context}
      error -> error
    end
  end

  @doc "Stop a session. Its workspace and other sessions remain available."
  def close(id) do
    GenServer.stop(via(id))
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
  end

  @doc "Stop an environment and all sessions using it. Keep its files."
  def close_environment(env), do: Environment.close(env)

  defp check_environment(nil), do: :ok

  defp check_environment(pid) when is_pid(pid) do
    if Enum.any?(Registry.keys(Norn.Registry, pid), &match?({:environment, _}, &1)),
      do: :ok,
      else: {:error, :invalid_environment}
  end

  defp check_environment(_), do: {:error, :invalid_environment}

  defp start(config, history) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    case DynamicSupervisor.start_child(Norn.Sessions, {Session, {id, config, history}}) do
      {:ok, _} -> {:ok, id}
      error -> error
    end
  end

  defp via(id), do: {:via, Registry, {Norn.Registry, {:session, id}}}

  defp call(id, message) do
    GenServer.call(via(id), message, :infinity)
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
    :exit, {:normal, _} -> {:error, :session_closed}
  end
end
