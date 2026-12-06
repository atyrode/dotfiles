#!/usr/bin/env bash
# This gate runs as the actual Actions job UID in its isolated container.
set -euo pipefail
fail() {
  printf 'GPU_PROBE_REASON=%s\n' "$1"
  exit 78
}
check_gpu_mounts() {
  awk '
    BEGIN {
      expected["/dev/dxg"] = 1
      expected["/run/pc-gpu-required-libs"] = 1
      for (i = 1; i < ARGC; i++) {
        expected[ARGV[i]] = 1
        delete ARGV[i]
      }
    }
    / - (9p|drvfs|virtiofs|ntfs3|cifs) |(^|[ ,])aname=drvfs/ { invalid = 1; exit }
    $5 in expected {
      if ($6 !~ /^ro(,|$)/ || seen[$5]++) { invalid = 1; exit }
      if ($5 ~ /^\/usr\/lib\/wsl\// && $0 !~ / - tmpfs /) { invalid = 1; exit }
      next
    }
    $5 ~ /^\/usr\/lib\/wsl(\/|$)/ { invalid = 1; exit }
    END {
      for (path in expected) if (!(path in seen)) invalid = 1
      exit invalid ? 1 : 0
    }
  ' "$@"
}

check_gpu_libraries() {
  local root=$1 manifest=$2 name
  [[ -s $manifest && -r $manifest ]] || fail library-list
  while IFS= read -r name; do
    [[ -f $root/lib/$name && -s $root/lib/$name && -r $root/lib/$name ]] || fail "library:$name"
  done <"$manifest"
}

classify_chromium_failure() {
  local status=$1 log=$2
  if ((status == 124)); then
    fail chromium-timeout
  elif grep -Eiq 'no usable sandbox|failed to move to new namespace|namespace sandbox.*(failed|not supported)' "$log"; then
    fail chromium-sandbox
  elif grep -Eiq '(/dev/dxg|dxgkrnl).*(denied|not permitted|failed)|(denied|not permitted|failed).*(/dev/dxg|dxgkrnl)' "$log"; then
    fail dxg-access
  elif grep -Eiq 'VK_ERROR_INCOMPATIBLE_DRIVER|found no drivers|failed to load (driver|ICD)|cannot open shared object file|(dzn|d3d12|dxcore).*(failed|not found)' "$log"; then
    fail graphics-driver
  else
    fail chromium-exit
  fi
}

report_chromium_failure() {
  local status=$1 log=$2
  # This fresh, pinned container has no credential mounts or JIT yet; the
  # probe rejects credential/interop variables before Chromium. Still bound
  # and redact diagnostics before returning them to the privileged journal.
  printf 'GPU attestation: chromium: exit status %d' "$status"
  if ((status == 124)); then
    printf ' (timeout)'
  elif ((status > 128 && status <= 192)); then
    printf ' (signal-style status: %d)' "$((status - 128))"
  fi
  printf '\n'
  (
    export LC_ALL=C
    if (($(stat -c '%s' -- "$log") > 65536)); then
      # Skip the potentially partial first record of the byte window.
      tail -c 65536 -- "$log" | sed '1d'
    else
      cat -- "$log"
    fi |
      tail -n 39 |
      tr -c '\12\40-\176' ' ' |
      sed -E \
        -e 's~([[:alpha:]][[:alnum:]+.-]*://)[^/?#[:space:]]+@~\1[REDACTED]@~g' \
        -e 's~((authorization|cookie)["\x27]?([[:blank:]]*[:=][[:blank:]]*|[[:blank:]]+)).*~\1[REDACTED]~gI' \
        -e 's~((token|secret|password|passwd|bearer|key)["\x27]?([[:blank:]]*[:=][[:blank:]]*|[[:blank:]]+))("([^"\\]|\\.)*"?|\x27([^\x27\\]|\\.)*\x27?|[^[:blank:],;]+)~\1[REDACTED]~gI' \
        -e 's~[[:alnum:]+/_-]{32,}={0,2}~[REDACTED]~g' |
      awk '{ printf "GPU attestation: chromium: %.213s\n", $0 }'
  )
  classify_chromium_failure "$status" "$log"
}

[[ $(id -u) == 1001 && $(id -g) == 1001 && -c /dev/dxg && -r /dev/dxg && -w /dev/dxg ]] ||
  fail dxg-access
check_gpu_libraries /usr/lib/wsl /run/pc-gpu-required-libs
for path in /mnt/c /mnt/d /mnt/wsl /mnt/wslg /run/WSL /init /dev/vsock /var/run/docker.sock /var/run/engine/docker.sock; do
  [[ ! -e $path && ! -L $path ]] || fail unexpected-host-surface
done
[[ ! -v WSL_INTEROP && ! -v GITHUB_TOKEN && ! -v GH_TOKEN && ! -v ACTIONS_RUNNER_INPUT_JITCONFIG ]] ||
  fail unexpected-environment
if ! check_gpu_mounts "$@" </proc/self/mountinfo; then
  fail unexpected-mounts
fi
# Chromium's headless shell can fall back to SwiftShader even with Vulkan
# selected. Exercise WebGL2 and check the adapter, not merely Vulkan support.
shopt -s nullglob
browsers=("${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"/chromium-*/chrome-linux64/chrome)
((${#browsers[@]} == 1)) || fail missing-chromium
profile=$(mktemp -d)
trap 'rm -rf -- "$profile"' EXIT
out=$(VK_LOADER_DEBUG=error,warn timeout 20 "${browsers[0]}" --headless --enable-logging=stderr --enable-gpu --use-gl=angle --use-angle=vulkan \
  --disable-dev-shm-usage --no-first-run --no-default-browser-check --user-data-dir="$profile" --dump-dom \
  'data:text/html,<body><script>const g=document.createElement("canvas").getContext("webgl2");const i=g?.getExtension("WEBGL_debug_renderer_info");document.body.innerText=i?g.getParameter(i.UNMASKED_RENDERER_WEBGL):"no WebGL2 renderer";</script>' \
  2>"$profile/chromium.log") || report_chromium_failure "$?" "$profile/chromium.log"
renderer=$(printf '%s\n' "$out" | grep -oE '<body>[^<]+</body>' | cut -c7- | sed 's@</body>$@@') || fail missing-webgl
if grep -Eiq 'swiftshader|llvmpipe|lavapipe|warp|software|basic render' <<<"$renderer"; then
  fail software-renderer
fi
[[ $renderer =~ (D3D12|Direct3D.?12) && $renderer =~ NVIDIA && $renderer =~ RTX[[:space:]]+3090 ]] ||
  fail wrong-renderer
printf '%s\n' "$renderer"
