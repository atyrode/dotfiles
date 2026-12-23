# shellcheck shell=bash
#
# Diagnostics. Every family here observes and none of them mutate; that
# rule is asserted structurally in checks/atyrode/atyrode-apply.nix.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.

doctor_host() {
  local requested="${1:-}" json="${2:-0}" host data system user home hostname identity_mode ok=true
  host="$(resolve_host "$requested")"
  data="$(host_json "$host")"
  system="$(actual_system)"
  user="$(actual_user)"
  home="$(actual_home)"
  hostname="$(actual_hostname)"
  identity_mode="$(jq -r '.identityMode // "fixed"' <<<"$data")"
  [[ "$(jq -r '.system' <<<"$data")" == "$system" ]] || ok=false
  [[ "$(jq -r '.username' <<<"$data")" == "$user" ]] || ok=false
  [[ "$identity_mode" != runtime || "$(jq -r '.homeDirectory' <<<"$data")" == "$home" ]] || ok=false
  local expected_hostname
  expected_hostname="$(jq -r '.hostname // empty' <<<"$data")"
  [[ -z "$expected_hostname" || "$expected_hostname" == "$hostname" ]] || ok=false

  if [[ "$json" == 1 ]]; then
    jq -nc --arg host "$host" --arg system "$system" --arg user "$user" --arg home "$home" \
      --arg hostname "$hostname" --argjson registered "$data" --argjson ok "$ok" \
      '{ok:$ok,host:$host,actual:{system:$system,username:$user,homeDirectory:$home,hostname:$hostname},registered:$registered}'
  else
    printf 'host: %s\nsystem: %s\nuser: %s\nhostname: %s\nstatus: %s\n' \
      "$host" "$system" "$user" "$hostname" "$([[ "$ok" == true ]] && echo ok || echo mismatch)"
  fi
  [[ "$ok" == true ]] || return "$EX_DATAERR"
}

