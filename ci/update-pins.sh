#!/usr/bin/env bash
# Refresh selected repository-owned package pins to their latest releases.
# With no package names, refresh OMP, Codex, ovnfs, and Antigravity CLI.
# Prints one line per bump on stdout -- the manifest the workflow reads --
# followed, for an OMP bump, by the report of what it changes in OMP's settings,
# and narrates what it fetched and rewrote on stderr. Requires curl, jq, awk, and nix.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# Nothing packages this script; it is run out of a checkout, by hand as
# `./ci/update-pins.sh omp` and by the update-pins workflow. There is
# therefore no wrapper to hand it the shared voice, so it finds the library
# beside itself in the tree, while still deferring to an ATYRODE_NARRATE a
# future caller sets. Only an unset variable falls back: one deliberately set
# to nothing is a wiring mistake and gets the refusal below rather than a
# silent substitution.
: "${ATYRODE_NARRATE=$repo_root/pkgs/atyrode/lib/narrate.sh}"
# shellcheck source=/dev/null
. "${ATYRODE_NARRATE:?the narration library was not provided}"
NARRATE_NAME=update-pins

targets=("$@")
for target in "${targets[@]}"; do
  case "$target" in
    omp | codex | ovnfs | agy | warm) ;;
    *)
      refuse "$NARRATE_NAME" "$target is not a pin this repository owns"
      say "usage: ${0##*/} [omp|codex|ovnfs|agy|warm]..."
      exit 2
      ;;
  esac
done

wants() {
  [[ "${#targets[@]}" -eq 0 ]] && return 0
  local target
  for target in "${targets[@]}"; do
    [[ "$target" == "$1" ]] && return 0
  done
  return 1
}

# The token is a secret and this fetch is announced, so it cannot ride in a
# header on the command line: curl reads it from a config on stdin, and what
# the operator sees is the request without the credential attached.
latest_tag() { # repo
  local url="https://api.github.com/repos/$1/releases/latest"
  show_command curl -fsSL "$url"
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" |
      curl -fsSL --config - "$url"
  else
    curl -fsSL "$url"
  fi | jq -er .tag_name
}

current_version() {
  sed -nE 's/^[[:space:]]*version = "([^"]+)";$/\1/p' "$1" | head -n 1
}

TMP_DIRS=()
LAST_TMP_DIR=""

cleanup_tmp_dirs() {
  local dir
  if [[ "${#TMP_DIRS[@]}" -gt 0 ]]; then
    for dir in "${TMP_DIRS[@]}"; do
      rm -rf "$dir"
    done
  fi
}
trap cleanup_tmp_dirs EXIT

make_tmp_dir() {
  LAST_TMP_DIR="$(mktemp -d)"
  TMP_DIRS+=("$LAST_TMP_DIR")
}

replace_once() { # file old new
  local file="$1" old="$2" new="$3" tmpdir out
  make_tmp_dir
  tmpdir="$LAST_TMP_DIR"
  out="$tmpdir/out"
  if ! REPLACE_OLD="$old" REPLACE_NEW="$new" awk '
    BEGIN {
      old = ENVIRON["REPLACE_OLD"]
      new = ENVIRON["REPLACE_NEW"]
      replaced = 0
      if (length(old) == 0) exit 3
    }
    {
      line = $0
      res = ""
      while ((pos = index(line, old)) > 0) {
        res = res substr(line, 1, pos - 1) new
        line = substr(line, pos + length(old))
        replaced++
      }
      print res line
    }
    END {
      if (replaced != 1) exit 2
    }
  ' "$file" >"$out"; then
    refuse "$NARRATE_NAME" "expected exactly one literal match for $old in ${file#"$repo_root"/}"
    exit 1
  fi
  cat "$out" >"$file"
}

replace_hash() { # file asset new_hash
  # The rewrite is an awk program, not a command anyone would paste back, so
  # the write reports itself in prose and the temp file it swaps through stays
  # out of the transcript.
  local file="$1" asset="$2" hash="$3" tmpdir out
  say "pinning $asset to $hash"
  make_tmp_dir
  tmpdir="$LAST_TMP_DIR"
  out="$tmpdir/out"
  if ! REPLACE_ASSET="\"$asset\"" REPLACE_HASH="$hash" awk '
    BEGIN {
      asset = ENVIRON["REPLACE_ASSET"]
      hash = ENVIRON["REPLACE_HASH"]
      pending = 0
      replaced = 0
    }
    index($0, asset) { pending = 1 }
    pending && $1 == "hash" {
      if (match($0, /sha256-[A-Za-z0-9+\/=]+/)) {
        $0 = substr($0, 1, RSTART - 1) hash substr($0, RSTART + RLENGTH)
        replaced++
      }
      pending = 0
    }
    { print }
    END {
      if (replaced != 1) exit 2
    }
  ' "$file" >"$out"; then
    refuse "$NARRATE_NAME" "expected exactly one hash entry for $asset in ${file#"$repo_root"/}"
    exit 1
  fi
  cat "$out" >"$file"
}

