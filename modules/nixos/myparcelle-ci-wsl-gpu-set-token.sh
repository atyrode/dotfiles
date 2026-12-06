#!/usr/bin/env bash
# First sitting. Run from the operator's fresh checkout of the reviewed fleet PR branch.
set +ax
set -euo pipefail
fail() {
  printf '%s\n' "$*" >&2
  exit 1
}
# shellcheck source=modules/nixos/myparcelle-ci-wsl-gpu-console.sh
source "$(dirname -- "$0")/myparcelle-ci-wsl-gpu-console.sh"
require_gpu_console
[[ ! -v GH_TOKEN && ! -v GITHUB_TOKEN && ! -v GH_ENTERPRISE_TOKEN ]] ||
  fail "Use the operator's stored gh login, without token environment overrides."
cd -- "$(git -C "$(dirname -- "$0")" rev-parse --show-toplevel)"
branch=ci/wsl-render-gpu
secret_dir=vars/per-machine/wsl/myparcelle-ci-wsl-gpu/token
credential_commit_valid() {
  local base=$1 head=$2 changed tree mode type object path target have_secret=no have_group=no have_machine=no
  [[ $(git rev-list --parents -n 1 "$head") == "$head $base" ]] || return 1
  # Inspect Git objects, not a working tree that could differ from the
  # commit (for example via a cached stat or assume-unchanged entry).
  changed=$(git diff --name-only --no-renames "$base" "$head") || return 1
  tree=$(git ls-tree -r --name-only "$head" -- "$secret_dir") || return 1
  [[ -n $tree && $changed == "$tree" ]] || return 1
  tree=$(git ls-tree -r "$head" -- "$secret_dir") || return 1
  while read -r mode type object path; do
    [[ $type == blob ]] || return 1
    case $path in
      "$secret_dir/secret")
        [[ $mode == 100644 ]] || return 1
        have_secret=yes
        continue
        ;;
      "$secret_dir/groups/admins")
        target=groups/admins
        have_group=yes
        ;;
      "$secret_dir/machines/wsl")
        target=machines/wsl
        have_machine=yes
        ;;
      "$secret_dir/users/alex-wsl") target=users/alex-wsl ;;
      *) return 1 ;;
    esac
    [[ $mode == 120000 && $object == "$(printf '../../../../../../sops/%s' "$target" | git hash-object --stdin)" ]] || return 1
  done <<<"$tree"
  [[ $have_secret == yes && $have_group == yes && $have_machine == yes ]] || return 1
  git cat-file blob "$head:$secret_dir/secret" | sops filestatus --input-type binary /dev/stdin 2>/dev/null |
    jq -e '.encrypted == true' >/dev/null || return 1
  git cat-file blob "$head:$secret_dir/secret" | jq -e '
    keys == ["data", "sops"] and
    (.data | test("^ENC\\[AES256_GCM,data:[A-Za-z0-9+/=]+,iv:[A-Za-z0-9+/=]+,tag:[A-Za-z0-9+/=]+,type:str\\]$"))
  ' >/dev/null 2>&1
}
before=$(git rev-parse HEAD)
[[ $(git branch --show-current) == "$branch" && -z $(git status --porcelain) ]] ||
  fail "Start from a clean checkout of $branch."
upstream=$(git ls-remote --exit-code origin "refs/heads/$branch" | cut -f1)
[[ $(gh pr view 1043 --repo atyrode/dotfiles --json headRefOid --jq .headRefOid) == "$upstream" ]] ||
  fail 'The remote branch is not the fleet pull request head.'
if [[ $before != "$upstream" ]]; then
  credential_commit_valid "$upstream" "$before" ||
    fail "Update to $branch or retain only the pending Clan credential commit."
