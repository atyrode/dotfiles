# shellcheck shell=bash

# The caller holds the storage lock. Only the bounded control extent may
# remain mapped while changing the allocation of the backing file.
wsl_slot_store_resize() {
  local action=$1 image=$2 control_bytes=$3 slot_bytes=$4 count=$5
  local old_size blocks new_size attached offset extent
  [[ -f $image && ! -L $image ]] || return 1
  read -r old_size blocks < <(stat -c '%s %b' -- "$image") || return 1
  ((old_size >= control_bytes)) || return 1
  case $action in
    reconcile)
      ((blocks * 512 > old_size)) || return 0
      # ext4 discards unwritten reservations beyond EOF on same-size
      # truncate. Do this before df, without crediting native VHD space.
      new_size=$old_size
      ;;
    resize)
      new_size=$((control_bytes + count * slot_bytes))
      ((old_size != new_size)) || return 1
      ;;
    *) return 64 ;;
  esac
  attached=$(losetup --list --raw --noheadings --output OFFSET,SIZELIMIT --associated "$image") || return 1
  while read -r offset extent; do
    [[ -z $offset || ($offset == 0 && $extent == "$control_bytes") ]] || return 1
  done <<<"$attached"
  # Preserve the control filesystem; worker extents hold only COW data.
  # Reserve a growing tail before changing the logical size.
  if ((new_size > old_size)); then
    fallocate --keep-size --offset "$old_size" --length "$((new_size - old_size))" -- "$image" || return 1
    sync "$image" || return 1
  fi
  truncate --size "$new_size" -- "$image" && sync "$image"
}
