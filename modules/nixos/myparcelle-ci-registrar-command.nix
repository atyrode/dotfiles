# The command that speaks the registrar's verbs for a CI host (./myparcelle-ci-registrar.nix says what it is
# for and gives it the host's key, its pinned known-hosts file and dev-01's name). A function so the check can
# run it with a fake `ssh` and see how each way of failing is told to the caller.
#
# Exit status:
#   0    the verb's answer is on stdout
#   75   no command reached the forced command: the connection could not be made (refused, timed out, no route,
#        no name) or was dropped before authentication (banner timeout, key exchange), or curl exit 7, the forced
#        command could not connect to dev-01's broker socket. No request was made: a caller may retry at once, and
#        a mint has nothing to clean up.
#   124  the answer is not known, and a request may have been made: the bound passed, ssh lost the connection once
#        the command was dispatched ("Read from remote host", "client_loop", a broken pipe, "Connection to <host>
#        closed"), or the broker was reached and did not answer whole (curl 28, 52, 55, 56).
#   255  ssh refused: the host key, the key or the account (loud: a misconfiguration, not an outage).
#   else the forced command's own: 64 a refused command, 1 a missing key; the message is on stderr.
{
  pkgs,
  lib,
  hostId,
  host,
  keyFile,
  knownHosts,
  boundSeconds,
  ssh ? lib.getExe' pkgs.openssh "ssh",
}:
pkgs.writeShellApplication {
  name = "myparcelle-ci-registrar";
  runtimeInputs = [ pkgs.coreutils ];
  text = ''
    [[ -s ${keyFile} ]] || {
      echo "myparcelle-ci-registrar: ${keyFile} is not placed" >&2
      exit 1
    }
    # ssh's own message says how far it got. Once the command was dispatched, a lost connection means the
    # request may have been made.
    dispatched() {
      case $1 in
        *'Read from remote host'* | *'client_loop:'* | *'packet_write_wait'* | *'Broken pipe'* | *'Connection to '*' closed'*) return 0 ;;
      esac
      return 1
    }
    # Failures before the command reached the forced command, and no key or host key refusal.
    not_reached() {
      case $1 in
        *'Host key verification failed'* | *'IDENTIFICATION HAS CHANGED'* | *'host key'* | *'Permission denied'* | *'Too many authentication failures'*) return 1 ;;
      esac
      case $1 in
        *'connect to host'*'Connection timed out'* | *'timed out during banner exchange'* | *'No route to host'* | *'Network is unreachable'* | \
          *'Connection refused'* | *'Could not resolve hostname'* | *'kex_exchange_identification'* | \
          *'Connection closed by'* | *'Connection reset by '[0-9a-f]*) return 0 ;;
      esac
      return 1
    }
    rc=0
    # The answer stays on stdout (fd 3); stderr is read here, then passed on.
    {
      errors=$(timeout --kill-after=5s ${toString boundSeconds}s ${ssh} -F /dev/null -T -i ${keyFile} \
        -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null \
        -o UserKnownHostsFile=${knownHosts} -o ConnectTimeout=10 -o ClearAllForwardings=yes \
        ci-reg-${hostId}@${host} "$@" </dev/null 2>&1 1>&3 3>&-) || rc=$?
    } 3>&1
    [[ -z $errors ]] || printf '%s\n' "$errors" >&2
    case $rc in
      255)
        if dispatched "$errors"; then
          rc=124
        elif not_reached "$errors"; then
          rc=75
        fi
        ;;
      # curl's, from the forced command: 7, dev-01's broker socket could not be connected to, so no request was
      # made; the rest (timeout, empty reply, send or receive failure) may have reached the broker.
      7) rc=75 ;;
      28 | 52 | 55 | 56) rc=124 ;;
    esac
    exit "$rc"
  '';
}
