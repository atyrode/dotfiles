# shellcheck shell=bash
# TEST-ONLY stand-in for Windows PowerShell in the WSL CI rehearsal VM.
# `-Command` answers the native disk/route probe of ci-burst; the real
# Windows listeners it would start for `-EncodedCommand` are replaced by
# the rehearsal router's canary service, so that mode only reports the
# link-local address and lives until attest.sh touches its stop marker.
# Assigned by the Nix wrapper.
: "${available_bytes:?}" "${vhdx_bytes:?}" "${on_link:?}" "${windows6:?}"
# No Windows session: what WSL's /init prints when it cannot reach an
# interop server, for every Windows executable.
if [[ -e /run/wsl-rehearsal-no-interop ]]; then
  echo '<3>WSL (1 - ) ERROR: UtilAcceptVsock:271: accept4 failed 110' >&2
  exit 1
fi
mode='' payload=''
while (($#)); do
  case $1 in
    -Command)
      mode=disk
      shift
      ;;
    -EncodedCommand)
      mode=canary
      payload=${2:?}
      shift 2
      ;;
    *) shift ;;
  esac
done
case $mode in
  disk)
    printf '{"available":%d,"vhdxBytes":%d,"onLink":%s}\r\n' "$available_bytes" "$vhdx_bytes" "$on_link"
    ;;
  canary)
    script=$(base64 -d <<<"$payload" | iconv -f UTF-16LE -t UTF-8)
    encoded=$(sed -n "s/^\$stopEncoded='\([A-Za-z0-9+\/=]*\)'.*/\1/p" <<<"$script" | head -n 1)
    stop=$(base64 -d <<<"$encoded")
    # wslpath -w is the identity here; only the separator is Windows'.
    stop=${stop//\\//}
    [[ $stop == /tmp/wsl-ci-attest.*/stop ]] || {
      echo "unexpected stop marker: $stop" >&2
      exit 1
    }
    printf 'READY:%s\r\n' "$windows6"
    while [[ ! -e $stop ]]; do
      # attest.sh touches the marker before removing its directory.
      [[ -d ${stop%/stop} ]] || exit 1
      sleep 1
    done
    ;;
  *)
    echo 'rehearsal powershell: expected -Command or -EncodedCommand' >&2
    exit 64
    ;;
esac