doctor_git() {
  local json=0 online=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1 ;;
      --online) online=1 ;;
      *) die "$EX_USAGE" "unknown doctor git option: $1" ;;
    esac
    shift
  done

  git_checks='[]'
  local config_readable=true helper_rows="" helper_status=0
  local store_helpers=0 global_secure=false github_secure=false gitlab_secure=false
  local github_helper=false line name value

  if ! git config --list --show-origin >/dev/null 2>&1; then
    config_readable=false
  fi
  helper_rows="$(git config --show-origin --get-regexp '^credential(\..*)?\.helper$' 2>/dev/null)" ||
    helper_status=$?
  if ((helper_status > 1)); then
    config_readable=false
    helper_rows=""
  fi

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    IFS=$'\t ' read -r _ name value <<<"$line"
    if git_helper_is_store "$value"; then
      store_helpers=$((store_helpers + 1))
    fi
    case "$name" in
      credential.helper)
        if [[ -z "$value" ]]; then
          global_secure=false
        elif git_helper_is_secure "$value"; then
          global_secure=true
        fi
        ;;
      credential.https://github.com.helper | credential.https://gist.github.com.helper)
        if [[ -z "$value" ]]; then
          github_secure=false
        elif git_helper_is_secure "$value"; then
          github_secure=true
        fi
        git_helper_is_gh "$value" && github_helper=true
        ;;
      credential.https://gitlab.com.helper)
        if [[ -z "$value" ]]; then
          gitlab_secure=false
        elif git_helper_is_secure "$value"; then
          gitlab_secure=true
        fi
        ;;
    esac
  done <<<"$helper_rows"
  [[ "$global_secure" == false ]] || {
    github_secure=true
    gitlab_secure=true
  }

  local expected actual status code summary remediation
  expected='{"readable":true}'
  actual="$(jq -nc --argjson readable "$config_readable" '{readable:$readable}')"
  if [[ "$config_readable" == true ]]; then
    status=ok
    code=""
    summary="Git configuration is readable"
    remediation=""
  else
    status=failed
    code=configuration-unreadable
    summary="Git configuration could not be read safely"
    remediation="repair the Git configuration before relying on authentication or signing"
  fi
  git_check_add git-configuration home-manager true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  # Whether a commit can be made at all: git resolves the author from
  # user.name and user.email, and a generation that renders the signing key
  # while dropping those two (#590) signs nothing because nothing commits.
  local author_name author_email author_resolves=false
  author_name="$(git config --get user.name 2>/dev/null || true)"
  author_email="$(git config --get user.email 2>/dev/null || true)"
  [[ -z "$author_name" || -z "$author_email" ]] || author_resolves=true
  expected='{"name":true,"email":true}'
  actual="$(jq -nc --argjson name "$([[ -n "$author_name" ]] && echo true || echo false)" \
    --argjson email "$([[ -n "$author_email" ]] && echo true || echo false)" '{name:$name,email:$email}')"
  if [[ "$author_resolves" == true ]]; then
    git_check_add author-identity home-manager true ok "" \
      "commits are authored as $author_name <$author_email>" "" "$expected" "$actual"
  else
    git_check_add author-identity home-manager true failed author-unresolved \
      "git cannot name a commit author: user.name or user.email is missing from the managed configuration" \
      "apply the current Home Manager generation; the managed git configuration declares both" \
      "$expected" "$actual"
  fi

  # Identity is a placed private key, read directly by ssh-keygen -Y sign and
  # by ssh through IdentityFile, so no agent is consulted: a diagnostic that
  # depended on one would report a fresh login broken when nothing is. The key
  # is judged as a private key -- readable by this account, by nobody else --
  # and its public half, derived here, is what allowed-signers must name.
  local signing_config="" signing_path="" signing_mode="" signing_readable=false
  local signing_permissions=false signing_valid=false key_type="" key_blob="" signing_public_line=""
  signing_config="$(git config --global --get user.signingKey 2>/dev/null || true)"
  if [[ -n "$signing_config" ]]; then
    signing_path="$(expand_home_path "$signing_config")"
  fi
  if [[ -n "$signing_path" && -f "$signing_path" && -r "$signing_path" ]]; then
    signing_readable=true
    signing_mode="$(stat -L -c '%a' -- "$signing_path" 2>/dev/null || true)"
    if [[ "$signing_mode" =~ ^[0-7]{3,4}$ ]] &&
      (((8#$signing_mode & 8#077) == 0)); then
      signing_permissions=true
    fi
    if signing_public_line="$(ssh-keygen -y -P "" -f "$signing_path" 2>/dev/null)"; then
      signing_valid=true
      IFS=' ' read -r key_type key_blob _ <<<"$signing_public_line"
    fi
  fi
  expected='{"configured":true,"readable":true,"privateKey":true,"permissionsPrivate":true}'
  actual="$(jq -nc \
    --argjson configured "$([[ -n "$signing_config" ]] && echo true || echo false)" \
    --argjson readable "$signing_readable" \
    --argjson privateKey "$signing_valid" \
    --argjson permissionsPrivate "$signing_permissions" \
    --arg mode "$signing_mode" \
    '{configured:$configured,readable:$readable,privateKey:$privateKey,
      permissionsPrivate:$permissionsPrivate,mode:(if $mode == "" then null else $mode end)}')"
  if [[ "$signing_readable" == true && "$signing_valid" == true && "$signing_permissions" == true ]]; then
    status=ok
    code=""
    summary="the signing key is a private key placed for this account alone"
    remediation=""
  elif [[ -z "$signing_config" ]]; then
    status=not-applicable
    code=not-fleet-member
    summary="no signing key is configured: a portable profile is not a fleet member and signs nothing"
    remediation=""
  else
    # resolve_host dies on a machine that is not registered, and an exit inside
    # a command substitution ends the substitution before any `||` after it,
    # so the fallback has to sit on this side of the assignment.
    local identity_host
    identity_host="$(resolve_host 2>/dev/null)" || identity_host='<host>'
    status=failed
    code=signing-key-invalid
    summary="the configured signing key is missing, unreadable, not a private key, or readable by group or others"
    remediation="the key is a clan var placed by activation: on an operator device, clan vars generate $identity_host; then atyrode apply"
  fi
  git_check_add signing-key operator true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local signers_config="" signers_path="" signers_readable=false signers_match=false
  local signers_authorize=false
  signers_config="$(git config --global --get gpg.ssh.allowedSignersFile 2>/dev/null || true)"
  if [[ -n "$signers_config" ]]; then
    signers_path="$(expand_home_path "$signers_config")"
  fi
  if [[ -n "$signers_path" && -f "$signers_path" && -r "$signers_path" ]]; then
    signers_readable=true
    cmp -s -- "$signers_path" "$managed_git_allowed_signers" && signers_match=true
    if [[ "$signing_valid" == true ]] &&
      awk -v type="$key_type" -v blob="$key_blob" \
        '$2 == type && $3 == blob { found = 1 } END { exit !found }' "$signers_path"; then
      signers_authorize=true
    fi
  fi
  expected='{"configured":true,"readable":true,"managedContent":true,"signingKeyAuthorized":true}'
  actual="$(jq -nc \
    --argjson configured "$([[ -n "$signers_config" ]] && echo true || echo false)" \
    --argjson readable "$signers_readable" \
    --argjson managedContent "$signers_match" \
    --argjson signingKeyAuthorized "$signers_authorize" \
    '{configured:$configured,readable:$readable,managedContent:$managedContent,
      signingKeyAuthorized:$signingKeyAuthorized}')"
  if [[ "$signers_readable" == true && "$signers_match" == true && "$signers_authorize" == true ]]; then
    status=ok
    code=""
    summary="allowed_signers matches managed content and authorizes the configured signing key"
    remediation=""
  elif [[ "$signers_readable" == true && "$signers_match" == true && -z "$signing_config" ]]; then
    status=ok
    code=""
    summary="allowed_signers matches managed content; this profile signs nothing, so there is no key to authorize"
    remediation=""
  elif [[ "$signers_readable" == true && "$signers_match" == true ]]; then
    status=failed
    code=signing-key-unreviewed
    summary="allowed_signers matches managed content but does not name this machine's signing key"
    remediation="add the public key through a reviewed commit to modules/home/git/allowed-signers, then apply"
  else
    status=failed
    code=allowed-signers-drift
    summary="allowed_signers is missing, unreadable, or drifting from managed content"
    remediation="apply the current Home Manager configuration; do not edit allowed_signers manually"
  fi
  git_check_add allowed-signers home-manager true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local inside_work_tree=false forge_remotes=0 ssh_fetch=0 https_fetch=0
  local ssh_push=0 https_push=0 insecure_urls=0 unsafe_https_push=0
  local remote remote_is_forge kind url
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    inside_work_tree=true
    while IFS= read -r remote; do
      [[ -n "$remote" ]] || continue
      remote_is_forge=false
      while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        kind="$(git_forge_url_kind "$url")"
        case "$kind" in
          github-ssh | gitlab-ssh)
            ssh_fetch=$((ssh_fetch + 1))
            remote_is_forge=true
            ;;
          github-https | gitlab-https)
            https_fetch=$((https_fetch + 1))
            remote_is_forge=true
            ;;
          github-insecure | gitlab-insecure)
            insecure_urls=$((insecure_urls + 1))
            remote_is_forge=true
            ;;
        esac
      done < <(git remote get-url --all "$remote" 2>/dev/null || true)
      while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        kind="$(git_forge_url_kind "$url")"
        case "$kind" in
          github-ssh | gitlab-ssh)
            ssh_push=$((ssh_push + 1))
            remote_is_forge=true
            ;;
          github-https)
            https_push=$((https_push + 1))
            remote_is_forge=true
            [[ "$github_secure" == true ]] || unsafe_https_push=$((unsafe_https_push + 1))
            ;;
          gitlab-https)
            https_push=$((https_push + 1))
            remote_is_forge=true
            [[ "$gitlab_secure" == true ]] || unsafe_https_push=$((unsafe_https_push + 1))
            ;;
          github-insecure | gitlab-insecure)
            insecure_urls=$((insecure_urls + 1))
            remote_is_forge=true
            ;;
        esac
      done < <(git remote get-url --push --all "$remote" 2>/dev/null || true)
      [[ "$remote_is_forge" == false ]] || forge_remotes=$((forge_remotes + 1))
    done < <(git remote 2>/dev/null || true)
  fi
  expected='{"sshForAuthentication":true,"plaintextHelperRequired":false}'
  actual="$(jq -nc \
    --argjson insideWorkTree "$inside_work_tree" \
    --argjson forgeRemotes "$forge_remotes" \
    --argjson sshFetchUrls "$ssh_fetch" \
    --argjson httpsFetchUrls "$https_fetch" \
    --argjson sshPushUrls "$ssh_push" \
    --argjson httpsPushUrls "$https_push" \
    --argjson insecureUrls "$insecure_urls" \
    --argjson httpsPushWithoutSecureHelper "$unsafe_https_push" \
    '{insideWorkTree:$insideWorkTree,forgeRemotes:$forgeRemotes,sshFetchUrls:$sshFetchUrls,
      httpsFetchUrls:$httpsFetchUrls,sshPushUrls:$sshPushUrls,httpsPushUrls:$httpsPushUrls,
      insecureUrls:$insecureUrls,httpsPushWithoutSecureHelper:$httpsPushWithoutSecureHelper}')"
  if [[ "$inside_work_tree" == false || "$forge_remotes" -eq 0 ]]; then
    status=not-applicable
    code=no-forge-remote
    summary="Current directory has no GitHub or GitLab remote to classify"
    remediation=""
  elif [[ "$unsafe_https_push" -gt 0 || "$insecure_urls" -gt 0 ]]; then
    status=warning
    code=https-without-secure-helper
    summary="A forge remote can authenticate without SSH or a recognized non-plaintext helper"
    remediation="use an SSH remote, apply the managed pushInsteadOf rules, or configure an explicitly secure helper"
  else
    status=ok
    code=""
    summary="Current forge remotes use SSH for pushes or a recognized non-plaintext helper"
    remediation=""
  fi
  git_check_add remote-protocol git true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  doctor_git_authentication "$online"

  expected='{"storeHelperCount":0}'
  actual="$(jq -nc --argjson storeHelperCount "$store_helpers" '{storeHelperCount:$storeHelperCount}')"
  if [[ "$store_helpers" -eq 0 ]]; then
    status=ok
    code=""
    summary="No git-credential-store helper is configured"
    remediation=""
  else
    status=failed
    code=plaintext-helper
    summary="Git configuration contains a plaintext credential store helper"
    remediation="remove every credential.helper=store entry and use SSH or a verified secure helper"
  fi
  git_check_add credential-helper-plaintext git true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local credential_files=0
  [[ ! -e "$HOME/.git-credentials" && ! -L "$HOME/.git-credentials" ]] ||
    credential_files=$((credential_files + 1))
  local xdg_git_credentials="${XDG_CONFIG_HOME:-$HOME/.config}/git/credentials"
  [[ ! -e "$xdg_git_credentials" && ! -L "$xdg_git_credentials" ]] ||
    credential_files=$((credential_files + 1))
  expected='{"plaintextCredentialFileCount":0}'
  actual="$(jq -nc --argjson plaintextCredentialFileCount "$credential_files" \
    '{plaintextCredentialFileCount:$plaintextCredentialFileCount}')"
  if [[ "$credential_files" -eq 0 ]]; then
    status=ok
    code=""
    summary="No default git-credential-store file is present"
    remediation=""
  else
    status=failed
    code=plaintext-credential-file
    summary="A default plaintext Git credential file is present"
    remediation="confirm required credentials exist in SSH or a secure backend, then delete the plaintext file"
  fi
  git_check_add credential-file-plaintext operator true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local gh_available=false
  command -v gh >/dev/null 2>&1 && gh_available=true
  expected='{"declaredGhHelper":true,"ghAvailable":true}'
  actual="$(jq -nc --argjson declaredGhHelper "$github_helper" --argjson ghAvailable "$gh_available" \
    '{declaredGhHelper:$declaredGhHelper,ghAvailable:$ghAvailable}')"
  if [[ "$github_helper" == true && "$gh_available" == true ]]; then
    status=ok
    code=""
    summary="GitHub HTTPS exceptions delegate to the declared gh credential helper"
    remediation=""
  else
    status=failed
    code=gh-helper-unavailable
    summary="The declared GitHub CLI credential helper is missing or gh is unavailable"
    remediation="apply programs.gh.gitCredentialHelper.enable and repair the managed gh installation"
  fi
  git_check_add gh-credential-helper home-manager true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local gh_config_dir="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}"
  local gh_hosts_file="$gh_config_dir/hosts.yml" gh_hosts_present=false gh_hosts_readable=false
  local gh_plaintext=false env_token=false auth_json="" account_count=0 keyring_count=0
  local env_count=0 plaintext_source_count=0 unknown_source_count=0 auth_classified=false
  [[ ! -e "$gh_hosts_file" && ! -L "$gh_hosts_file" ]] || gh_hosts_present=true
  if [[ "$gh_hosts_present" == true && -r "$gh_hosts_file" ]]; then
    gh_hosts_readable=true
    grep -Eq '^[[:space:]]*oauth_token[[:space:]]*:' "$gh_hosts_file" && gh_plaintext=true
  fi
  local gh_mode="" gh_private=false
  if [[ "$gh_hosts_present" == true ]]; then
    gh_mode="$(stat -L -c '%a' -- "$gh_hosts_file" 2>/dev/null || true)"
    [[ "$gh_mode" =~ ^[0-7]*[0-7]00$ ]] && gh_private=true
  fi
  [[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${GH_ENTERPRISE_TOKEN:-}${GITHUB_ENTERPRISE_TOKEN:-}" ]] ||
    env_token=true

  if [[ "$online" == 1 && "$gh_available" == true && "$gh_plaintext" == false &&
    "$gh_hosts_present" == true && "$gh_hosts_readable" == true ]]; then
    show_command timeout 10s gh auth status --hostname github.com --json hosts
    if auth_json="$(timeout 10s gh auth status --hostname github.com --json hosts 2>/dev/null)" &&
      jq -e '.hosts | type == "object"' >/dev/null 2>&1 <<<"$auth_json"; then
      auth_classified=true
      account_count="$(jq '[.hosts[][]?] | length' <<<"$auth_json")"
      keyring_count="$(jq '[.hosts[][]? | select(.tokenSource == "keyring")] | length' <<<"$auth_json")"
      env_count="$(jq '[.hosts[][]? | select(.tokenSource | endswith("_TOKEN"))] | length' <<<"$auth_json")"
      plaintext_source_count="$(jq \
        '[.hosts[][]? | select(.tokenSource != "" and .tokenSource != "keyring"
          and ((.tokenSource | endswith("_TOKEN")) | not))] | length' <<<"$auth_json")"
      unknown_source_count="$(jq '[.hosts[][]? | select(.tokenSource == "")] | length' <<<"$auth_json")"
    fi
  fi

  expected='{"plaintextTokenFile":false,"durableTokenSource":"keyring"}'
  actual="$(jq -nc \
    --argjson hostsPresent "$gh_hosts_present" \
    --argjson hostsReadable "$gh_hosts_readable" \
    --argjson plaintextTokenFile "$gh_plaintext" \
    --argjson environmentToken "$env_token" \
    --argjson accountCount "$account_count" \
    --argjson keyringAccountCount "$keyring_count" \
    --argjson environmentAccountCount "$env_count" \
    --argjson plaintextSourceCount "$plaintext_source_count" \
    --argjson unknownSourceCount "$unknown_source_count" \
    '{hostsPresent:$hostsPresent,hostsReadable:$hostsReadable,plaintextTokenFile:$plaintextTokenFile,
      environmentToken:$environmentToken,accountCount:$accountCount,
      keyringAccountCount:$keyringAccountCount,environmentAccountCount:$environmentAccountCount,
      plaintextSourceCount:$plaintextSourceCount,unknownSourceCount:$unknownSourceCount}')"
  if [[ "$gh_plaintext" == true || "$plaintext_source_count" -gt 0 ]] &&
    [[ "$(uname -s)" != Darwin && "$gh_private" == true ]]; then
    # Accepted limitation (docs/secrets.md#git-identity): a headless host has no
    # keyring, and one there would be unlocked for this same user anyway.
    status=warning
    code=gh-plaintext-token-accepted
    summary="GitHub CLI token is stored in $gh_hosts_file (mode $gh_mode, readable by any process of this user); headless Linux has no keyring"
    remediation="keep the token narrowly scoped and expiring; replace it with a fresh one on expiry or suspected exposure"
  elif [[ "$gh_plaintext" == true || "$plaintext_source_count" -gt 0 ]]; then
    status=failed
    code=gh-plaintext-token
    summary="GitHub CLI authentication is stored in a plaintext configuration file"
    [[ "$(uname -s)" == Darwin || "$gh_private" == true ]] ||
      summary="$summary $gh_hosts_file whose mode ${gh_mode:-unknown} is not owner-only"
    remediation="log out, repair a platform keyring, log in again, and verify gh reports tokenSource=keyring"
  elif [[ "$gh_hosts_present" == true && "$gh_hosts_readable" == false ]]; then
    status=failed
    code=gh-storage-unreadable
    summary="GitHub CLI credential storage exists but cannot be classified"
    remediation="repair permissions, then verify the token source before using gh authentication"
  elif [[ "$gh_hosts_present" == false && "$env_token" == false ]]; then
    status=not-applicable
    code=gh-not-authenticated
    summary="GitHub CLI has no persisted account to classify"
    remediation=""
  elif [[ "$env_token" == true || "$env_count" -gt 0 ]]; then
    status=warning
    code=gh-environment-token
    summary="GitHub CLI is using a process token whose external storage cannot be verified"
    remediation="inject it only from an approved secret manager and never persist it in shell or gh configuration"
  elif [[ "$auth_classified" == true && "$account_count" -gt 0 && "$account_count" -eq "$keyring_count" &&
    "$unknown_source_count" -eq 0 ]]; then
    status=ok
    code=""
    summary="GitHub.com durable authentication is stored in the platform keyring"
    remediation=""
  else
    status=warning
    code=gh-storage-unverified
    summary="GitHub CLI credential storage has no visible plaintext token, but its token source is unverified"
    remediation="atyrode doctor git --online checks github.com through gh auth status; offline inspection does not query hosts"
  fi
  git_check_add gh-auth-storage gh true "$status" "$code" "$summary" "$remediation" \
    "$expected" "$actual"

  local ok=false result
  jq -e 'all(.[]; .status != "failed")' <<<"$git_checks" >/dev/null && ok=true
  result="$(jq -nc --argjson ok "$ok" --argjson insideWorkTree "$inside_work_tree" \
    --argjson checks "$git_checks" \
    '{schemaVersion:1,command:"doctor git",ok:$ok,
      repository:{insideWorkTree:$insideWorkTree},checks:$checks,
      mutationBoundary:"read-only probes"}')"
  if [[ "$json" == 1 ]]; then
    printf '%s\n' "$result"
  else
    jq -r '.checks[] | "\(.id): \(.status) — \(.summary)"' <<<"$result"
    jq -r '"status: \(if .ok then "ready" else "problems found" end)"' <<<"$result"
  fi
  [[ "$ok" == true ]] || return "$EX_UNAVAILABLE"
}
doctor_tools() {
  local json=0 rows='[]' status path entry command capability platform host data expected remediation
  [[ "${1:-}" != --json ]] || json=1
  host="$(resolve_host)"
  data="$(host_json "$host")"
  while IFS= read -r entry; do
    command="$(jq -r '.command' <<<"$entry")"
    capability="$(jq -r '.capability' <<<"$entry")"
    platform="$(jq -r '.platform // empty' <<<"$entry")"
    expected=false
    if jq -e --arg capability "$capability" '.capabilities | index($capability)' <<<"$data" >/dev/null &&
      [[ -z "$platform" || "$platform" == "$(jq -r '.platform' <<<"$data")" ]]; then
      expected=true
    fi
    if path="$(command -v "$command" 2>/dev/null)"; then
      status=ok
    elif [[ "$expected" == false ]]; then
      # Absent because this machine does not ask for it or cannot have it at
      # all, which is what every other family calls not-applicable. Reporting
      # it as missing invites an operator to repair a machine that is already
      # correct: bwrap is a Linux kernel facility, and no amount of applying
      # will put one on a Mac.
      status=not-applicable
      path=''
    else
      status=missing
      path=''
    fi
    remediation="enable the $capability capability and apply the registered host; do not install globally"
    rows="$(jq -c --argjson entry "$entry" --arg status "$status" --arg path "$path" \
      --argjson expected "$expected" --arg remediation "$remediation" \
      '. + [$entry + {status:$status,path:$path,expected:$expected,remediation:(if $status == "missing" then $remediation else null end)}]' <<<"$rows")"
  done < <(jq -c '.[]' "$tool_inventory")
  if [[ "$json" == 1 ]]; then
    printf '%s\n' "$rows"
  else jq -r '.[] | "\(.name): \(.status) [\(.capability)]\(if .path == "" then "" else " (\(.path))" end)"' <<<"$rows"; fi
  # Findings are exit 69 like every other family, so the combined report keeps
  # the complete output instead of treating a missing tool as a crash.
  jq -e 'all(.[]; (.expected | not) or .status == "ok")' <<<"$rows" >/dev/null || return "$EX_UNAVAILABLE"
}

