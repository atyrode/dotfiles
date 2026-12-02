# shellcheck shell=bash
: "${address:?}" "${private_port:?}" "${public_port:?}" "${backend:?}" "${layouts:?}" "${seed_policy:?}" "${state:?}" "${shared:?}"
[[ $EUID == 0 && $# == 1 ]]
umask 077
stop_registry() {
  systemctl stop held-warm-registry.service held-warm-backend.service
  if [[ -e $state/owns-address ]]; then ip addr del "$address/32" dev lo; fi
  rm -f -- "$state/key.pem"
  restore_journal
  rm -rf -- "$state" "$shared"
}
case $1 in
  start)
    [[ ! -e $state && ! -e $shared ]]
    trap stop_registry EXIT
    mkdir -m 0700 "$state" "$shared"
    protect_journal
    mkdir "$state/waiting"
    touch "$state/count" "$state/private" "$state/authenticated" "$state/denied"
    echo resume >"$state/mode"
    ip addr add "$address/32" dev lo
    touch "$state/owns-address"
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=held-warm-rehearsal' \
      -addext "subjectAltName=IP:$address" -keyout "$state/key.pem" -out "$state/cert.pem" >/dev/null 2>&1
    # The driver exchange carries only the public cert and the one-way
    # verifier of a disposable token, never the token or the TLS key.
    cp "$state/cert.pem" "$shared/ca.crt"
    systemctl start held-warm-backend.service
    curl --fail --silent --show-error --retry 30 --retry-connrefused --retry-delay 1 "http://$backend/v2/" >/dev/null
    for name in public private; do
      skopeo --policy "$seed_policy" copy --quiet --preserve-digests --dest-tls-verify=false \
        "oci:$layouts/$name" "docker://$backend/fixture/$name:v1"
    done
    systemctl start held-warm-registry.service
    for port in "$public_port" "$private_port"; do
      for _ in {1..100}; do
        [[ -n $(ss -H -ltn "src $address sport = :$port") ]] && break
        sleep 0.1
      done
      [[ -n $(ss -H -ltn "src $address sport = :$port") ]]
    done
    trap - EXIT
    ;;
  pause | reject | resume)
    printf '%s\n' "$1" >"$state/mode.next"
    mv -T "$state/mode.next" "$state/mode"
    ;;
  waiting) [[ -n $(find "$state/waiting" -type f -print -quit) ]] ;;
  count | private | authenticated | denied) wc -c <"$state/$1" ;;
  stop) stop_registry ;;
  *) exit 64 ;;
esac
