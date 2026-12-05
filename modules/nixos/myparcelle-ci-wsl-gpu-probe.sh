#!/usr/bin/env bash
# This gate runs as the actual Actions job UID in its isolated container.
set -euo pipefail
fail() {
  printf 'GPU attestation: %s\n' "$*" >&2
  exit 78
}
[[ $(id -u) == 1001 && $(id -g) == 1001 && -c /dev/dxg && -r /dev/dxg && -w /dev/dxg ]] ||
  fail 'the job user cannot access /dev/dxg'
[[ -r /usr/lib/wsl/lib/libd3d12.so && -r /usr/lib/wsl/lib/libdxcore.so ]] ||
  fail 'the WSL D3D12 and DXCore libraries are missing'
for path in /mnt/c /mnt/d /mnt/wsl /mnt/wslg /run/WSL /init /dev/vsock /var/run/docker.sock /var/run/engine/docker.sock; do
  [[ ! -e $path && ! -L $path ]] || fail "unapproved host surface: $path"
done
[[ ! -v WSL_INTEROP && ! -v GITHUB_TOKEN && ! -v GH_TOKEN && ! -v ACTIONS_RUNNER_INPUT_JITCONFIG ]] ||
  fail 'unexpected credentials or Windows interop'
if ! awk '
  $5 == "/dev/dxg" || $5 ~ /^\/usr\/lib\/wsl(\/|$)/ {
    if ($6 !~ /^ro(,|$)/ || $5 !~ /^(\/dev\/dxg|\/usr\/lib\/wsl\/(lib\/|drivers\/[^/]+\/)[^/]+\.so(\.[^/]+)?)$/) {
      invalid = 1
      exit
    }
    seen[$5] = 1
  }
  / - (9p|drvfs|virtiofs) |(^|[ ,])aname=drvfs/ { invalid = 1; exit }
  END { if (invalid || !seen["/dev/dxg"] || !seen["/usr/lib/wsl/lib/libd3d12.so"] ||
    !seen["/usr/lib/wsl/lib/libd3d12core.so"] || !seen["/usr/lib/wsl/lib/libdxcore.so"]) exit 1 }
' /proc/self/mountinfo; then
  fail 'unexpected Windows/shared filesystem mount'
fi
# Chromium's headless shell can fall back to SwiftShader even with Vulkan
# selected. Exercise WebGL2 and check the adapter, not merely Vulkan support.
shopt -s nullglob
browsers=("${PLAYWRIGHT_BROWSERS_PATH:-/ms-playwright}"/chromium-*/chrome-linux64/chrome)
((${#browsers[@]} == 1)) || fail 'expected exactly one pinned Playwright Chromium'
profile=$(mktemp -d)
trap 'rm -rf -- "$profile"' EXIT
out=$(timeout 20 "${browsers[0]}" --headless --enable-gpu --use-gl=angle --use-angle=vulkan \
  --disable-dev-shm-usage --no-first-run --no-default-browser-check --user-data-dir="$profile" --dump-dom \
  'data:text/html,<body><script>const g=document.createElement("canvas").getContext("webgl2");const i=g?.getExtension("WEBGL_debug_renderer_info");document.body.innerText=i?g.getParameter(i.UNMASKED_RENDERER_WEBGL):"no WebGL2 renderer";</script>' \
  2>"$profile/chromium.log") || fail 'headless Chromium did not return WebGL2 diagnostics'
renderer=$(printf '%s\n' "$out" | grep -oE '<body>[^<]+</body>' | cut -c7- | sed 's@</body>$@@') || fail 'missing WebGL2 diagnostics'
[[ $renderer =~ (D3D12|Direct3D.?12) && $renderer =~ NVIDIA && $renderer =~ RTX[[:space:]]+3090 ]] ||
  fail "unexpected WebGL2 renderer: $renderer"
if grep -Eiq 'swiftshader|llvmpipe|lavapipe|warp|software|basic render' <<<"$renderer"; then
  fail "software renderer: $renderer"
fi
printf '%s\n' "$renderer"