system_checks='[]'
system_fixture='{}'

system_check_add() {
  system_checks="$(jq -c --argjson row "$(check_row "$@")" '. + [$row]' <<<"$system_checks")"
}

load_system_fixture() {
  local fixture_path="${_ATYRODE_TEST_SYSTEM_FIXTURE:-}"

  if [[ "$test_hooks" != 1 || -z "$fixture_path" ]]; then
    printf '{}\n'
    return
  fi
  [[ -f "$fixture_path" && ! -L "$fixture_path" ]] ||
    die "$EX_DATAERR" "system diagnostic fixture must be a regular file"
  jq -ec 'select(type == "object")' "$fixture_path" ||
    die "$EX_DATAERR" "system diagnostic fixture is not a JSON object"
}

has_system_fixture() {
  [[ "$system_fixture" != '{}' ]]
}

is_nixos_owned() {
  local data="$1"

  if jq -e '.activation == "nixos" or .activation == "nixos-wsl"' <<<"$data" >/dev/null; then
    return 0
  fi
  has_capability "$data" server
}

nix_system_owner() {
  local data="$1" platform="$2"

  if [[ "$platform" == darwin ]]; then
    printf 'nix-darwin\n'
  elif is_nixos_owned "$data"; then
    printf 'nixos\n'
  else
    printf 'system\n'
  fi
}

