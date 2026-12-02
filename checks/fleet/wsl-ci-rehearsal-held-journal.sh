# shellcheck shell=bash
# NixOS test instrumentation sets ForwardToConsole=true and TTYPath=/dev/ttyS0.
# Retain the guest journal for the leak assertion, not its live serial mirror.
# The /run drop-in survives the WSL generation switch and belongs to this run.
private_journal_conf=/run/systemd/journald.conf.d/99-held-warm-no-console.conf

: "${state:?}"
protect_journal() {
  [[ ! -e $private_journal_conf ]]
  install -d -m 0755 /run/systemd/journald.conf.d
  printf '[Journal]\nForwardToConsole=no\n' >"$private_journal_conf"
  touch "$state/journal-protected"
  systemctl restart systemd-journald.service
}

restore_journal() {
  if [[ -e $state/journal-protected ]]; then
    rm -f -- "$private_journal_conf"
    systemctl restart systemd-journald.service
  fi
}