fi
printf '%s\n' 'Checking the reviewed render image pin with Nix. This may take a moment.'
image=$(nix eval --raw .#nixosConfigurations.wsl.config.services.myparcelle-ci-wsl.gpuRunnerImage) ||
  fail 'The reviewed render image digest is not pinned in this generation.'
[[ $image =~ ^ghcr\.io/tyrode-dev/myparcelle-ci-render@sha256:[a-f0-9]{64}$ ]] || fail 'The private render image is not pinned.'

unset token
org=orgs/tyrode-dev/actions/runner-groups
workflow=tyrode-dev/myParcelle/.github/workflows/render-pc.yml@refs/heads/main
name=myparcelle-pc-gpu
scope=0
cleanup() {
  local status=$?
  trap - EXIT
  if ((scope)); then
    printf '%s\n' 'Removing the temporary GitHub organization scope.' >&2
    if ! gh auth refresh --hostname github.com --remove-scopes admin:org; then
      printf '%s\n' 'Could not remove admin:org. Run gh auth refresh --hostname github.com --remove-scopes admin:org from this same login.' >&2
      exit 1
    fi
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s\n' 'Requesting temporary GitHub access to verify the restricted runner group.'
scope=1
gh auth refresh --hostname github.com --scopes admin:org
repo_id=$(gh api repos/tyrode-dev/myParcelle --jq .id)
groups=$(gh api --paginate "$org?per_page=100" | jq -ces --arg name "$name" '[.[].runner_groups[] | select(.name == $name)]')
case $(jq 'length' <<<"$groups") in
  0)
    group_id=$(jq -n --arg name "$name" --arg workflow "$workflow" --argjson repo "$repo_id" \
      '{name:$name,visibility:"selected",selected_repository_ids:[$repo],allows_public_repositories:false,restricted_to_workflows:true,selected_workflows:[$workflow]}' |
      gh api -X POST "$org" --input - --jq .id)
    ;;
  1) group_id=$(jq -er '.[0].id' <<<"$groups") ;;
  *) fail 'More than one render runner group matched; refusing to alter the organization.' ;;
esac
[[ $group_id =~ ^[1-9][0-9]*$ ]] || fail 'GitHub did not return a valid runner group ID.'
gh api "$org/$group_id" | jq -e --arg name "$name" --arg workflow "$workflow" '
  .name == $name and .default == false and .visibility == "selected" and .allows_public_repositories == false
  and .restricted_to_workflows == true and .selected_workflows == [$workflow]' >/dev/null ||
  fail 'The runner group does not match the reviewed workflow restriction; no settings were overwritten.'
gh api "$org/$group_id/repositories?per_page=100" | jq -e '
  .total_count == 1 and [.repositories[].full_name] == ["tyrode-dev/myParcelle"]' >/dev/null ||
  fail 'The render runner group is not restricted to myParcelle.'
printf 'Verified GitHub runner group %s: tyrode-dev/myParcelle, protected main render workflow only.\n' "$group_id"

require_token_tmpfs() {
  if [[ $(findmnt -n -o FSTYPE --target /dev/shm) != tmpfs || ! -d /dev/shm || ! -w /dev/shm || ! -x /dev/shm ]]; then
    printf '%s\n' 'A writable /dev/shm tmpfs is required for Clan encryption; refusing to write the token.' >&2
    return 1
  fi
}

prompt_and_encrypt() {
  set +ax
  # Start Clan in the ready Nix shell before asking for the credential.
  clan vars set --help >/dev/null
  require_token_tmpfs
  local token
  printf '%s\n' 'Create the 30-day token with organization Self-hosted runners: write only:' \
    'https://github.com/settings/personal-access-tokens/new?name=WSL+render+runner&target_name=tyrode-dev&expires_in=30&organization_self_hosted_runners=write'
  IFS= read -r -s -p 'Paste the fine-grained token: ' token
  printf '\n' >&2
  if [[ ! $token =~ ^github_pat_[[:alnum:]_]{30,}$ ]]; then
    printf '%s\n' 'Not a fine-grained GitHub token.' >&2
    return 1
  fi
  require_token_tmpfs
  # Clan keeps the plaintext only in tmpfs for the duration of encryption.
  # It tries /dev/shm first; keep its Python temp fallback there too.
  # If /dev/shm disappears after the check, Clan can still fall back to Python's system temp directory.
  export TMPDIR=/dev/shm TEMP=/dev/shm TMP=/dev/shm
  printf '%s\n' "Encrypting with Clan. This can take a few minutes; don't interrupt."
  printf '%s' "$token" | clan vars set wsl myparcelle-ci-wsl-gpu/token
}

if [[ ! -s $secret_dir/secret ]]; then
  printf '%s\n' "Preparing Clan and its encryption plugin before the token prompt. This can take a few minutes; don't interrupt."
  nix shell --inputs-from . nixpkgs#age-plugin-se nixpkgs#util-linux \
    -c bash -euo pipefail -c "$(declare -f require_token_tmpfs prompt_and_encrypt); prompt_and_encrypt"
  if [[ -n $(git status --porcelain) ]] || ! credential_commit_valid "$upstream" "$(git rev-parse HEAD)"; then
    fail 'Clan did not commit only the encrypted variable; nothing has been pushed.'
  fi
fi
if [[ $(git rev-parse HEAD) != "$upstream" ]]; then
  printf '%s\n' 'Publishing the validated encrypted credential commit to the draft PR.'
  git push origin "HEAD:refs/heads/$branch"
else
  printf '%s\n' 'The encrypted JIT variable is already published; no credential change.'
fi