probe_login_shell() {
  local data="$1" platform="$2" user="$3"
  local owner expected current="" executable=false listed=false status code summary remediation
  local expected_json actual_json nixos_wrapped=false

  if [[ "$platform" == darwin ]]; then
    owner=nix-darwin
    expected="$(jq -r '.loginShell.darwinPath' "$system_policy")"
  elif is_nixos_owned "$data"; then
    owner=nixos
    expected="$(jq -r '.loginShell.nixosPath' "$system_policy")"
  else
    # No system configuration owns the account database on a home-manager host,
    # which is why this case exists at all. Apply converges it, so apply is the
    # owner named here.
    owner=atyrode
    expected="$HOME/.nix-profile/bin/zsh"
  fi

  if has_system_fixture; then
    current="$(jq -r '.loginShell.path // empty' <<<"$system_fixture")"
    executable="$(jq -r '.loginShell.executable // false' <<<"$system_fixture")"
    listed="$(jq -r '.loginShell.listed // false' <<<"$system_fixture")"
  else
    if [[ "$platform" == darwin ]]; then
      current="$(/usr/bin/dscl . -read "/Users/$user" UserShell 2>/dev/null | awk '{ print $2 }')"
    elif command -v getent >/dev/null 2>&1; then
      current="$(getent passwd "$user" 2>/dev/null | awk -F: 'NR == 1 { print $7 }')"
    fi
    [[ -x "$current" ]] && executable=true
    grep -Fqx -- "$current" /etc/shells 2>/dev/null && listed=true
  fi

  # NixOS may write its generated wrapped Zsh directly to the account database.
  # That path is owned by the active system closure and intentionally does not
  # need a second, store-specific entry in /etc/shells.
  if [[ "$owner" == nixos && "$current" == /nix/store/*-wrapped-zsh/wrapper &&
    "$executable" == true ]]; then
    nixos_wrapped=true
  fi

  expected_json="$(jq -nc --arg path "$expected" '{program:"zsh",path:$path,listed:true,executable:true}')"
  actual_json="$(jq -nc --arg path "$current" --argjson executable "$executable" \
    --argjson listed "$listed" '{path:$path,executable:$executable,listed:$listed,source:"account-database"}')"
  if { [[ "$current" == "$expected" && "$executable" == true && "$listed" == true ]]; } ||
    [[ "$nixos_wrapped" == true ]]; then
    status=ok
    code=""
    summary="account login shell is the managed Zsh path"
    remediation=""
  else
    status=incomplete
    code="login-shell-mismatch"
    summary="Zsh is installed but the account login shell is not operationally configured"
    if [[ "$platform" == darwin ]]; then
      remediation="apply nix-darwin again; its activation owns the primary account UserShell"
    elif [[ "$owner" == nixos ]]; then
      remediation="configure programs.zsh and users.users.<name>.shell in the NixOS infrastructure"
    else
      remediation="run atyrode apply with privilege; it registers and selects the managed Zsh path"
    fi
  fi
  system_check_add login-shell "$owner" true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

probe_nix_daemon() {
  local data="$1" platform="$2" reachable=false owner status code summary remediation expected_json actual_json

  owner="$(nix_system_owner "$data" "$platform")"
  if has_system_fixture; then
    reachable="$(jq -r '.nix.daemonReachable // false' <<<"$system_fixture")"
  elif nix store info --store daemon --json >/dev/null 2>&1; then
    reachable=true
  fi
  expected_json='{"store":"daemon","reachable":true}'
  actual_json="$(jq -nc --argjson reachable "$reachable" '{store:"daemon",reachable:$reachable}')"
  if [[ "$reachable" == true ]]; then
    status=ok
    code=""
    summary="the system-owned Nix daemon is reachable"
    remediation=""
  else
    status=incomplete
    code="nix-daemon-unreachable"
    summary="the Nix client cannot reach the daemon"
    remediation="repair the system Nix service; Home Manager cannot own or restart it"
  fi
  system_check_add nix-daemon "$owner" true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

probe_nix_policy() {
  local data="$1" platform="$2" owner config_json='{}'
  local trusted_exact=false substituters_exact=false keys_exact=false signatures=false optimiser=false
  local status code summary remediation expected_json actual_json expected_users
  local expected_substituters expected_keys

  owner="$(nix_system_owner "$data" "$platform")"
  expected_users="$(jq -c 'select(.nixTrustedUsers != null) | .nixTrustedUsers | sort' <<<"$data")"
  if [[ -z "$expected_users" ]]; then
    expected_users="$(jq -c '.nix.trustedUsers | sort' "$system_policy")"
  fi
  # The official cache and its key are the whole reviewed list; anything else
  # the daemon substitutes from or trusts is drift.
  expected_substituters="$(jq -c '[.nix.substituter]' "$system_policy")"
  expected_keys="$(jq -c '[.nix.trustedPublicKey]' "$system_policy")"
  if has_system_fixture; then
    trusted_exact="$(jq -r '.nix.trustedUsersExact // false' <<<"$system_fixture")"
    substituters_exact="$(jq -r '.nix.substitutersExact // false' <<<"$system_fixture")"
    keys_exact="$(jq -r '.nix.trustedKeysExact // false' <<<"$system_fixture")"
    signatures="$(jq -r '.nix.signaturesRequired // false' <<<"$system_fixture")"
    optimiser="$(jq -r '.nix.optimiserScheduled // false' <<<"$system_fixture")"
  else
    config_json="$(nix config show --json 2>/dev/null || printf '{}')"
    jq -e --argjson expected "$expected_users" \
      '.["trusted-users"].value | sort == $expected' <<<"$config_json" >/dev/null && trusted_exact=true
    jq -e --argjson expected "$expected_substituters" \
      '.["substituters"].value == $expected' <<<"$config_json" >/dev/null && substituters_exact=true
    jq -e --argjson expected "$expected_keys" \
      '.["trusted-public-keys"].value == $expected' <<<"$config_json" >/dev/null && keys_exact=true
    jq -e '.["require-sigs"].value == true' <<<"$config_json" >/dev/null && signatures=true
    if [[ "$platform" == darwin ]] && /bin/launchctl print \
      "system/$(jq -r '.nix.darwinOptimiserLabel' "$system_policy")" >/dev/null 2>&1; then
      optimiser=true
    fi
  fi

  # Expected carries the reviewed public strings from the inventory; actual
  # stays boolean so a machine's raw substituter list, which may hold a
  # credentialed URL, never reaches the diagnostic.
  expected_json="$(jq -nc --argjson trustedUsers "$expected_users" \
    --argjson substituters "$expected_substituters" --argjson trustedPublicKeys "$expected_keys" \
    --argjson scheduled "$([[ "$platform" == darwin ]] && echo true || echo false)" \
    '{trustedUsers:$trustedUsers,substituters:$substituters,trustedPublicKeys:$trustedPublicKeys,
      signaturesRequired:true,optimiserScheduled:$scheduled}')"
  actual_json="$(jq -nc --argjson trustedUsersExact "$trusted_exact" \
    --argjson substitutersExact "$substituters_exact" --argjson trustedKeysExact "$keys_exact" \
    --argjson signaturesRequired "$signatures" --argjson optimiserScheduled "$optimiser" \
    '{trustedUsersExact:$trustedUsersExact,substitutersExact:$substitutersExact,
      trustedKeysExact:$trustedKeysExact,signaturesRequired:$signaturesRequired,
      optimiserScheduled:$optimiserScheduled}')"
  if [[ "$trusted_exact" == true && "$substituters_exact" == true && "$keys_exact" == true &&
    "$signatures" == true && ("$platform" != darwin || "$optimiser" == true) ]]; then
    status=ok
    code=""
    summary="Nix trust, signed cache, and optimisation ownership match policy"
    remediation=""
  else
    status=incomplete
    code="nix-policy-drift"
    summary="effective Nix daemon policy differs from the reviewed system boundary"
    remediation="repair the owning nix-darwin or NixOS/Nix-daemon configuration; do not use a user nix.conf override"
  fi
  system_check_add nix-policy "$owner" true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

probe_container_engine() {
  local data="$1" platform="$2" user="$3" required=false groups="" docker_group=false mode=unavailable
  local owner status code summary remediation expected_json actual_json uid socket security

  owner="$(portable_system_owner "$data")"
  has_capability "$data" containers && required=true
  if has_system_fixture; then
    docker_group="$(jq -r '.container.dockerGroup // false' <<<"$system_fixture")"
    mode="$(jq -r '.container.mode // "unavailable"' <<<"$system_fixture")"
  else
    groups="$(id -Gn "$user" 2>/dev/null || true)"
    word_in_list docker "$groups" && docker_group=true
    if [[ "$required" == true && "$platform" == darwin ]]; then
      if docker --context "$(jq -r '.containers.darwin.context' "$system_policy")" \
        info --format '{{.ServerVersion}}' >/dev/null 2>&1; then
        mode=orbstack
      fi
    elif [[ "$required" == true ]]; then
      uid="$(id -u "$user" 2>/dev/null || true)"
      socket="$(jq -r '.containers.linux.socketTemplate' "$system_policy")"
      socket="${socket//\{uid\}/$uid}"
      security="$(docker --host "unix://$socket" info --format '{{json .SecurityOptions}}' 2>/dev/null || true)"
      grep -qi "$(jq -r '.containers.linux.requiredSecurityOption' "$system_policy")" \
        <<<"$security" && mode=rootless
    fi
  fi

  if [[ "$platform" == darwin ]]; then
    expected_json='{"mode":"orbstack","dockerGroup":false}'
  else
    expected_json='{"mode":"rootless","dockerGroup":false}'
  fi
  actual_json="$(jq -nc --arg mode "$mode" --argjson dockerGroup "$docker_group" \
    '{mode:$mode,dockerGroup:$dockerGroup}')"
  if [[ "$docker_group" == true ]]; then
    status=incomplete
    code="docker-group-membership"
    summary="the account belongs to the root-equivalent Docker group"
    remediation="remove Docker-group membership and use a rootless user engine; this command never changes groups"
  elif [[ "$required" != true ]]; then
    status=not-applicable
    code="capability-not-selected"
    summary="the containers capability is not selected"
    remediation=""
  elif [[ ("$platform" == darwin && "$mode" == orbstack) ||
    ("$platform" != darwin && "$mode" == rootless) ]]; then
    status=ok
    code=""
    summary="the declared container engine is reachable without root-equivalent membership"
    remediation=""
  else
    status=incomplete
    code="container-engine-unavailable"
    summary="container clients are installed but the declared engine policy is not operational"
    if [[ "$platform" == darwin ]]; then
      remediation="start and repair the nix-darwin-selected OrbStack engine"
    else
      remediation="configure a rootless Docker engine at the per-user socket; never add the user to the Docker group"
    fi
  fi
  system_check_add container-engine "$owner" "$required" "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

probe_antivirus() {
  local data="$1" owner present=false binary status code summary remediation
  local expected_json actual_json reason

  owner="$(portable_system_owner "$data")"
  reason="$(jq -r '.antivirus.reason' "$system_policy")"
  if has_system_fixture; then
    present="$(jq -r '.antivirus.binariesPresent // false' <<<"$system_fixture")"
  else
    for binary in clamscan freshclam; do
      if command -v "$binary" >/dev/null 2>&1; then
        present=true
        break
      fi
    done
  fi
  expected_json='{"managed":false,"binariesPresent":false}'
  actual_json="$(jq -nc --argjson binariesPresent "$present" \
    '{managed:false,binariesPresent:$binariesPresent,signatures:null,scanningWorkflow:null}')"
  if [[ "$present" == true ]]; then
    status=incomplete
    code="unmanaged-antivirus-present"
    summary="ClamAV binaries are present without owned signatures or a scanning workflow"
    remediation="remove the undeclared binaries, or first define a system-owned update, scan, and response policy"
  else
    status=not-applicable
    code="not-configured"
    summary="ClamAV is intentionally absent because no host owns signatures and scanning"
    remediation="$reason"
  fi
  system_check_add antivirus-data "$owner" false "$status" "$code" \
    "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

android_rule_roots() {
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_UDEV_ROOT:-}" ]]; then
    printf '%s\n' "$_ATYRODE_TEST_UDEV_ROOT"
  else
    jq -r '.android.linuxRuleRoots[]' "$system_policy"
  fi
}

probe_android_policy() {
  local groups="$1" root file group base rule

  while IFS= read -r root; do
    [[ -d "$root" ]] || continue
    for file in "$root"/*.rules; do
      [[ -f "$file" && -r "$file" ]] || continue
      base="${file##*/}"
      case "$base" in
        *android* | *Android* | *adb* | *ADB*) ;;
        *) continue ;;
      esac
      while IFS= read -r rule || [[ -n "$rule" ]]; do
        [[ ! "$rule" =~ ^[[:space:]]*# ]] || continue
        grep -Eq 'ATTR(S)?\{idVendor\}' <<<"$rule" 2>/dev/null || continue
        if grep -Eq 'TAG\+?=[[:space:]]*"uaccess"' <<<"$rule" 2>/dev/null; then
          printf 'uaccess\n'
          return
        fi
        while IFS= read -r group; do
          if grep -Eq "GROUP\\+?=[[:space:]]*\"$group\"" <<<"$rule" 2>/dev/null &&
            word_in_list "$group" "$groups"; then
            printf 'group:%s\n' "$group"
            return
          fi
        done < <(jq -r '.android.acceptedGroups[]' "$system_policy")
      done <"$file"
    done
  done < <(android_rule_roots)
  printf 'missing\n'
}

probe_device_permissions() {
  local data="$1" platform="$2" user="$3" required=false adb_available=false policy=not-applicable
  local owner groups status code summary remediation expected_json actual_json

  owner="$(portable_system_owner "$data")"
  has_capability "$data" mobile && required=true
  if [[ "$required" != true ]]; then
    expected_json='{"policy":null}'
    actual_json='{"adbAvailable":null,"policy":null}'
    system_check_add device-permissions "$owner" false not-applicable capability-not-selected \
      "the mobile capability is not selected" "" "$expected_json" "$actual_json"
    return
  fi
  if [[ "$platform" == darwin ]]; then
    if has_system_fixture && jq -e 'has("device")' <<<"$system_fixture" >/dev/null; then
      adb_available="$(jq -r '.device.adbAvailable // false' <<<"$system_fixture")"
    elif command -v adb >/dev/null 2>&1; then
      adb_available=true
    fi
    expected_json='{"policy":"macos-user-authorization"}'
    actual_json="$(jq -nc --argjson adbAvailable "$adb_available" \
      '{adbAvailable:$adbAvailable,policy:"macos-user-authorization"}')"
    if [[ "$adb_available" == true ]]; then
      status=ok
      code=""
      summary="ADB is installed; macOS owns per-device authorization at connection time"
      remediation=""
    else
      status=incomplete
      code="android-tools-missing"
      summary="the mobile capability is selected but ADB is unavailable"
      remediation="reapply the registered host so Home Manager provides Android platform tools"
    fi
    system_check_add device-permissions "$owner" true "$status" "$code" \
      "$summary" "$remediation" "$expected_json" "$actual_json"
    return
  fi

  if has_system_fixture && jq -e '.device | has("adbAvailable")' <<<"$system_fixture" >/dev/null; then
    adb_available="$(jq -r '.device.adbAvailable // false' <<<"$system_fixture")"
  else
    command -v adb >/dev/null 2>&1 && adb_available=true
  fi
  if has_system_fixture && jq -e '.device | has("policy")' <<<"$system_fixture" >/dev/null; then
    policy="$(jq -r '.device.policy // "missing"' <<<"$system_fixture")"
  else
    groups="$(id -Gn "$user" 2>/dev/null || true)"
    policy="$(probe_android_policy "$groups")"
  fi
  expected_json='{"adbAvailable":true,"policy":["uaccess","reviewed-user-group"]}'
  actual_json="$(jq -nc --argjson adbAvailable "$adb_available" --arg policy "$policy" \
    '{adbAvailable:$adbAvailable,policy:$policy}')"
  if [[ "$adb_available" == true && ("$policy" == uaccess || "$policy" == group:*) ]]; then
    status=ok
    code=""
    summary="ADB is installed and a reviewed udev access policy is present"
    remediation=""
  else
    status=incomplete
    code="android-device-permissions"
    summary="Android binaries are installed but Linux device access is not operationally configured"
    remediation="add a system-owned Android udev uaccess rule or reviewed adbusers/plugdev rule; do not run privileged ADB"
  fi
  system_check_add device-permissions "$owner" true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

probe_homebrew_drift() {
  local platform="$1" available=false drift=true probe_failed=false
  local check_status=127 cleanup_status=127
  local status code summary remediation
  local expected_count expected_json actual_json

  expected_count="$(jq 'length' "$homebrew_cask_inventory")"
  expected_json="$(jq -nc --argjson casks "$expected_count" '{cleanup:"zap",expectedCasks:$casks}')"
  if [[ "$platform" != darwin ]]; then
    actual_json='{"available":null,"drift":null}'
    system_check_add homebrew-drift nix-darwin false not-applicable platform-not-darwin \
      "Homebrew is not part of the Linux ownership boundary" "" "$expected_json" "$actual_json"
    return
  fi
  # A fixture answers only for the keys it declares: a fixture WITHOUT .homebrew
  # falls through to the live probe below, which is how the check suite reaches
  # the real brew invocation without letting every other probe read the build
  # host. Production never evaluates the second conjunct — it has no fixture, so
  # has_system_fixture is false and the live branch always runs there.
  if has_system_fixture && jq -e 'has("homebrew")' <<<"$system_fixture" >/dev/null; then
    available="$(jq -r '.homebrew.available // false' <<<"$system_fixture")"
    drift="$(jq -r 'if .homebrew | has("drift") then .homebrew.drift else true end' \
      <<<"$system_fixture")"
    probe_failed="$(jq -r '.homebrew.probeFailed // false' <<<"$system_fixture")"
  elif command -v brew >/dev/null 2>&1; then
    available=true
    check_status=0
    cleanup_status=0
    env -u HOMEBREW_BUNDLE_FILE HOMEBREW_NO_AUTO_UPDATE=1 \
      brew bundle check --no-upgrade --file "$homebrew_brewfile" </dev/null >/dev/null 2>&1 || check_status=$?
    env -u HOMEBREW_BUNDLE_FILE HOMEBREW_NO_AUTO_UPDATE=1 \
      brew bundle cleanup --file "$homebrew_brewfile" </dev/null >/dev/null 2>&1 || cleanup_status=$?
    if [[ "$check_status" -gt 1 || "$cleanup_status" -gt 1 ]]; then
      probe_failed=true
    fi
    [[ "$check_status" -eq 0 && "$cleanup_status" -eq 0 ]] && drift=false
  fi
  actual_json="$(jq -nc --argjson available "$available" --argjson drift "$drift" \
    --argjson probeFailed "$probe_failed" \
    '{available:$available,drift:$drift,probeFailed:$probeFailed,
      probe:"brew-bundle-check-and-cleanup-without-force"}')"
  if [[ "$available" != true ]]; then
    status=incomplete
    code="homebrew-unavailable"
    summary="nix-darwin expects Homebrew but brew is unavailable"
    remediation="repair the nix-homebrew installation, then re-run the non-destructive drift check"
  elif [[ "$probe_failed" == true ]]; then
    status=incomplete
    code="homebrew-probe-failed"
    summary="Homebrew state could not be compared with the immutable Brewfile"
    remediation="repair Homebrew or Brew Bundle, then rerun the read-only drift check"
  elif [[ "$drift" == false ]]; then
    status=ok
    code=""
    summary="Homebrew matches the immutable nix-darwin Brewfile"
    remediation=""
  else
    status=incomplete
    code="homebrew-drift"
    summary="Homebrew has missing or extra state relative to the generated Brewfile"
    remediation="declare the drift or run atyrode apply; activation uninstalls and zaps undeclared state"
  fi
  system_check_add homebrew-drift nix-darwin true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

# Where the files bootstrap repairs live. A build sandbox is not root of a
# real /etc and a probe that read the builder's would answer for the wrong
# machine, so a scenario relocates the tree through this seam exactly as
# bootstrap/install.sh relocates its own.
bootstrap_etc_root() {
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_ETC_ROOT:-}" ]]; then
    printf '%s' "$_ATYRODE_TEST_ETC_ROOT"
  else
    printf '/etc'
  fi
}

# The residue of an interrupted or superseded Nix installation on macOS.
# bootstrap/install.sh repairs these states before Nix exists, which is the
# only moment it can; nothing re-examined them afterwards, so a machine that
# installed successfully years ago could carry any of them and never be told.
# Detection is not repair and belongs where the knowledge is shared: this
# probe reads the same paths install.sh's detectors read, and names the
# command that repairs what it finds.
#
# The sixth state install.sh knows, an orphaned Nix Store volume, is
# deliberately absent: its own detector requires the store database to be
# missing, and a machine running this CLI out of the store always has one.
probe_bootstrap_residue() { # platform host
  local platform="$1" host="$2" etc target backup entry link_target named
  local -a backups=() unrecognised=() stale_links=() anchors=()
  local fstab="" status code summary remediation expected_json actual_json

  expected_json='{"shellProfileBackups":[],"unrecognisedProfiles":[],"staleEtcLinks":[],"brokenTrustAnchors":[],"staleFstabEntry":null}'
  if [[ "$platform" != darwin ]]; then
    actual_json='{"shellProfileBackups":null,"unrecognisedProfiles":null,"staleEtcLinks":null,"brokenTrustAnchors":null,"staleFstabEntry":null}'
    system_check_add bootstrap-residue bootstrap false not-applicable platform-not-darwin \
      "the states bootstrap repairs are macOS system state" "" "$expected_json" "$actual_json"
    return
  fi
  etc="$(bootstrap_etc_root)"

  # A backup identical to its target is what a completed install leaves
  # behind; one that differs is an original the install never restored.
  for target in "$etc/bashrc" "$etc/profile.d/nix.sh" "$etc/zshrc" \
    "$etc/bash.bashrc" "$etc/zsh/zshrc"; do
    backup="$target.backup-before-nix"
    [[ -e "$backup" ]] || continue
    [[ -e "$target" ]] && cmp -s "$backup" "$target" && continue
    backups+=("$target")
  done

  # A regular file carrying the installer's marker where nix-darwin expects
  # to own a link: activation will refuse until it is moved aside.
  for target in "$etc/bashrc" "$etc/zshrc" "$etc/bash.bashrc" "$etc/zsh/zshrc"; do
    [[ -f "$target" && ! -L "$target" ]] || continue
    grep -q '^# End Nix$' "$target" 2>/dev/null || continue
    unrecognised+=("$target")
  done

  # Links into a store path or /etc/static that resolve to nothing: the
  # generation they named is gone and every reader of them fails.
  if [[ -d "$etc" ]]; then
    while IFS= read -r entry; do
      [[ -L "$entry" && ! -e "$entry" ]] || continue
      link_target="$(readlink "$entry" 2>/dev/null)" || continue
      case "$link_target" in
        /nix/store/* | /etc/static | /etc/static/* | */etc/static | */etc/static/*) ;;
        *) continue ;;
      esac
      stale_links+=("$entry")
    done < <(find -H "$etc" -type l 2>/dev/null | LC_ALL=C sort)
  fi

  # The TLS anchors Nix reads. Unreadable or empty is the state that turns
  # every substituter into a download failure with no obvious cause. A path
  # nix.conf names answers for itself whether or not it is there; the
  # conventional one answers only once something occupies it, because a
  # machine that keeps its anchors elsewhere is not broken.
  # A machine with no nix.conf names nothing, which is not a failure: under
  # pipefail the missing file would otherwise end this probe in silence.
  named="$(awk '$1 == "ssl-cert-file" { print $3 }' "$etc/nix/nix.conf" 2>/dev/null | tail -n 1 || true)"
  for target in "$etc/ssl/certs/ca-certificates.crt" "$named"; do
    [[ -n "$target" ]] || continue
    case "$target" in "$etc"/*) ;; *) continue ;; esac
    [[ "$target" == "$named" || -e "$target" || -L "$target" ]] || continue
    [[ -r "$target" && -s "$target" ]] && continue
    word_in_list "$target" "${anchors[*]-}" && continue
    anchors+=("$target")
  done

  # An fstab line mounting /nix from a volume UUID that no longer resolves
  # leaves the machine unbootable into its own store.
  if [[ -f "$etc/fstab" && ! -L "$etc/fstab" ]]; then
    local uuid
    uuid="$(awk '$2 == "/nix" && $3 == "apfs" {
        for (i = 1; i <= NF; i++)
          if ($i ~ /^UUID=/) { sub(/^UUID=/, "", $i); print $i; exit }
      }' "$etc/fstab")"
    if [[ -n "$uuid" ]] && ! diskutil info "$uuid" >/dev/null 2>&1; then
      fstab="$etc/fstab"
    fi
  fi

  actual_json="$(jq -nc \
    --args '{shellProfileBackups:$ARGS.positional}' "${backups[@]+"${backups[@]}"}")"
  actual_json="$(jq -nc --argjson base "$actual_json" \
    --args '$base + {unrecognisedProfiles:$ARGS.positional}' "${unrecognised[@]+"${unrecognised[@]}"}")"
  actual_json="$(jq -nc --argjson base "$actual_json" \
    --args '$base + {staleEtcLinks:$ARGS.positional}' "${stale_links[@]+"${stale_links[@]}"}")"
  actual_json="$(jq -nc --argjson base "$actual_json" \
    --args '$base + {brokenTrustAnchors:$ARGS.positional}' "${anchors[@]+"${anchors[@]}"}")"
  actual_json="$(jq -nc --argjson base "$actual_json" --arg fstab "$fstab" \
    '$base + {staleFstabEntry:(if $fstab == "" then null else $fstab end)}')"

  if jq -e '[.shellProfileBackups,.unrecognisedProfiles,.staleEtcLinks,.brokenTrustAnchors]
      | all(length == 0)' <<<"$actual_json" >/dev/null && [[ -z "$fstab" ]]; then
    status=ok
    code=""
    summary="no residue from an interrupted or superseded Nix installation"
    remediation=""
  else
    status=incomplete
    code="bootstrap-residue"
    summary="$(jq -r '[
        (.shellProfileBackups | length | if . > 0 then "\(.) shell rc backup(s)" else empty end),
        (.unrecognisedProfiles | length | if . > 0 then "\(.) unrecognised /etc profile(s)" else empty end),
        (.staleEtcLinks | length | if . > 0 then "\(.) stale /etc link(s)" else empty end),
        (.brokenTrustAnchors | length | if . > 0 then "\(.) unusable TLS trust anchor(s)" else empty end),
        (if .staleFstabEntry then "an fstab entry naming a volume that is gone" else empty end)
      ] | join(", ")' <<<"$actual_json") from an earlier Nix installation"
    remediation="see what would change, then repair: $HOME/nix-dotfiles/bootstrap/install.sh plan --config $host, then the same with apply"
  fi
  system_check_add bootstrap-residue bootstrap true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$actual_json"
}

# macOS lists every job Nix installs as "sh", because each one starts through
# /bin/sh to wait for the store volume. One is easily switched off there by
# mistake, and nothing says so until what it does is missed. launchd knows the
# jobs by name, and does not load one that macOS blocks.
probe_background_jobs() { # platform
  local jobs status code summary remediation blocked
  local expected_json='{"state":"loaded"}'
  if [[ "$1" != darwin ]]; then
    system_check_add background-jobs nix-darwin false not-applicable platform-not-darwin \
      "launchd is not part of the Linux ownership boundary" "" "$expected_json" '{"jobs":null}'
    return
  fi
  if has_system_fixture; then
    jobs="$(jq -c '.backgroundJobs // []' <<<"$system_fixture")"
  else
    local link gcroot file label domain state
    link="$(current_system_link)"
    gcroot="$(home_manager_gcroot "")"
    jobs="$(
      for file in "$link"/Library/LaunchDaemons/*.plist "$link"/user/Library/LaunchAgents/*.plist \
        "$gcroot"/LaunchAgents/*.plist; do
        [[ -e "$file" ]] || continue
        label="${file##*/}"
        label="${label%.plist}"
        state=missing
        for domain in system "gui/$UID" "user/$UID"; do
          launchctl print "$domain/$label" >/dev/null 2>&1 || continue
          state=loaded
          break
        done
        jq -nc --arg label "$label" --arg state "$state" '{label:$label,state:$state}'
      done | jq -sc 'sort_by(.label)'
    )"
  fi
  blocked="$(jq -r 'map(select(.state != "loaded").label) | join(", ")' <<<"$jobs")"
  if [[ "$jobs" == '[]' ]]; then
    status=incomplete
    code="background-jobs-unknown"
    summary="the running generation names no background jobs"
    remediation="run atyrode apply, then rerun this check"
  elif [[ -z "$blocked" ]]; then
    status=ok
    code=""
    summary="macOS runs all $(jq length <<<"$jobs") background jobs of this machine"
    remediation=""
  else
    status=incomplete
    code="background-jobs-missing"
    remediation='turn on every "sh" in System Settings > General > Login Items & Extensions > Allow in the Background, then restart the Mac'
    summary="macOS does not run $blocked; $remediation"
  fi
  system_check_add background-jobs nix-darwin true "$status" "$code" "$summary" "$remediation" \
    "$expected_json" "$(jq -nc --argjson jobs "$jobs" '{jobs:$jobs}')"
}

