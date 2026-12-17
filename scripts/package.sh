#!/usr/bin/env bash
# Build the same escript used by the CLI smoke tests. No upload or signing here.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=prod
mix escript.build
version="$(./norn --version)"
[[ "$version" =~ ^norn\ ([0-9]+\.[0-9]+\.[0-9]+)$ ]]
tag="v${BASH_REMATCH[1]}"
if [[ $# -gt 1 || "${1:-$tag}" != "$tag" ]]; then
  echo "Expected tag $tag for this checkout" >&2
  exit 1
fi

out="dist/$tag"
mkdir -p "$out"
install -m 0755 norn "$out/norn"
install -m 0644 LICENSE "$out/LICENSE"
install -m 0644 presentation/norn/yggdrasil/assets/THREE-LICENSE "$out/THREE-LICENSE"
# Mix embeds Elixir and Logger in the escript. Distribute their license too.
license="$(elixir -e 'IO.puts(Path.expand("../../LICENSE", to_string(:code.lib_dir(:elixir))))')"
install -m 0644 "$license" "$out/ELIXIR-LICENSE"
if [[ -f "releases/$tag.md" ]]; then
  install -m 0644 "releases/$tag.md" "$out/notes.md"
else
  echo "Norn $tag requires Erlang/OTP 29. Verify the download with \`sha256sum --check norn.sha256\`." > "$out/notes.md"
fi
(
  cd "$out"
  sha256sum norn > norn.sha256
  sha256sum --check norn.sha256
  test "$(./norn --version)" = "$version"
)
echo "Built $tag in $out"
