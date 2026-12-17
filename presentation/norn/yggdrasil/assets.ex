defmodule Norn.Yggdrasil.Assets do
  @moduledoc false
  # Compile only these files into the escript. No document root or filesystem
  # path from a browser request reaches the disk.
  for {file, type} <- [
        {"index.html", "text/html"},
        {"style.css", "text/css"},
        {"app.js", "text/javascript"},
        {"ui.js", "text/javascript"},
        {"saga.js", "text/javascript"},
        {"dialogs.js", "text/javascript"},
        {"commands.js", "text/javascript"},
        {"sessions.js", "text/javascript"},
        {"work.js", "text/javascript"},
        {"tree.js", "text/javascript"},
        {"raven.js", "text/javascript"},
        {"three.min.js", "text/javascript"},
        {"THREE-LICENSE", "text/plain"}
      ] do
    path = Path.join([__DIR__, "assets", file])
    @external_resource path
    url = if file == "index.html", do: "/", else: "/" <> file
    def fetch(unquote(url)), do: {unquote(type), unquote(File.read!(path))}
  end

  def fetch(_), do: nil
end