doctor_system() {
  local requested="" json=0 host data platform user system capabilities ok result

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json)
        json=1
        shift
        ;;
      --*) die "$EX_USAGE" "unknown doctor system option: $1" ;;
      *)
        [[ -z "$requested" ]] || die "$EX_USAGE" "doctor system accepts at most one host"
        requested="$1"
        shift
        ;;
    esac
  done
  host="$(resolve_host "$requested")"
  doctor_host "$host" 1 >/dev/null || return $?
  data="$(host_json "$host")"
  platform="$(jq -r '.platform' <<<"$data")"
  user="$(jq -r '.username' <<<"$data")"
  system="$(jq -r '.system' <<<"$data")"
  capabilities="$(jq -c '.capabilities' <<<"$data")"
  system_fixture="$(load_system_fixture)"
  system_checks='[]'

  jq -e '.schemaVersion == 1' "$system_policy" >/dev/null ||
    die "$EX_SOFTWARE" "unsupported system policy schema"
  probe_login_shell "$data" "$platform" "$user"
  probe_nix_daemon "$data" "$platform"
  probe_nix_policy "$data" "$platform"
  probe_container_engine "$data" "$platform" "$user"
  probe_antivirus "$data"
  probe_device_permissions "$data" "$platform" "$user"
  probe_homebrew_drift "$platform"
  probe_bootstrap_residue "$platform" "$host"
  probe_background_jobs "$platform"
  jq -e --argjson expected "$(jq -c '.checkOrder' "$system_policy")" \
    'map(.id) == $expected' <<<"$system_checks" >/dev/null ||
    die "$EX_SOFTWARE" "system diagnostics do not match the policy order"

  ok=false
  jq -e 'all(.[]; .status != "incomplete")' <<<"$system_checks" >/dev/null && ok=true
  result="$(jq -nc --argjson ok "$ok" --arg host "$host" --arg system "$system" \
    --arg platform "$platform" --argjson capabilities "$capabilities" \
    --argjson checks "$system_checks" \
    '{schemaVersion:1,command:"doctor system",ok:$ok,host:$host,system:$system,
      platform:$platform,capabilities:$capabilities,checks:$checks,mutationBoundary:"read-only probes"}')"
  if [[ "$json" == 1 ]]; then
    printf '%s\n' "$result"
  else
    jq -r '.checks[] | "\(.id): \(.status) — \(.summary)",
      (select(.id == "background-jobs") | .actual.jobs // [] | .[] | "  \(.label): \(.state)")' <<<"$result"
    jq -r '"status: \(if .ok then "ready" else "incomplete" end)"' <<<"$result"
  fi
  [[ "$ok" == true ]] || return "$EX_UNAVAILABLE"
}

