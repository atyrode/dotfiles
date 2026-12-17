# shellcheck shell=bash
# The drain through dev-01's registrar (./myparcelle-ci-registrar.nix) instead of the host's own GitHub
# token. ./myparcelle-ci-drain.nix splices this between the functions of ./myparcelle-ci-drain.bash and
# its dispatch when the host's registrar is on; the host's token does not exist then, and the script's
# variables are `registrar` (the command that speaks the verbs) and `token_file`, here the registrar's SSH
# key (the existing gate and its messages name it). Nothing of ./myparcelle-ci-drain.bash is edited, so
# a host without the registrar runs the script it always did.
#
#   github GET ID     `list` (the caller's runners in the group), the runner's entry picked out: 200,
#                     or 404 when the registrar does not list it. runner_busy reads `busy` from it.
#   github DELETE ID  `delete ID`: its answer is the HTTP status; 000 when there is none.
#   on                first asks the registrar for `list`: unreachable exits 75 ("registrar unreachable",
#                     as the PC's attestation does) before any change, and any other refusal exits 2.
#
# shellcheck disable=SC2154

# `code` and `body` are the base functions' results: read by the callers in ./myparcelle-ci-drain.bash.
# shellcheck disable=SC2034
github() {
  local out
  code=000
  body=''
  case $1 in
    GET)
      out=$("$registrar" list) || return 0
      jq -e '.runners | type == "array"' <<<"$out" >/dev/null 2>&1 || return 0
      body=$(jq -c --argjson id "$2" '.runners | map(select(.id == $id)) | first // empty' <<<"$out")
      if [[ -n $body ]]; then code=200; else code=404; fi
      ;;
    DELETE)
      out=$("$registrar" delete "$2") || return 0
      out=${out//[$' \t\r\n']/}
      [[ $out =~ ^[0-9]{3}$ ]] && code=$out
      ;;
  esac
  return 0
}

# The registrar's answer to `on` is the first request: nothing is changed, not even the flag, unless it is
# reachable and answers.
eval "registered_$(declare -f cmd_on)"
cmd_on() {
  local rc=0
  token_readable || die "$token_file is not readable: cannot remove registrations; nothing changed"
  "$registrar" list >/dev/null || rc=$?
  case $rc in
    0) ;;
    75 | 124)
      warn "registrar unreachable: cannot remove registrations; nothing changed"
      exit 75
      ;;
    *) die "the registrar refused the request (exit $rc): cannot remove registrations; nothing changed" ;;
  esac
  registered_cmd_on
}
