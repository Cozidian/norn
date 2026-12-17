defmodule Norn.ArchitectureTest do
  use ExUnit.Case, async: true

  # Discover modules by source path, including any future presentation clients.
  # The core-only CI compile additionally catches macros, structs and imports.
  defp modules do
    for module <- Application.spec(:norn, :modules) do
      {:ok, {^module, chunks}} =
        :beam_lib.chunks(:code.which(module), [:compile_info, :atoms, :imports])

      source = chunks[:compile_info][:source] |> to_string() |> Path.relative_to_cwd()
      {module, source, chunks}
    end
  end

  test "runtime modules never reference presentation modules or terminal IO" do
    {ui, core} =
      Enum.split_with(modules(), fn {_, path, _} -> String.starts_with?(path, "presentation/") end)

    assert Enum.any?(core, &(elem(&1, 0) == Norn.Session))
    if Mix.env() == :core, do: assert(ui == []), else: assert(ui != [])
    clients = MapSet.new(ui, &elem(&1, 0))

    for {mod, path, chunks} <- core do
      assert String.starts_with?(path, "lib/"), path
      refute presentation?(mod), path

      for {_, dep} <- chunks[:atoms] do
        refute dep in clients or presentation?(dep), "#{inspect(mod)} depends on #{inspect(dep)}"
      end

      for {dep, f, a} <- chunks[:imports] do
        refute dep in [:shell, :io, IO.ANSI] or
                 (dep == IO and
                    {f, a} not in [
                      {:binread, 2},
                      {:binwrite, 2},
                      {:iodata_length, 1},
                      {:iodata_to_binary, 1}
                    ]),
               "#{inspect(mod)} calls #{inspect(dep)}.#{f}/#{a}"
      end
    end
  end

  defp presentation?(atom) do
    name = Atom.to_string(atom)

    Enum.any?(
      ~w(Norn.TUI Norn.Yggdrasil Norn.Demo Norn.CLI Norn.Doctor Norn.Feedback Norn.Arguments Norn.ProviderCLI Norn.Terminal Mix.Tasks.Norn),
      fn prefix ->
        name == "Elixir." <> prefix or String.starts_with?(name, "Elixir." <> prefix <> ".")
      end
    )
  end

  test "interactive clients never manage tools, workspaces or processes in the runtime directly" do
    for {mod, path, chunks} <- modules(),
        String.starts_with?(path, ["presentation/norn/tui", "presentation/norn/yggdrasil"]),
        {dep, f, a} <- chunks[:imports] do
      refute dep in [
               Norn,
               Norn.Session,
               Norn.Access,
               Norn.Options,
               Norn.Environment,
               Norn.Memory,
               Norn.Workspace,
               Norn.Server,
               Norn.Journal,
               Norn.Providers,
               Norn.Auth,
               Norn.HTTP,
               Norn.Runtime
             ] or
               String.starts_with?(
                 Atom.to_string(dep),
                 ~w(Elixir.Norn.Tools. Elixir.Norn.Models. Elixir.Norn.Agents.)
               ),
             "#{inspect(mod)} calls #{inspect(dep)}.#{f}/#{a} directly"
    end
  end

  test "the turn loop knows no concrete model or agent adapter" do
    {_, _, chunks} = Enum.find(modules(), &(elem(&1, 0) == Norn.Loop))

    for {_, dep} <- chunks[:atoms] do
      refute String.starts_with?(Atom.to_string(dep), ~w(Elixir.Norn.Models. Elixir.Norn.Agents.))
    end
  end
end