# The Git identity is a clan var placed by activation, so this probe never
# offers a ceremony: a portable profile cannot have one, a clan machine either
# has the placed key or is owed a generation on an operator device. No vault,
# no agent, no network: the key file is the whole answer.
probe_git_identity() {
  local host signing_config signing_path

  host="$(resolve_host)"
  if [[ "$(jq -r '.identityMode // "fixed"' <<<"$(host_json "$host")")" == runtime ]]; then
    provisioning_check_add git-identity not-applicable portable-profile \
      "portable profiles are not fleet members and sign nothing" ""
    return 0
  fi
  signing_config="$(git config --global --get user.signingKey 2>/dev/null || true)"
  if [[ -z "$signing_config" ]]; then
    provisioning_check_add git-identity degraded not-configured \
      "this configuration names no signing key; apply the current generation" "atyrode apply"
    return 0
  fi
  signing_path="$(expand_home_path "$signing_config")"
  if [[ ! -r "$signing_path" ]]; then
    provisioning_check_add git-identity degraded not-placed \
      "the signing key is not placed at $signing_path; on an operator device: clan vars generate $host, then atyrode apply" \
      "atyrode apply"
    return 0
  fi
  provisioning_check_add git-identity ok "" \
    "this machine signs and authenticates with the keys activation placed" ""
}

probe_declared_inputs() {
  local host result clan remediation=""
  host="$(resolve_host)"
  if [[ "$(jq -r '.identityMode // "fixed"' <<<"$(host_json "$host")")" == runtime ]]; then
    provisioning_check_add declared-inputs not-applicable portable-profile \
      "portable profiles have no clan generators" ""
    return 0
  fi
  clan="$(clan_program 2>/dev/null)" || clan=clan
  result="$("$lib_dir/../../atyrode-inputs" /etc/atyrode/declared-inputs.json --clan "$clan")" || true
  if ! jq -e '.ready == true' <<<"$result" >/dev/null 2>&1; then
    if jq -e 'any(.findings[]; .code == "generation-required")' <<<"$result" >/dev/null 2>&1; then
      remediation="on an operator device: clan vars generate $host for the named missing or invalidated sources; "
    fi
    if jq -e 'any(.findings[]; .code == "absent" or .code == "placement-required")' <<<"$result" >/dev/null 2>&1; then
      remediation+="atyrode apply restores declared placement and ownership; "
    fi
    if jq -e 'any(.findings[]; .code == "inspection-unavailable" or .code == "permission-unknown")' <<<"$result" >/dev/null 2>&1 ||
      [[ -z "$remediation" ]]; then
      remediation+="restore authorization for metadata inspection and clan vars check $host, then rerun atyrode doctor; uncertainty is not evidence that sources need regeneration"
    fi
    provisioning_check_add declared-inputs degraded input-readiness \
      "$(jq -r '[.findings[] | .subject + ": " + .code + (if .path then " (link/path " + .path + " -> " + .target + ")" else "" end)] | join("; ")' <<<"$result")" \
      "${remediation%; }"
    return 0
  fi
  provisioning_check_add declared-inputs ok "" "declared generator sources and managed links are ready" ""
}

# A success stamp describes an earlier run, not whether the files activation
# placed are still usable. Check the archive's inputs before trusting it.
probe_omp_session_archive() {
  local host data env_file password_file stamp_file last="" last_epoch now
  local push_hint="atyrode archive push"
  local stale_hint="journalctl --user -u omp-session-archive.service"

  host="$(resolve_host)"
  data="$(host_json "$host")"
  if [[ "$(jq -r '.identityMode // "fixed"' <<<"$data")" == runtime ]]; then
    provisioning_check_add omp-session-archive not-applicable portable-profile \
      "a portable profile is not a clan machine, so no archive environment is generated for it" ""
    return 0
  fi
  env_file="${XDG_CONFIG_HOME:-$HOME/.config}/omp-session-archive/restic.env"
  stamp_file="${XDG_STATE_HOME:-$HOME/.local/state}/omp-session-archive/last-success"
  if [[ ! -f "$env_file" || ! -r "$env_file" || ! -s "$env_file" ]]; then
    provisioning_check_add omp-session-archive degraded archive-input-unavailable \
      "required archive file $env_file is missing, empty, or unreadable; an earlier success does not establish readiness" \
      "check the declared omp-session-archive vars on an operator device, then atyrode apply to place them"
    return 0
  fi
  if ! password_file="$(sed -n 's/^RESTIC_PASSWORD_FILE=.\(\/.*\).$/\1/p' "$env_file" 2>/dev/null)" ||
    [[ -z "$password_file" ]]; then
    provisioning_check_add omp-session-archive degraded archive-config-invalid \
      "the archive environment does not name an absolute repository password file" \
      "apply the configuration that generates this archive environment"
    return 0
  fi
  if [[ ! -f "$password_file" || ! -r "$password_file" || ! -s "$password_file" ]]; then
    provisioning_check_add omp-session-archive degraded archive-input-unavailable \
      "the archive repository password file is missing, empty, or unreadable" \
      "check the declared omp-session-archive vars on an operator device, then atyrode apply to place them"
    return 0
  fi
  if [[ "$(jq -r '.platform' <<<"$data")" == darwin ]]; then
    stale_hint="$push_hint"
  fi
  [[ ! -f "$stamp_file" ]] || read -r last <"$stamp_file" || true
  if [[ -z "$last" ]]; then
    provisioning_check_add omp-session-archive degraded never-succeeded \
      "the session archive is configured here but has never succeeded" \
      "$push_hint"
    return 0
  fi
  if ! last_epoch="$(date -u -d "$last" +%s 2>/dev/null)"; then
    provisioning_check_add omp-session-archive degraded archive-timestamp-invalid \
      "the last successful session archive timestamp could not be parsed: $last" "$stale_hint"
    return 0
  fi
  now="$(date -u +%s)"
  if ((now - last_epoch > 48 * 3600)); then
    provisioning_check_add omp-session-archive degraded archive-stale \
      "the last successful session archive was $last" "$stale_hint"
    return 0
  fi
  provisioning_check_add omp-session-archive ok "" "session history archived successfully at $last" ""
}