# The pinned omp binary's path, built from the pin file as it stands.
build_omp() {
  local out
  show_command nix build --no-link --print-out-paths "$repo_root#omp"
  out="$(nix build --no-link --print-out-paths "$repo_root#omp")" || return 1
  printf '%s/bin/omp\n' "$out"
}

omp_bumped=false
old_omp=""

bump() { # name file repo tag_prefix url_template assets...
  local name="$1" file="$2" repo="$3" tag_prefix="$4" url_template="$5"
  shift 5
  local current version tag tmp asset url hash
  current="$(current_version "$file")"
  tag="$(latest_tag "$repo")"
  version="${tag#"$tag_prefix"}"
  if [[ "$version" == "$current" ]]; then
    say "$name is current at $current"
    return 0
  fi
  make_tmp_dir
  tmp="$LAST_TMP_DIR"
  if [[ "$name" == omp ]]; then
    # Only now does the file still name the old release. Failing to build it
    # costs the settings report, never the bump.
    omp_bumped=true
    old_omp="$(build_omp)" || old_omp=""
  fi
  say "rewriting ${file#"$repo_root"/} from $current to $version"
  replace_once "$file" "version = \"$current\";" "version = \"$version\";"
  for asset in "$@"; do
    url="${url_template//@tag@/$tag}"
    url="${url//@asset@/$asset}"
    run_visible curl -fsSL "$url" -o "$tmp/${asset//\//-}"
    hash="$(nix hash file --sri "$tmp/${asset//\//-}")"
    replace_hash "$file" "$asset" "$hash"
  done
  printf '%s %s -> %s\n' "$name" "$current" "$version"
}

if wants omp; then
  bump omp "$repo_root/pkgs/omp/default.nix" can1357/oh-my-pi v \
    'https://github.com/can1357/oh-my-pi/releases/download/@tag@/@asset@' \
    omp-linux-x64 omp-linux-arm64 omp-darwin-arm64
fi

if wants codex; then
  bump codex "$repo_root/pkgs/codex/default.nix" openai/codex rust-v \
    'https://github.com/openai/codex/releases/download/@tag@/@asset@.tar.gz' \
    codex-aarch64-apple-darwin codex-x86_64-unknown-linux-musl codex-aarch64-unknown-linux-musl
fi

if wants ovnfs; then
  # nix-update refreshes both the source archive and Go module hashes.
  current="$(current_version "$repo_root/pkgs/ovnfs/default.nix")"
  tag="$(latest_tag stencil-hq/ovnfs)"
  version="${tag#v}"
  if [[ "$current" == "$version" ]]; then
    say "ovnfs is current at $current"
  else
    (
      cd "$repo_root"
      run_visible nix run --inputs-from . nixpkgs#nix-update -- --flake --version "$version" ovnfs
    ) >&2
    printf 'ovnfs %s -> %s\n' "$current" "$version"
  fi
fi

bump_agy() {
  local file="$repo_root/pkgs/agy/default.nix"
  local base_url="https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests"
  local current_ver current_build probe_json version build tmp pair manifest_platform asset manifest_json manifest_version url expected_url hash
  current_ver="$(current_version "$file")"
  current_build="$(sed -nE 's/^[[:space:]]*build = "([^"]+)";$/\1/p' "$file" | head -n 1)"
  show_command curl -fsSL "$base_url/linux_amd64.json"
  probe_json="$(curl -fsSL "$base_url/linux_amd64.json")"
  version="$(jq -er '.version' <<<"$probe_json")"
  url="$(jq -er '.url' <<<"$probe_json")"
  build="$(printf '%s\n' "$url" | sed -nE 's#.*/antigravity-cli/[^/-]+-([0-9]+)/.*#\1#p')"
  if [[ -z "$build" ]]; then
    refuse "$NARRATE_NAME" "could not parse Antigravity CLI build ID from $url"
    exit 1
  fi
  expected_url="https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-${build}/linux-x64/cli_linux_x64.tar.gz"
  if [[ "$url" != "$expected_url" ]]; then
    refuse "$NARRATE_NAME" "Antigravity CLI probe URL $url does not match expected $expected_url"
    exit 1
  fi
  if [[ "$version" == "$current_ver" && "$build" == "$current_build" ]]; then
    say "agy is current at $current_ver ($current_build)"
    return 0
  fi
  make_tmp_dir
  tmp="$LAST_TMP_DIR"
  say "rewriting ${file#"$repo_root"/} from $current_ver ($current_build) to $version ($build)"
  replace_once "$file" "version = \"$current_ver\";" "version = \"$version\";"
  replace_once "$file" "build = \"$current_build\";" "build = \"$build\";"
  for pair in \
    "linux_amd64:linux-x64/cli_linux_x64" \
    "linux_arm64:linux-arm/cli_linux_arm64" \
    "darwin_arm64:darwin-arm/cli_mac_arm64"; do
    manifest_platform="${pair%%:*}"
    asset="${pair#*:}"
    show_command curl -fsSL "$base_url/$manifest_platform.json"
    manifest_json="$(curl -fsSL "$base_url/$manifest_platform.json")"
    manifest_version="$(jq -er '.version' <<<"$manifest_json")"
    url="$(jq -er '.url' <<<"$manifest_json")"
    expected_url="https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-${build}/${asset}.tar.gz"
    if [[ "$manifest_version" != "$version" ]]; then
      refuse "$NARRATE_NAME" "Antigravity CLI manifest $manifest_platform version $manifest_version does not match expected $version"
      exit 1
    fi
    if [[ "$url" != "$expected_url" ]]; then
      refuse "$NARRATE_NAME" "Antigravity CLI manifest $manifest_platform URL $url does not match expected $expected_url"
      exit 1
    fi
    run_visible curl -fsSL "$url" -o "$tmp/${asset//\//-}.tar.gz"
    hash="$(nix hash file --sri "$tmp/${asset//\//-}.tar.gz")"
    replace_hash "$file" "$asset" "$hash"
  done
  printf 'agy %s -> %s\n' "$current_ver" "$version"
}

if wants agy; then
  bump_agy
fi

# The WSL CI warm set's service images (modules/nixos/myparcelle-ci-images.nix):
# each docker.io reference keeps its tag and takes the digest the tag has now,
# so the job's own `docker pull` keeps finding the image the host loaded. The
# runner, DinD and warm images are pinned by hand, never here.
refresh_warm() {
  local file="$repo_root/modules/nixos/myparcelle-ci-images.nix" reference name current latest
  local -a references
  references=()
  while IFS= read -r reference; do references+=("$reference"); done < <(grep -oE '"docker\.io/[^"@]+@sha256:[0-9a-f]{64}"' "$file" | tr -d '"')
  for reference in "${references[@]}"; do
    name="${reference%@*}"
    current="${reference#*@}"
    show_command skopeo inspect --raw --no-creds "docker://$name"
    latest="sha256:$(nix shell --inputs-from "$repo_root" nixpkgs#skopeo --command skopeo inspect --raw --no-creds "docker://$name" | sha256sum | cut -d ' ' -f 1)"
    if [[ "$latest" == "$current" ]]; then
      say "$name is current"
      continue
    fi
    say "pinning $name to $latest"
    replace_once "$file" "$name@$current" "$name@$latest"
    printf 'warm %s %s -> %s\n' "$name" "${current:0:19}" "${latest:0:19}"
  done
}

# Never part of the default (auto-merging) refresh: a digest pin protects from a
# registry changing after the pin, not from a publisher compromised at bump
# time, so a bump is a pull request a person reads.
if [[ ${#targets[@]} -gt 0 ]] && wants warm; then
  refresh_warm
fi

# Last, so the manifest lines stay together. Whatever fails here is said in the
# pull request instead of stopping the bump.
if "$omp_bumped"; then
  if [[ -n "$old_omp" ]] && new_omp="$(build_omp)" &&
    report="$(bash "$repo_root/ci/omp-settings-report.sh" "$old_omp" "$new_omp")"; then
    printf '\n%s\n' "$report"
  else
    refuse "$NARRATE_NAME" "the OMP settings report failed"
    printf '\n%s\n' "**OMP settings report failed**: new settings, removed settings and changed defaults are unknown. See the update-pins log, and compare \`omp config list --json\` from both releases before merging."
  fi
fi
