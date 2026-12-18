# ci-01's only release-read transport. ssh joins its command arguments with
# spaces; validate each one before the forced command sees that string.
{
  pkgs,
  lib,
  host,
  keyFile,
  knownHosts,
}:
let
  name = "myparcelle-ci-release-read";
  script = pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      export LC_ALL=C
      key=${lib.escapeShellArg keyFile}
      check_key() {
        [[ -f $key && -r $key && -s $key ]] || exit 1
      }
      # A cached decision still needs the key in place. Never send this probe.
      if [[ $# == 1 && $1 == --check-key ]]; then
        check_key
        exit 0
      fi

      (($# == 3)) || exit 64
      case $1 in
        runs) [[ $2 == queued || $2 == in_progress ]] || exit 64 ;;
        jobs) [[ $2 =~ ^[1-9][0-9]{0,15}$ ]] || exit 64 ;;
        *) exit 64 ;;
      esac
      if [[ $3 != - ]]; then
        ((''${#3} <= 512)) || exit 64
        # Round-trip even a valid-looking opaque tag: Bash drops NULs and
        # trailing newlines, and the decoder accepts non-canonical padding.
        { raw=$(printf '%s' "$3" | base64 --decode); } 2>/dev/null || exit 64
        etag='^(W/)?"[!#-~]*"$'
        [[ $raw =~ $etag && $(printf '%s' "$raw" | base64 -w0) == "$3" ]] || exit 64
      fi

      check_key
      # No interactive or alternate identity, trust store, or shared connection.
      # Only the response and exit status go back to the helper, not SSH banners.
      exec timeout --foreground --signal=KILL 10s ${lib.getExe' pkgs.openssh "ssh"} \
        -F /dev/null -n -T -a -x -o ClearAllForwardings=yes -o ControlPath=none \
        -o BatchMode=yes -o PreferredAuthentications=publickey -o PasswordAuthentication=no \
        -o IdentityAgent=none -o IdentitiesOnly=yes -o "IdentityFile=$key" \
        -o StrictHostKeyChecking=yes -o UpdateHostKeys=no -o GlobalKnownHostsFile=/dev/null \
        -o ${lib.escapeShellArg "UserKnownHostsFile=${knownHosts}"} -o HostKeyAlgorithms=ssh-ed25519 \
        -o ConnectionAttempts=1 -o ConnectTimeout=10 \
        ${lib.escapeShellArg "ci-read-ci-01@${host}"} "$1" "$2" "$3" 2>/dev/null
    '';
  };
in
pkgs.runCommand name { } ''
  install -D -m 0555 ${lib.getExe script} "$out/libexec/atyrode/${name}"
''