# The broker's bearer token is a shared clan var placed by activation, so this
# probe offers no ceremony either: the mode and the broker host are Nix facts
# read from fleet/auth-broker.json, and the only question on the machine is
# whether the token has been placed behind the link OMP reads.
probe_omp_auth_broker() {
  local host mode broker_host

  host="$(resolve_host)"
  mode="$(auth_broker_mode "$host")"
  broker_host="$(auth_broker_host)"
  if [[ "$mode" == none ]]; then
    provisioning_check_add omp-auth-broker not-applicable portable-profile \
      "a portable profile is not a clan machine, so it holds no broker token" ""
    return 0
  fi
  if ! auth_broker_token_placed; then
    provisioning_check_add omp-auth-broker degraded not-generated \
      "$mode mode, broker host $broker_host: no bearer token at $(auth_broker_token_file), so this machine cannot $([[ "$mode" == serve ]] && printf 'serve' || printf 'authenticate to') the broker until activation places it" \
      "clan vars generate $host (on an operator device), then atyrode apply"
    return 0
  fi
  provisioning_check_add omp-auth-broker ok "" \
    "$mode mode, broker host $broker_host: bearer token placed" ""
}

# Applicability and provisioned-ness both come from the runtime's own status,
# never re-derived here: the WSL and CUDA predicate belongs to the capability
# that needs it, and a second copy would be a second answer.
probe_local_qwen() {
  local status

  if ! status="$("$atyrode_runtime" status local-qwen --json 2>/dev/null)"; then
    provisioning_check_add local-qwen not-applicable capability-not-selected \
      "the local-qwen runtime is not available on this machine" ""
    return 0
  fi
  if [[ "$(jq -r '.applicable' <<<"$status")" != true ]]; then
    provisioning_check_add local-qwen not-applicable capability-not-selected \
      "$(jq -r '.reason' <<<"$status")" ""
  elif [[ "$(jq -r '.provisioned' <<<"$status")" == true ]]; then
    provisioning_check_add local-qwen ok "" \
      "local-qwen is provisioned at $(jq -r '.dataDir' <<<"$status")" ""
  else
    provisioning_unconfigured local-qwen \
      "this machine can host the model runtime but has not fetched it"
  fi
}

# These local observations are not apply's provisioning work: activation owns
# the service and secret placement; a stopped daemon or an unprivileged probe
# must not turn that activation into an outstanding ceremony.
osquery_daemon_state() { # activation
  local manager output status=0 state
  case "$1" in
    nixos | nixos-wsl)
      if manager="$(optional_host_command ATYRODE_SYSTEMCTL systemctl)"; then
        output="$(LC_ALL=C "$manager" show --property=LoadState,ActiveState -- osqueryd.service 2>/dev/null)" || status=$?
        if grep -qx 'LoadState=not-found' <<<"$output"; then
          printf 'missing\n'
          return
        fi
        if [[ "$status" == 0 ]]; then
          state="$(sed -n 's/^ActiveState=//p' <<<"$output")"
          case "$state" in
            active)
              printf 'running\n'
              return
              ;;
            inactive | failed | activating | deactivating | maintenance)
              printf 'not-active\n'
              return
              ;;
          esac
        fi
      fi
      ;;
    nix-darwin)
      if manager="$(optional_host_command ATYRODE_LAUNCHCTL /bin/launchctl)"; then
        if output="$(LC_ALL=C "$manager" print system/org.nixos.osqueryd 2>&1)"; then
          state="$(awk '/^[[:space:]]+state = / { sub(/^[[:space:]]+state = /, ""); print; exit }' <<<"$output")"
          case "$state" in
            running)
              printf 'running\n'
              return
              ;;
            ?*)
              printf 'not-active\n'
              return
              ;;
          esac
        elif [[ "$output" == *'Could not find service "org.nixos.osqueryd"'* ]]; then
          printf 'missing\n'
          return
        fi
      fi
      ;;
  esac
  printf 'unknown\n'
}

osquery_enrollment_secret_state() { # path
  local info
  # GNU stat is in the CLI closure on both platforms. Follow the activation
  # symlinks and inspect metadata only, with no sudo and no secret file open.
  if info="$(LC_ALL=C stat -L -c '%F' -- "$1" 2>&1)"; then
    case "$info" in
      'regular file' | 'regular empty file') printf 'present\n' ;;
      *) printf 'not-a-file\n' ;;
    esac
  else
    case "$info" in
      *': No such file or directory') printf 'missing\n' ;;
      *': Permission denied' | *': Operation not permitted') printf 'permission-unknown\n' ;;
      *) printf 'unknown\n' ;;
    esac
  fi
}

doctor_osquery_surface() {
  local host data activation unit secret_path daemon="" secret="" status code summary detail remediation=""
  host="$(resolve_host)"
  data="$(host_json "$host")"
  activation="$(jq -r '.activation' <<<"$data")"
  if [[ "$(jq -r '.identityMode // "fixed"' <<<"$data")" == runtime ]]; then
    status=not-applicable code=portable-profile
    summary="portable profiles are not enrolled in Fleet"
  elif [[ "$activation" != nixos && "$activation" != nixos-wsl && "$activation" != nix-darwin ]]; then
    status=not-applicable code=unsupported-target
    summary="this target has no managed UNIX osquery service"
  else
    unit=osqueryd.service
    [[ "$activation" != nix-darwin ]] || unit=system/org.nixos.osqueryd
    # A CI host (fleet/ci-hosts.nix) enrolls with its own fleet-osquery-<host>
    # credential declared in vars/, rather than the shared secret.
    secret_path=/run/secrets/vars/fleet-osquery/enroll-secret
    if jq -e --arg var "fleet-osquery-$host/enroll-secret" 'index($var) != null' "$clan_var_names" >/dev/null; then
      secret_path="/run/secrets/vars/fleet-osquery-$host/enroll-secret"
    fi
    daemon="$(osquery_daemon_state "$activation")"
    secret="$(osquery_enrollment_secret_state "$(machine_key_system_root)$secret_path")"
    case "$daemon" in
      running) summary="$unit is running" ;;
      not-active) summary="$unit is not active" ;;
      missing) summary="$unit is missing (not active)" ;;
      unknown) summary="$unit state is unknown (service manager inspection unavailable)" ;;
    esac
    case "$secret" in
      present) detail="present" ;;
      missing) detail="missing" ;;
      not-a-file) detail="not a regular file" ;;
      permission-unknown) detail="unknown (permission denied)" ;;
      unknown) detail="unknown (metadata inspection unavailable)" ;;
    esac
    summary+="; Fleet enrollment secret at $secret_path: $detail"
    if [[ "$daemon" == running && "$secret" == present ]]; then
      status=ok code=""
    else
      status=degraded code=local-health-degraded
      case "$secret" in
        missing | not-a-file) remediation="atyrode apply places the encrypted $(basename "$(dirname "$secret_path")") var; if it stays missing, check it with clan vars check <host>" ;;
        permission-unknown) remediation="inspect $secret_path with sudo; it must be a root-only regular file" ;;
        *)
          if [[ "$activation" == nix-darwin ]]; then
            remediation="sudo launchctl print system/org.nixos.osqueryd, then apply again"
          else
            remediation="journalctl -u osqueryd.service, then atyrode apply"
          fi
          ;;
      esac
    fi
  fi
  jq -nc --arg status "$status" --arg code "$code" --arg summary "$summary" \
    --arg daemon "$daemon" --arg secret "$secret" --arg remediation "$remediation" \
    '{id:"fleet-osquery",label:"Fleet osquery",command:"",implies:"",declinable:false,
      status:$status,code:(if $code == "" then null else $code end),summary:$summary,remediation:(if $remediation == "" then null else $remediation end),
      daemon:(if $daemon == "" then null else $daemon end),
      enrollmentSecret:(if $secret == "" then null else $secret end)}'
}

# The agent resource guard (user-level earlyoom, #955) ends a process each
# time it succeeds, and every stop is a type-check, build or test someone must
# notice and rerun; tools report it misleadingly (`nix build` prints "error:
# interrupted by the user"). A guard that acts is a symptom of memory pressure,
# so the count over the last day is the observable. The threshold sits above
# an isolated incident (a burst of retries after one heavy step is a handful of
# stops) and far below the attempts the unguarded condition produced (480 and
# 1,877 a day on dev-01), so a healthy machine reports ok and a recurring one
# does not. The guard is a host-wide system service on dev-01 and a
# per-user service elsewhere; each logs to its own journal. earlyoom logs "sending SIG..." before it calls kill(), so that line
# counts attempts, including kills the kernel refused (another user's process,
# "kill failed: Operation not permitted") that freed nothing. A stop is the
# "process N exited after" line, written only once the victim is gone; failed
# kills are counted apart. Read-only: the user journal and /proc/meminfo.
memory_guard_stop_threshold=10

memory_guard_swap() { # prints "<SwapTotal kiB> <SwapFree kiB>"
  local meminfo=/proc/meminfo
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_MEMINFO:-}" ]]; then
    meminfo="$_ATYRODE_TEST_MEMINFO"
  fi
  awk '/^SwapTotal:/ { total = $2 } /^SwapFree:/ { free = $2 }
    END { if (total == "" || free == "") exit 1; print total, free }' "$meminfo" 2>/dev/null
}

# Which guard this machine runs: the host-wide system service (earlyoom.service,
# dev-01) or the per-user one (atyrode-earlyoom.service). The system service
# wins when both exist; neither is reported as absent.
memory_guard_scope() { # prints system, user or nothing
  local manager state unit_file
  if manager="$(optional_host_command ATYRODE_SYSTEMCTL systemctl)"; then
    state="$(LC_ALL=C "$manager" show --property=LoadState -- earlyoom.service 2>/dev/null || true)"
    if grep -qx 'LoadState=loaded' <<<"$state"; then
      printf 'system\n'
      return
    fi
  fi
  unit_file="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/atyrode-earlyoom.service"
  if [[ -e "$unit_file" ]]; then
    printf 'user\n'
  fi
}

