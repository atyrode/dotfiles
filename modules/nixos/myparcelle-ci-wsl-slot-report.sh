# shellcheck shell=bash
# Sourced only by the root controller; never read a job's command line.
# shellcheck disable=SC2154
slot_report() {
  local slot=$1 engine slice parent socket template id pid actual legacy_path running code oom finished
  engine=$(engine_unit "$slot")
  slice=$(slice_unit "$slot")
  socket=/run/$prefix-engine-$slot/docker.sock
  printf 'DIAG slot %s: cgroupfs=%s; engine mount=%s; socket=%s\n' "$slot" \
    "$(stat -fc %T /sys/fs/cgroup)" "$(findmnt -rn -o SOURCE -M "/var/lib/$prefix-engine-$slot")" "$([[ -S $socket ]] && echo yes || echo no)"
  systemctl show --no-pager -p Id -p ActiveState -p SubState -p ControlGroup "$engine" "$slice"
  template=$(systemctl show -p Slice --value "$engine")
  if [[ $template == system-*.slice && -d /sys/fs/cgroup/system.slice/$template ]]; then
    find "/sys/fs/cgroup/system.slice/$template" -type d -printf 'host cgroup: %p\n' | head -n 12 || :
  fi
  [[ -S $socket ]] || return 0
  timeout 3s docker -H "unix://$socket" info --format 'Docker cgroup driver={{.CgroupDriver}} version={{.CgroupVersion}}' || :
  timeout 3s docker -H "unix://$socket" ps -a --format 'Container {{.ID}} {{.Names}} {{.Status}}' || :
  read -r id pid running code oom finished parent < <(timeout 3s docker -H "unix://$socket" inspect \
    --format '{{.Id}} {{.State.Pid}} {{.State.Running}} {{.State.ExitCode}} {{.State.OOMKilled}} {{.State.FinishedAt}} {{.HostConfig.CgroupParent}}' verifier) || return 0
  [[ $id =~ ^[a-f0-9]{64}$ ]] || return 0
  printf 'Verifier Running=%s PID=%s ExitCode=%s OOMKilled=%s FinishedAt=%s DockerParent=%s\n' \
    "$running" "$pid" "$code" "$oom" "$finished" "${parent:-default}"
  if [[ $pid =~ ^[1-9][0-9]*$ ]] && actual=$(<"/proc/$pid/cgroup") && [[ $actual == 0::/* ]]; then
    printf 'Verifier kernel cgroup=%s (exists=%s)\n' "$actual" "$([[ -d /sys/fs/cgroup${actual#0::} ]] && echo yes || echo no)"
  else
    printf '%s\n' 'Verifier kernel cgroup unavailable (PID stopped or no unified cgroup).'
  fi
  if [[ $template == system-*.slice ]]; then
    legacy_path=/sys/fs/cgroup/system.slice/$template/$id
    printf 'Previous runc lookup pattern: %s (exists=%s)\n' "$legacy_path" "$([[ -d $legacy_path ]] && echo yes || echo no)"
  fi
  if [[ $running == true ]]; then
    # Only diagnostic: let the old resolver print any error verbatim while
    # the engine and verifier are still up. Never use it to decide on drain.
    printf '%s\n' 'Previous Docker top resolver (stderr only):'
    timeout 3s docker -H "unix://$socket" top verifier -eo pid,comm >/dev/null || :
  fi
}

slot_residue() {
  local slot=$1 unit status group name
  for unit in "$(slot_unit "$slot")" "$(engine_unit "$slot")" "$(slice_unit "$slot")"; do
    status=$(systemctl show -p ActiveState --value "$unit") || return 2
    case "$status" in
      inactive | failed) ;;
      active | activating | deactivating | reloading | refreshing) return 0 ;;
      *) return 2 ;;
    esac
    group=$(systemctl show -p ControlGroup --value "$unit") || return 2
    if [[ $group == /* && $group != / && -d /sys/fs/cgroup$group ]]; then return 0; fi
  done
  if [[ -S /run/$prefix-engine-$slot/docker.sock ]] || mountpoint -q "/var/lib/$prefix-engine-$slot"; then return 0; fi
  for name in /sys/block/dm-*/dm/name; do
    if [[ -f $name && $(<"$name") == "$prefix-snapshot-$slot" ]]; then return 0; fi
  done
  return 1
}
