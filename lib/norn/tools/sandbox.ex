defmodule Norn.Tools.Sandbox do
  @moduledoc """
  Fixed Linux Bubblewrap profiles. Git gets a read-only working tree with
  repository config and hooks hidden. Test runners and reviewed scripts get
  a private, disposable copy of regular project files. Neither profile can
  fall back to a host command after failure.
  """
  alias Norn.{Access, Tools, Workspace}

  @bwrap "/usr/bin/bwrap"
  @timeout "/usr/bin/timeout"
  @limit "/usr/bin/prlimit"
  @runners ~w(node python3 bash sh ruby php)
  @tests [
    ["node", "--test"],
    ["python3", "-m", "pytest"],
    ["python3", "-m", "unittest"],
    ["pytest"],
    ["npm", "test"],
    ["mix", "test"],
    ["cargo", "test"],
    ["go", "test", "./..."]
  ]

  def installed? do
    :os.type() == {:unix, :linux} and Enum.all?([@bwrap, @timeout, @limit], &File.regular?/1)
  end

  # Bind the selected PATH executable, including standalone binaries from
  # version managers. Give a version/help request no project mount at all.
  def plan([{:start, [name, flag]}], config)
      when is_binary(name) and flag in ~w(--version --help) do
    with true <- Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_+.-]*\z/, name),
         true <- granted?(config) and installed?(),
         "/" <> _ = path <- System.find_executable(name),
         {:ok, identity} <- executable(path) do
      {:sandbox, :query, {path, flag, identity}}
    else
      _ -> nil
    end
  end

  # The literal parser has already rejected substitutions and operators.
  # Bind argv once. No user-supplied string is re-parsed by a shell.
  def plan([{:start, [bin | args] = argv}], config) when is_binary(bin) and length(args) <= 32 do
    with true <- Enum.all?(argv, &argument?/1),
         true <- granted?(config),
         true <- installed?() and File.regular?("/usr/bin/" <> bin) do
      cond do
        argv in @tests -> {:sandbox, :test, argv}
        script?(bin, args) -> {:sandbox, :script, argv}
        true -> nil
      end
    else
      _ -> nil
    end
  end

  def plan(_, _), do: nil

  defp granted?(config) do
    match?({Tools.Read, _}, config.catalog["read_file"]) and
      match?({Tools.Read, _}, config.catalog["list_files"]) and
      Access.action(config, "read_file") == :auto and
      Access.action(config, "list_files") == :allow
  end

  defp executable(path) do
    # System links will resolve inside the mount namespace. A standalone
    # binary must be a real executable, never an extra directory mount.
    with true <- Path.expand(path) == path and not Workspace.credential_path?(path),
         true <-
           Path.dirname(path) == "/usr/bin" or
             match?({:ok, _}, Workspace.resolve("/", Path.relative_to(path, "/"))),
         {:ok, %{type: :regular} = stat} <- File.stat(path, time: :posix),
         true <- Bitwise.band(stat.mode, 0o111) != 0 do
      {:ok, Map.take(stat, [:inode, :major_device, :size, :mtime, :ctime])}
    else
      _ -> {:error, :invalid_program}
    end
  end

  defp argument?(word) do
    is_binary(word) and Regex.match?(~r/\A[A-Za-z0-9_.+\/-]+\z/, word) and
      Path.type(word) == :relative and ".." not in Path.split(word) and
      not Workspace.credential_path?(word)
  end

  defp script?(bin, [file | _]) when bin in @runners,
    do:
      not String.starts_with?(file, "-") and
        Path.extname(file) in ~w(.js .mjs .cjs .py .sh .rb .php)

  defp script?("npm", ["run", name]), do: not String.starts_with?(name, "-")
  defp script?("make", [target]), do: not String.starts_with?(target, "-")
  defp script?(_, _), do: false

  def execute(_, {:query, {path, flag, identity}}) when flag in ~w(--version --help) do
    with :ok <- available(),
         {:ok, ^identity} <- executable(path) do
      {mounts, bin} =
        if Path.dirname(path) == "/usr/bin" do
          {[], path}
        else
          target = "/tool/" <> Path.basename(path)
          {["--ro-bind", path, target], target}
        end

      case isolated(["--dir", "/workspace" | mounts], [bin, flag]) do
        {:ok, output} -> {:ok, output <> "\nexit status 0"}
        error -> error
      end
    else
      {:ok, _} -> {:error, :program_changed}
      error -> error
    end
  end

  def execute(root, {:preview, dir, spec}) do
    if root == dir or String.starts_with?(dir, root <> "/"),
      do: preview(dir, spec),
      else: {:error, :invalid_preview}
  end

  def execute(root, {:git_status, flags}) do
    with :ok <- available(),
         {:ok, mounts} <- git_mounts(root) do
      git = ~w(/usr/bin/git --no-optional-locks --no-pager -c core.fsmonitor=false
               -c core.hooksPath=/dev/null status --ignore-submodules=all)

      isolated(mounts, git ++ flags)
    end
  end

  def execute(root, {:copy, [bin | args]}) do
    with :ok <- available(),
         {:ok, sources} <- sources(root) do
      mounts = ~w(--dir /source --size 134217728 --tmpfs /workspace) ++ sources
      # Only this fixed bootstrap runs as shell code. The reviewed arguments
      # remain separate, including the executable path.
      bootstrap = ~S(cp -R /source/. /workspace/ && exec "$@")
      argv = ["/bin/sh", "-c", bootstrap, "norn", "/usr/bin/" <> bin | args]

      case isolated(mounts, argv) do
        {:ok, text} ->
          {:ok, "[sandbox · changes discarded]\n" <> text <> "\nexit status 0"}

        {:error, reason} ->
          {:error, "[sandbox · changes discarded]\n" <> Norn.Protocol.error(reason)}
      end
    end
  end

  defp available, do: if(installed?(), do: :ok, else: {:error, :sandbox_unavailable})

  defp git_mounts(root) do
    with {:ok, dir} <- Workspace.resolve(root, ".git"),
         {:ok, %{type: :directory}} <- File.lstat(dir) do
      # Mount only the index, refs and object data. In particular exclude
      # filter commands, includes, hooks, optional helpers and worktree links.
      paths = ~w(HEAD index objects refs packed-refs info/exclude shallow)

      git =
        for name <- paths,
            {:ok, src} <- [Workspace.resolve(dir, name)],
            File.exists?(src),
            reduce: [] do
          acc -> ["--ro-bind", src, "/workspace/.git/" <> name | acc]
        end

      {:ok,
       ["--ro-bind", root, "/workspace", "--tmpfs", "/workspace/.git"] ++
         git ++
         ["--remount-ro", "/workspace/.git"]}
    else
      {:error, :enoent} -> {:error, :not_a_git_repository}
      _ -> {:error, :unsupported_git_workspace}
    end
  end

  # Bind individual regular files instead of mounting a possibly sensitive
  # tree or making a temporary copy on the host. Bound size and argv length.
  defp sources(root) do
    root
    |> Workspace.paths(skip: ~w(node_modules _build deps target), skip_hidden: true)
    |> Stream.reject(&Workspace.credential_path?/1)
    |> Enum.reduce_while({[], 0, 0, 0}, fn path, {acc, bytes, argc, count} ->
      with {:ok, src} <- Workspace.resolve(root, path),
           {:ok, %{type: :regular, size: size}} <- File.lstat(src),
           dest = "/source/" <> path,
           length = argc + byte_size(src) + byte_size(dest) + 32,
           true <- count < 2048 and length < 524_288 and size + bytes <= 67_108_864 do
        {:cont, {["--ro-bind", src, dest | acc], size + bytes, length, count + 1}}
      else
        false -> {:halt, {:error, :sandbox_copy_limit}}
        _ -> {:halt, {:error, :sandbox_source_changed}}
      end
    end)
    |> case do
      {args, _, _, _} -> {:ok, args}
      error -> error
    end
  end

  @external_resource Path.expand("../../../priv/preview.js", __DIR__)
  @renderer File.read!(@external_resource)
  @static ~w(.html .htm .css .js .mjs .svg .png .jpg .jpeg .webp .gif .woff .woff2 .ttf .ico)

  defp preview(dir, spec) do
    with :ok <- available(),
         true <- File.regular?("/usr/bin/node"),
         bin when is_binary(bin) <-
           Enum.find(~w(/usr/lib/chromium/chromium /usr/bin/chromium), &File.regular?/1),
         {:ok, _} <- Workspace.resolve("/", Path.relative_to(dir, "/")),
         {:ok, mounts} <- assets(dir, spec),
         argv = ["/usr/bin/node", "-e", @renderer, JSON.encode!(spec), bin],
         {:ok, data} <- isolated(["--dir", "/workspace" | mounts], argv, :preview),
         {:ok, <<255, 216, 255, _::binary>>} <- Base.decode64(data) do
      {:image, "Rendered #{spec.path} · #{spec.width}×#{spec.height}",
       "data:image/jpeg;base64," <> data}
    else
      missing when missing in [nil, false] -> {:error, :node_and_chromium_required}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :preview_failed}
    end
  end

  defp assets(dir, spec) do
    paths =
      if spec.page do
        Workspace.paths(dir, skip: ~w(node_modules _build deps target), skip_hidden: true)
        |> Stream.filter(
          &(Path.extname(String.downcase(&1)) in @static and Norn.Approval.ordinary?(&1))
        )
      else
        [spec.path]
      end

    paths
    |> Enum.reduce_while({[], 0, 0}, fn path, {acc, bytes, count} ->
      with {:ok, src} <- Workspace.resolve(dir, path),
           {:ok, %{type: :regular, size: size}} <- File.lstat(src),
           true <- count < 256 and byte_size(src) <= 1024 and bytes + size <= 33_554_432 do
        {:cont, {["--ro-bind", src, "/workspace/" <> path | acc], bytes + size, count + 1}}
      else
        false -> {:halt, {:error, :preview_asset_limit}}
        _ -> {:halt, {:error, :sandbox_source_changed}}
      end
    end)
    |> case do
      {files, _, _} ->
        if ("/workspace/" <> spec.path) in files,
          do: {:ok, files},
          else: {:error, :preview_source_missing}

      error ->
        error
    end
  end

  defp isolated(mounts, argv, profile \\ :shell) do
    opts = ~w(--unshare-all --unshare-user --disable-userns --die-with-parent
              --new-session --cap-drop ALL --clearenv --setenv PATH /usr/bin:/bin
              --setenv HOME /tmp --setenv LANG C.UTF-8 --setenv GIT_CONFIG_NOSYSTEM 1
              --ro-bind /usr/bin /usr/bin --ro-bind /usr/lib /usr/lib
              --ro-bind-try /usr/lib64 /usr/lib64 --ro-bind-try /lib64 /lib64
              --ro-bind /lib /lib --symlink usr/bin /bin
              --dev /dev --proc /proc --size 67108864 --tmpfs /tmp)

    {shared, limit} =
      case profile do
        :shell ->
          {~w(--ro-bind /usr/share /usr/share), 65_536}

        :preview ->
          dirs =
            ~w(/etc/fonts /usr/share/fonts /usr/share/fontconfig /usr/share/icu /usr/share/nodejs /var/cache/fontconfig)

          {Enum.flat_map(dirs, &["--ro-bind-try", &1, &1]), 1_048_576}
      end

    limits = ~w(--cpu=12 --fsize=67108864 --nofile=512 --nproc=512 --core=0 --)

    args =
      opts ++
        shared ++ mounts ++ ~w(--remount-ro / --chdir /workspace --) ++ [@limit | limits] ++ argv

    env = for {key, _} <- System.get_env(), do: {String.to_charlist(key), false}
    Tools.Host.capture(@timeout, @bwrap, args, "/", env, limit)
  end
end
