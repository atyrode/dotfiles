# shellcheck shell=bash
# The controller holds the admission lock when writing or comparing the marker.
hold_id() {
  if [[ -s $1 ]]; then
    cat -- "$1"
  elif [[ -e $1 ]]; then
    stat -c '%d:%i:%y:%z' -- "$1"
  else
    printf '%s\n' absent
  fi
}

replace_hold() {
  local new
  new=$(mktemp -- "$1.XXXXXXXX") || return
  # A fresh nonce distinguishes even back-to-back assertions and inode reuse.
  if ! cat /proc/sys/kernel/random/uuid >"$new" || ! mv -fT -- "$new" "$1"; then
    rm -f -- "$new"
    return 1
  fi
}
