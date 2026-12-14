defmodule Norn.AuthTest do
  use ExUnit.Case
  @moduletag :tmp_dir
  alias Norn.Auth

  setup %{tmp_dir: tmp} do
    vars = ~w(PATH XDG_DATA_HOME NORN_GOOGLE_PROJECT OPENROUTER_API_KEY)
    old = Map.new(vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {name, val} <- old,
          do: if(val, do: System.put_env(name, val), else: System.delete_env(name))
    end)

    System.put_env("PATH", tmp <> ":" <> old["PATH"])
    System.put_env("XDG_DATA_HOME", tmp)
    System.delete_env("OPENROUTER_API_KEY")
    :ok
  end

  defp mock(tmp, command, script) do
    path = Path.join(tmp, command)
    File.write!(path, "#!/bin/sh\nset -eu\n" <> script)
    File.chmod!(path, 0o700)
  end

  test "keyring receives the key only on stdin, with an environment override", %{tmp_dir: tmp} do
    mock(tmp, "secret-tool", ~S"""
    file="$XDG_DATA_HOME/mock-key"
    case "$*" in
      *fixture*) exit 2;;
    esac
    case "$1" in
      store) cat > "$file";;
      lookup) test -s "$file" && cat "$file";;
      clear) : > "$file";;
    esac
    """)

    assert {:error, {:missing_key, "OPENROUTER_API_KEY"}} = Auth.fetch("openrouter")
    assert :ok = Auth.store("openrouter", "fixture-secret")
    assert {:ok, "fixture-secret"} = Auth.fetch("openrouter")
    System.put_env("OPENROUTER_API_KEY", "from-env")
    assert {:ok, "from-env"} = Auth.fetch("openrouter")
    System.put_env("OPENROUTER_API_KEY", "ab\ninjected")
    assert {:error, :invalid_key} = Auth.fetch("openrouter")
    System.delete_env("OPENROUTER_API_KEY")
    assert :ok = Auth.forget("openrouter")
    assert {:error, {:missing_key, _}} = Auth.fetch("openrouter")
  end

  test "Google OAuth uses a private gcloud profile and supplies the explicit quota project", %{
    tmp_dir: tmp
  } do
    mock(tmp, "gcloud", ~S"""
    test "$CLOUDSDK_CONFIG" = "$XDG_DATA_HOME/norn/google"
    test "$1" = auth
    test "$2" = application-default
    case "$3" in
      print-access-token) echo mock-token;;
      login) test "$4" = "--client-id-file=$XDG_DATA_HOME/client.json";;
      revoke) exit 0;;
      *) exit 1;;
    esac
    """)

    System.put_env("NORN_GOOGLE_PROJECT", "test-project")
    assert :ok = Norn.GoogleAuth.login(Path.join(tmp, "client.json"))

    tx = fn :get, _, headers, _, _ ->
      assert {"authorization", "Bearer mock-token"} in headers
      assert {"x-goog-user-project", "test-project"} in headers
      refute List.keymember?(headers, "x-goog-api-key", 0)
      {:ok, 200, [], ~s({"models":[]})}
    end

    assert {:ok, []} = Norn.Providers.models(:google, transport: tx)
    assert :ok = Norn.GoogleAuth.logout()
  end
end
