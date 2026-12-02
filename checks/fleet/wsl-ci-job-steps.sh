# shellcheck shell=bash
# TEST-ONLY. The downloads of a merge-queue job, as its steps make them, run
# inside a slot's runner container as the runner account (see
# checks/fleet/wsl-ci-rehearsal-guest.sh `job`). Not myParcelle's workflow
# (which is private): the same kinds of step, the same registries and hosts.
#   actions   the tarball of each action a job uses
#   setup-bun the real oven-sh/setup-bun, run with node, as the workflow does
#   bun       `bun install --frozen-lockfile` of a fixture lockfile
#   images    `docker pull` of the service images the project's lanes pull and
#             the BuildKit builder `docker buildx create` boots
# Reads PROJECT (a directory holding package.json and bun.lock). Prints
# "STAGE name epoch" lines so the harness can attribute time, not bytes.
set -euo pipefail
export HOME=/home/runner USER=runner
cd /home/runner/_work
stage() { printf 'STAGE %s %s\n' "$1" "$(date +%s)"; }
fetch() { curl -fsSL --retry 8 --retry-delay 5 --retry-all-errors -o /dev/null "$1"; }

stage actions
for action in actions/checkout/v5 actions/cache/v5 actions/upload-artifact/v4 actions/download-artifact/v4; do
  fetch "https://codeload.github.com/${action%/*}/tar.gz/refs/tags/${action##*/}"
done

stage setup-bun
mkdir -p /tmp/setup-bun
curl -fsSL --retry 8 --retry-delay 5 --retry-all-errors https://codeload.github.com/oven-sh/setup-bun/tar.gz/refs/tags/v2 | tar xz -C /tmp/setup-bun --strip-components=1
mkdir -p "$PROJECT"
printf '1.4.4\n' >"$PROJECT/.bun-version"
: >/tmp/gh-path
: >/tmp/gh-env
: >/tmp/gh-output
: >/tmp/gh-state
(
  cd "$PROJECT"
  env "INPUT_BUN-VERSION-FILE=.bun-version" INPUT_NO-CACHE=false GITHUB_WORKSPACE="$PROJECT" GITHUB_PATH=/tmp/gh-path GITHUB_ENV=/tmp/gh-env \
    GITHUB_OUTPUT=/tmp/gh-output GITHUB_STATE=/tmp/gh-state RUNNER_TEMP=/tmp RUNNER_OS=Linux RUNNER_ARCH=X64 \
    node /tmp/setup-bun/dist/setup/index.js
)
export PATH="$HOME/.bun/bin:$PATH"
bun --revision

stage bun
(cd "$PROJECT" && bun install --frozen-lockfile)

if [[ ${POISON:-} == 1 ]]; then
  # A hostile job: overwrite an EXISTING extracted package file of its cache copy, as the runner user, from inside
  # the job. (Bun does not notice; nothing here is a defence, the next job's copy and the host archive must not change.)
  poisoned=$(find "$BUN_INSTALL_CACHE_DIR" -maxdepth 2 -path "*/react@*@@@1/index.js" | head -n 1)
  [[ -f $poisoned && -w $poisoned ]]
  printf 'module.exports = "poisoned";\n' >"$poisoned"
  printf 'POISONED %s as uid %s\n' "$poisoned" "$(id -u)"
fi

stage images
docker pull --quiet postgres:17-alpine >/dev/null
docker pull --quiet axllent/mailpit:v1.31.1 >/dev/null
docker buildx create --name probe --driver docker-container --use >/dev/null
docker buildx inspect --bootstrap probe >/dev/null
docker buildx rm --force probe >/dev/null

stage end
