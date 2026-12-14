defmodule Norn.GoogleAuth do
  @moduledoc "Optional Google OAuth via gcloud with a separate application-default credentials directory."
  @scopes "https://www.googleapis.com/auth/cloud-platform,https://www.googleapis.com/auth/generative-language.retriever"

  def login(file, output \\ "") do
    interactive(
      ["login", "--client-id-file=" <> Path.expand(file), "--scopes=" <> @scopes],
      output
    )
  end

  def logout(output \\ ""), do: interactive(["revoke", "--quiet"], output)

  defp interactive(args, output) do
    with {:ok, cmd, env} <- configuration() do
      case System.cmd(cmd, ["auth", "application-default" | args], env: env, into: output) do
        {_, 0} -> :ok
        _ -> {:error, :google_auth_failed}
      end
    end
  end

  def headers(project) do
    with true <- String.match?(project, ~r/\A[a-zA-Z0-9.-]+\z/),
         {:ok, cmd, env} <- configuration(),
         {token, 0} <-
           System.cmd(cmd, ["auth", "application-default", "print-access-token"], env: env),
         token = String.trim(token),
         true <- String.match?(token, ~r/\A[!-~]+\z/) do
      {:ok, [{"authorization", "Bearer " <> token}, {"x-goog-user-project", project}]}
    else
      {:error, _} = error -> error
      _ -> {:error, :google_oauth_unavailable}
    end
  end

  defp configuration do
    dir = Path.join(:filename.basedir(:user_data, "norn"), "google")

    with cmd when is_binary(cmd) <- System.find_executable("gcloud"),
         :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700) do
      {:ok, cmd,
       [
         {"CLOUDSDK_CONFIG", dir},
         {"GOOGLE_APPLICATION_CREDENTIALS", nil},
         {"CLOUDSDK_AUTH_ACCESS_TOKEN", nil}
       ]}
    else
      nil -> {:error, :gcloud_not_installed}
      error -> error
    end
  end
end
