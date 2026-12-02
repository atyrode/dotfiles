# shellcheck shell=bash
: "${state:?}" "${shared:?}" "${store:?}" "${logs:?}" "${registries[0]:?}" "${digests[0]:?}" "${verifier:?}" "${scanner:?}"
: "${address:?}" "${private_port:?}" "${fetch_uid:?}"
[[ $EUID == 0 && $# == 1 ]]
umask 077
warm=$store/warm
isolated=$store/.held-fixture-warm
certs=/etc/containers/certs.d
token=$state/token
parked_token=$state/token.withheld

# Activate the VM's real generation as at boot, not as an operator apply:
# a switch/test would enqueue the independent post-apply attestation. Only
# compile-time pins and the fixture var path differ between these systems.
boot_config() {
  env -u NIXOS_ACTION "$1/activate"
  systemctl daemon-reload
  [[ $(readlink -f /run/current-system) == "$(readlink -f "$1")" ]]
}
require_fixture() {
  [[ -f $state/base ]]
  if [[ -f $token ]]; then
    [[ ! -e $parked_token ]]
  else
    [[ -f $parked_token ]]
  fi
  [[ $(readlink -f /run/current-system) == "$(readlink -f "$(<"$state/base")/specialisation/held-warm")" ]]
  mountpoint -q "$warm"
  [[ $(stat -c '%d:%i' "$warm") == "$(stat -c '%d:%i' "$isolated")" ]]
}
# Passive counters *after* the production bandwidth hooks. Count the private
# fixture only, on eth0, with the production pool mark; no packet verdicts,
# mark writes or changes to the production table. Reset for each cold fetch.
observe_wire() {
  nft -f - <<EOF
add table inet held_warm_wire
delete table inet held_warm_wire
add table inet held_warm_wire
add counter inet held_warm_wire fetch_tx
add counter inet held_warm_wire private_rx
add chain inet held_warm_wire output { type filter hook output priority filter + 1; }
add chain inet held_warm_wire input { type filter hook input priority filter + 1; }
add rule inet held_warm_wire output oifname "eth0" meta skuid $fetch_uid ip daddr $address tcp dport $private_port ct mark and 0x00100000 == 0x00100000 counter name fetch_tx
add rule inet held_warm_wire input iifname "eth0" ip saddr $address tcp sport $private_port ct mark and 0x00100000 == 0x00100000 counter name private_rx
EOF
}
require_clean() {
  local pattern=$1 code=0
  shift
  python3 "$scanner" "$pattern" "$@" || code=$?
  if [[ $code != 3 ]]; then
    echo 'Credential leak or incomplete scan' >&2
    return 1
  fi
  local -a codes
  if journalctl -b --no-pager -o export | grep -aFf "$pattern" >/dev/null; then
    echo 'Credential leak in journal' >&2
    return 1
  else
    codes=("${PIPESTATUS[@]}")
    [[ ${codes[0]} == 0 && ${codes[1]} == 1 ]]
  fi
}

case $1 in
  setup)
    [[ $(ci-burst status 2>/dev/null) == 'WSL burst off: 0 active slots'* ]]
    [[ -s $shared/ca.crt && ! -e $shared/verifier ]]
    [[ ! -e $state && ! -e $isolated ]]
    if mountpoint -q "$warm"; then exit 1; fi
    for host in "${registries[@]}"; do
      [[ ! -e $certs/$host ]]
    done
    if nft list table inet held_warm_wire >/dev/null 2>&1; then exit 1; fi
    mkdir -m 0700 "$state"
    readlink -f /run/current-system >"$state/base"
    protect_journal
    mkdir -m 0700 "$isolated"
    if [[ ! -d $warm ]]; then
      mkdir -m 0700 "$warm"
      touch "$state/new-warm"
    fi
    mount --bind "$isolated" "$warm"
    # Never deploy or copy a fleet credential. Only the synthetic token's
    # SHA-256 verifier leaves this VM; even its Basic encoding stays private.
    openssl rand -hex 32 | tr -d '\n' >"$token"
    chmod 0400 "$token"
    sha256sum <"$token" | cut -d' ' -f1 >"$shared/verifier.next"
    mv -T "$shared/verifier.next" "$shared/verifier"
    boot_config "$(<"$state/base")/specialisation/held-warm"
    for host in "${registries[@]}"; do
      install -d -m 0755 "$certs/$host"
      install -m 0444 "$shared/ca.crt" "$certs/$host/ca.crt"
    done
    require_fixture
    [[ -z $(find "$warm" -mindepth 1 -print -quit) ]]
    observe_wire
    ;;
  remove-token)
    require_fixture
    [[ -f $token && ! -e $parked_token ]]
    mv -T -- "$token" "$parked_token"
    ;;
  restore-token)
    require_fixture
    [[ -f $parked_token && ! -e $token ]]
    mv -T -- "$parked_token" "$token"
    ;;
  cold)
    require_fixture
    find "$warm" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    observe_wire
    ;;
  verify)
    require_fixture
    for digest in "${digests[@]}"; do
      python3 "$verifier" verify "$warm/${digest#sha256:}" "$digest" >/dev/null
    done
    nft -j list counter inet held_warm_wire fetch_tx |
      jq -e 'any(.nftables[].counter; .packets > 0)' >/dev/null
    nft -j list counter inet held_warm_wire private_rx |
      jq -e 'any(.nftables[].counter; .bytes >= 2097152)' >/dev/null
    ;;
  leaks)
    require_fixture
    # Inspect the actual console captures, fetch staging area, published
    # archives, and decoded journal. Pattern files are root-only on tmpfs;
    # neither grep nor the file scanner prints a matching line or filename.
    roots=("$logs" "$warm" /var/lib/myparcelle-ci-wsl-fetch /home/alex /root)
    auth=/run/myparcelle-ci-wsl-fetch-auth
    if [[ -d $auth ]]; then
      [[ -z $(find "$auth" -type f -print -quit) ]]
      roots+=("$auth")
    fi
    source_token=$token
    if [[ ! -f $source_token ]]; then source_token=$parked_token; fi
    pattern=$(mktemp "$state/encoded.XXXXXX")
    trap 'rm -f -- "$pattern"' EXIT
    {
      printf token:
      cat "$source_token"
    } | base64 -w0 >"$pattern"
    require_clean "$source_token" "${roots[@]}"
    require_clean "$pattern" "${roots[@]}"
    ;;
  cleanup)
    # Also unwind a partial setup. The preflight rejects existing fixture
    # paths, and an unrelated generation or warm mount must never be unwound.
    [[ -f $state/base ]] || exit 0
    base=$(<"$state/base")
    current=$(readlink -f /run/current-system)
    [[ $current == "$base" || $current == "$(readlink -f "$base/specialisation/held-warm")" ]]
    rm -f -- "$shared/verifier" "$shared/verifier.next" "$token" "$parked_token"
    if nft list table inet held_warm_wire >/dev/null 2>&1; then nft delete table inet held_warm_wire; fi
    for host in "${registries[@]}"; do
      [[ -d $certs/$host ]] || continue
      rm -f -- "$certs/$host/ca.crt"
      rmdir "$certs/$host"
    done
    if mountpoint -q "$warm"; then
      [[ $(stat -c '%d:%i' "$warm") == "$(stat -c '%d:%i' "$isolated")" ]]
      umount "$warm"
    fi
    rm -rf -- "$isolated"
    if [[ -e $state/new-warm ]]; then rmdir "$warm"; fi
    if [[ $current != "$base" ]]; then boot_config "$base"; fi
    restore_journal
    rm -rf -- "$state"
    ;;
  *) exit 64 ;;
esac