memory_guard_stops() { # scope; prints "<stops> <failed kills>" for the last 24 hours
  local scope="$1" journalctl output
  local -a selector=(-u earlyoom.service)
  [[ "$scope" != user ]] || selector=(--user -u atyrode-earlyoom.service)
  journalctl="$(optional_host_command ATYRODE_JOURNALCTL journalctl)" || return 1
  output="$(LC_ALL=C "$journalctl" "${selector[@]}" \
    --since '24 hours ago' -o cat --no-pager 2>&1)" || return 1
  # An unreadable journal still exits 0 with a notice and no entries; zero
  # would then be a false "ok". A user outside the groups that may read the
  # system journal still opens their own journal file, so journalctl prints a
  # different hint ("You are currently not seeing messages from ...") instead.
  [[ "$output" != *'No journal files were opened'* ]] || return 1
  [[ "$output" != *'You are currently not seeing messages'* ]] || return 1
  printf '%s %s\n' \
    "$(grep -Ec '^process [0-9]+ exited after ' <<<"$output" || true)" \
    "$(grep -Ec '^kill failed: ' <<<"$output" || true)"
}

doctor_memory_guard_surface() {
  local scope unit_name journal_kind stops="" failed="" counts="" swap="" swap_total swap_free swap_text status code summary remediation=""

  scope="$(memory_guard_scope)"
  if [[ -z "$scope" ]]; then
    status=not-applicable code=guard-not-installed
    summary="this machine runs no agent resource guard (earlyoom.service or atyrode-earlyoom user service)"
  else
    unit_name="journalctl -u earlyoom.service"
    journal_kind=system
    if [[ "$scope" == user ]]; then
      unit_name="journalctl --user -u atyrode-earlyoom.service"
      journal_kind=user
    fi
    if counts="$(memory_guard_stops "$scope")"; then
      read -r stops failed <<<"$counts"
    fi
    swap="$(memory_guard_swap)" || swap=""
    if [[ -z "$swap" ]]; then
      swap_text="swap unknown"
    else
      read -r swap_total swap_free <<<"$swap"
      if ((swap_total == 0)); then
        swap_text="no swap"
      else
        swap_text="$(awk -v t="$swap_total" -v f="$swap_free" \
          'BEGIN { printf "swap %.1f GiB, %d%% used", t / 1048576, (t - f) * 100 / t }')"
      fi
    fi
    if [[ -z "$stops" ]]; then
      status=degraded code=journal-unavailable
      summary="the guard's stops in the last 24 hours could not be counted ($journal_kind journal unreadable); $swap_text"
      remediation="$unit_name --since '24 hours ago'"
    elif ((stops > memory_guard_stop_threshold)); then
      status=degraded code=guard-stopping-work
      summary="the guard ended $stops processes in the last 24 hours (more than $memory_guard_stop_threshold); $failed kill attempts failed; $swap_text"
      remediation="$unit_name; free -m; cat /proc/pressure/memory; see docs/hosts.md#memory-pressure-on-dev-01"
      [[ "$swap_text" != 'no swap' ]] ||
        remediation+="; this host has no swap, so the guard acts on the memory floor alone"
    else
      status=ok code=""
      summary="the guard ended $stops processes in the last 24 hours (threshold $memory_guard_stop_threshold); $failed kill attempts failed; $swap_text"
    fi
  fi
  jq -nc --arg status "$status" --arg code "$code" --arg summary "$summary" \
    --arg scope "$scope" --arg stops "$stops" --arg failed "$failed" --arg swap "$swap" --arg remediation "$remediation" \
    --argjson threshold "$memory_guard_stop_threshold" \
    '{id:"memory-guard",label:"Agent resource guard",command:"",implies:"",declinable:false,
      status:$status,code:(if $code == "" then null else $code end),summary:$summary,
      remediation:(if $remediation == "" then null else $remediation end),
      stopsLast24Hours:(if $stops == "" then null else ($stops | tonumber) end),
      failedKillsLast24Hours:(if $failed == "" then null else ($failed | tonumber) end),
      scope:(if $scope == "" then null else $scope end),
      stopThreshold:$threshold,
      swapKiB:(if $swap == "" then null else ($swap | split(" ") | {total: (.[0] | tonumber), free: (.[1] | tonumber)}) end)}'
}

doctor_nixpkgs_surface() {
  local drift summary portable
  drift="$(nixpkgs_drift_document)"
  summary="$(nixpkgs_drift_summary "$drift")"
  portable="$(host_json "$(resolve_host)" | jq -c '(.identityMode // "fixed") == "runtime"')"
  jq -c --arg summary "$summary" --argjson portable "$portable" '
    . + {id:"nixpkgs-drift",label:"Nixpkgs drift",command:"",implies:"",declinable:false,
         status:"ok",code:null,summary:$summary,remediation:null}
    | if .running == null then
        if $portable then .status = "not-applicable" | .code = "portable-profile"
        else .status = "degraded" | .code = "running-input-unknown"
          | .remediation = "run atyrode apply to place the generation record, then rerun atyrode doctor" end
      elif .main == null then
        .status = "degraded" | .code = "main-input-unknown"
        | .remediation = "check GitHub is reachable, then rerun; or compare the two flake.lock files before treating a change as small (docs/hosts.md#upgrade-first)"
      elif .ageGapDays > .warningThresholdDays then
        .status = "degraded" | .code = "behind"
        | .summary += " (more than \(.warningThresholdDays) days behind main)"
        | .remediation = "preview and schedule the nixpkgs upgrade separately before targeted changes; see docs/hosts.md#upgrade-first"
      else . end
  ' <<<"$drift"
}

# Never fails: an unconfigured optional surface is a to-do, not a fault, and a
# diagnostic that exits non-zero for one would make "this machine is fine"
# unsayable on any machine that declined something.
doctor_provisioning() {
  local json=0 result osquery memory_guard nixpkgs

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json)
        json=1
        shift
        ;;
      *) die "$EX_USAGE" "unknown doctor provisioning option: $1" ;;
    esac
  done
  collect_provisioning_checks
  osquery="$(doctor_osquery_surface)"
  memory_guard="$(doctor_memory_guard_surface)"
  nixpkgs="$(doctor_nixpkgs_surface)"
  result="$(jq -nc --argjson surfaces "$provisioning_checks" \
    --argjson osquery "$osquery" --argjson memory_guard "$memory_guard" \
    --argjson nixpkgs "$nixpkgs" \
    '{schemaVersion:1,command:"doctor provisioning",
      pending:([$surfaces[]|select(.status=="incomplete")]|length),
      surfaces:($surfaces + [$osquery, $memory_guard, $nixpkgs]),mutationBoundary:"read-only probes"}')"
  if [[ "$json" == 1 ]]; then
    printf '%s\n' "$result"
  else
    jq -r '.surfaces[] | "\(.id): \(.status) — \(.summary)"' <<<"$result"
    jq -r '.surfaces[] | select(.remediation) | "  \(.id): \(.remediation)"' <<<"$result"
  fi
}

# One family's JSON for the aggregate. Findings are exit 69, and a host identity
# mismatch exit 65, each with complete output, and are kept; only a family that could not report at all becomes
# null, so the aggregate stays valid JSON and `ok` still reads false.
doctor_family_json() { # function argv...
  local out status=0
  out="$("$@")" || status=$?
  if [[ -n "$out" && ("$status" == 0 || "$status" == "$EX_UNAVAILABLE" || "$status" == "$EX_DATAERR") ]]; then
    printf '%s' "$out"
  else
    printf 'null'
  fi
}

# The most severe of two exit statuses. 69 means findings with complete output;
# any other failure (an identity mismatch, an unusable family) outranks it, so a
# wrong-identity machine is never reported as merely incomplete.
doctor_worse_status() { # current new
  if (($2 == 0)); then
    printf '%s' "$1"
  elif (($1 == 0 || $1 == EX_UNAVAILABLE)); then
    printf '%s' "$2"
  else
    printf '%s' "$1"
  fi
}

# The question an operator has is "what is missing on this machine", and until
# now answering it meant knowing which four families to run and in which order.
# The aggregate runs them all and keeps each one's own verdict: a required
# family that fails makes the whole run fail, while an unconfigured optional
# surface is reported and changes nothing -- otherwise every machine that
# declined a 40 GB model would report itself broken forever.
doctor_all() {
  local requested="" json=0 status=0 section

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json)
        json=1
        shift
        ;;
      --*) die "$EX_USAGE" "unknown doctor option: $1" ;;
      *)
        [[ -z "$requested" ]] || die "$EX_USAGE" "doctor accepts at most one host"
        requested="$1"
        shift
        ;;
    esac
  done

  if [[ "$json" == 1 ]]; then
    # A family exits 69 when it has findings and its JSON is complete; that is
    # the common case on a real machine, not an error. Appending `null` to
    # output that was already printed produced `{...}null`, which is what made
    # `doctor --json` -- and everything that reads it -- fail on every host
    # with a single finding while passing on the pristine fixtures.
    local combined
    combined="$(jq -nc \
      --argjson host "$(doctor_family_json doctor_host "$requested" 1)" \
      --argjson system "$(doctor_family_json doctor_system "$requested" --json)" \
      --argjson git "$(doctor_family_json doctor_git --json)" \
      --argjson tools "$(doctor_family_json doctor_tools --json)" \
      --argjson provisioning "$(doctor_family_json doctor_provisioning --json)" \
      '{schemaVersion:1,command:"doctor",
        ok:(([$host,$system,$git]|all(. != null and (.ok != false)))
          and ($tools != null and ($tools|all(.[]; (.expected|not) or .status == "ok")))),
        host:$host,system:$system,git:$git,tools:$tools,
        provisioning:$provisioning}')"
    printf '%s\n' "$combined"
    # The report is the same document either way; the exit status carries the
    # verdict, ranked as in text mode: identity mismatch 65, a family that could
    # not report 70, any other incompleteness 69.
    jq -e '.ok' <<<"$combined" >/dev/null && return 0
    jq -e '.host != null and .host.ok' <<<"$combined" >/dev/null || return "$EX_DATAERR"
    jq -e '[.system,.git,.tools,.provisioning]|all(. != null)' <<<"$combined" >/dev/null || return "$EX_SOFTWARE"
    return "$EX_UNAVAILABLE"
  fi

  local rc
  for section in host system git tools provisioning; do
    printf '\n%s\n' "$section"
    rc=0
    case "$section" in
      host) doctor_host "$requested" 0 || rc=$? ;;
      system) doctor_system "$requested" || rc=$? ;;
      git) doctor_git || rc=$? ;;
      tools) doctor_tools || rc=$? ;;
      provisioning) doctor_provisioning ;;
    esac
    status="$(doctor_worse_status "$status" "$rc")"
  done
  return "$status"
}
