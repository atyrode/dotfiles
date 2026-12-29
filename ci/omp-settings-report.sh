#!/usr/bin/env bash
# Report what moving between two OMP releases changes in their settings: the
# ones added, the ones removed and the defaults that changed, marking those
# plain-seed.yml declares. Each binary lists its own settings from an empty
# HOME, so every value is that release's default. Prints Markdown on stdout,
# which ci/update-pins.sh adds to the pin pull request. Requires jq and nix.
#
# usage: omp-settings-report.sh <old-omp> <new-omp>
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
old="${1:?usage: omp-settings-report.sh <old-omp> <new-omp>}"
new="${2:?usage: omp-settings-report.sh <old-omp> <new-omp>}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A release that hangs must not hang the refresh; stock macOS has no timeout.
bounded() {
  if command -v timeout >/dev/null; then
    timeout 120 "$@"
  else
    "$@"
  fi
}

# Runs one omp away from this machine's configuration, environment and project.
isolated() { # omp args...
  (cd "$tmp" && bounded env -i HOME="$tmp/home-${1//\//-}" PATH="$PATH" "$@")
}

isolated "$old" config list --json >"$tmp/old.json"
isolated "$new" config list --json >"$tmp/new.json"
old_version="$(isolated "$old" --version)"
new_version="$(isolated "$new" --version)"
nix shell --inputs-from "$repo_root" nixpkgs#yq-go --command \
  yq -o=json eval . "$repo_root/pkgs/omp-configured/config/plain-seed.yml" >"$tmp/seed.json"

jq -rn \
  --arg from "${old_version#omp/}" --arg to "${new_version#omp/}" \
  --slurpfile old "$tmp/old.json" --slurpfile new "$tmp/new.json" --slurpfile seed "$tmp/seed.json" '
  $old[0] as $old | $new[0] as $new | $seed[0] as $seed
  | if ($old | length) == 0 or ($new | length) == 0 then error("a release listed no settings") else . end
  | def mark:
      . as $key
      | if try ($seed | getpath($key / ".") != null) catch false
        then " (declared by the seed)" else "" end;
    def shown: if has("value") then "`\(.value | tojson)`" else "unset" end;
    def section($title; $lines):
      "", "\($title) (\($lines | length)):", "", (if $lines == [] then "- none" else $lines[] end);
    "### OMP settings at \($to), compared with \($from)",
    section("New settings, with their default";
      [($new | keys) - ($old | keys) | .[] | "- `\(.)`: \($new[.] | shown)\(mark)"]),
    section("Removed settings";
      [($old | keys) - ($new | keys) | .[] | "- `\(.)`\(mark)"]),
    section("Changed defaults";
      [$new | keys[] as $key
        | select($old | has($key))
        | select(($old[$key] | [has("value"), .value]) != ($new[$key] | [has("value"), .value]))
        | $key
        | "- `\(.)`: \($old[.] | shown) -> \($new[.] | shown)\(mark)"])
'
