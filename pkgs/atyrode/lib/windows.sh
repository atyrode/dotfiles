# shellcheck shell=bash
#
# Native Windows package, osquery and reserved Tern reconciliation from NixOS-WSL.
#
# Sourced by bin/atyrode; every @substitution@ lives in that entry point.

windows_environment() {
  [[ "$test_hooks" != 1 || -z "${ATYRODE_WINGET:-}" ]] || return 0
  if [[ -n "${WSLPATH:-}" ]] && command -v cmd.exe >/dev/null 2>&1; then return 0; fi
  local windows_path
  windows_path="$("$lib_dir/../../atyrode-wsl-path")" ||
    die "$EX_UNAVAILABLE" "could not restore this service-launched shell's Windows PATH; check Windows mounts and WSL interop before retrying"
  export WSLPATH="$windows_path"
  export PATH="$PATH:$windows_path"
}

windows_winget() {
  local candidate=winget.exe resolved
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_WINGET:-}" ]]; then
    candidate="$ATYRODE_WINGET"
  else
    command -v cmd.exe >/dev/null 2>&1 ||
      die "$EX_UNAVAILABLE" "Windows PATH context is unavailable in this shell; the managed WSL shell environment has not discovered Windows executables (not evidence that App Installer is missing)"
    cmd.exe /d /c exit 0 </dev/null >/dev/null 2>&1 ||
      die "$EX_UNAVAILABLE" "Windows executables are discoverable but WSL interop execution failed; check the WSL runtime and this shell's WSL_INTEROP context"
  fi
  resolved="$(command -v "$candidate" 2>/dev/null)" ||
    die "$EX_UNAVAILABLE" "Windows interop works, but winget.exe is not on Windows PATH; repair Windows App Installer or its App Execution Alias"
  printf '%s\n' "$resolved"
}

windows_package_present() {
  local winget="$1" id="$2" status
  if "$winget" list --id "$id" --exact --accept-source-agreements --disable-interactivity \
    </dev/null >/dev/null 2>&1; then
    return 0
  else
    status=$?
  fi
  # WinGet reports APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND as
  # 0x8A150014. WSL exposes the low byte through the POSIX exit status.
  [[ "$status" == 20 ]] && return 1
  die "$EX_UNAVAILABLE" "winget.exe could not query installed package $id (exit $status); repair App Installer or its sources"
}

windows_tunnel_unknown() {
  jq -nc --arg detail "$1" '{status:"unknown",publicKey:null,enrolled:false,detail:$detail}'
}

windows_native_available() { # helper description
  [[ "$test_hooks" != 1 || -z "${ATYRODE_TERN_TUNNEL:-}" ]] || return 0
  if [[ ! -x "$1" ]]; then
    printf 'this atyrode package has no executable native %s helper' "$2"
    return 1
  fi
  local binfmt=/proc/sys/fs/binfmt_misc interpreter
  # NixOS registers its /run/binfmt/WSLInterop symlink; WSL itself may
  # register /init directly. Compare the interpreter, not its spelling.
  interpreter="$(awk '$1 == "interpreter" { print $2 }' "$binfmt/WSLInterop" 2>/dev/null)" || interpreter=
  if ! grep -qx enabled "$binfmt/status" 2>/dev/null ||
    ! grep -qx enabled "$binfmt/WSLInterop" 2>/dev/null ||
    [[ ! "$interpreter" -ef /init ]]; then
    printf '%s' 'WSLInterop binfmt is not enabled with /init; repair WSL interop before retrying'
    return 1
  fi
}

windows_native_exec() { # helper Plan|Apply [stdin]
  # WSLInterop launches the immutable PE in place; Windows still controls
  # execution and elevation. Only the fixed operation crosses on argv; the
  # optional third word keeps the caller's stdin for data that must not.
  [[ "$2" != Apply ]] || show_command "$1" "$2"
  local -a command=("$1" "$2")
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_TERN_TUNNEL:-}" ]]; then
    command=("$ATYRODE_TERN_TUNNEL" "${command[@]}")
  fi
  if [[ "${3:-}" == stdin ]]; then
    "${command[@]}"
  else
    "${command[@]}" </dev/null
  fi
}

windows_tunnel() { # Plan|Apply
  local mode="$1" output status=0 detail
  if ! detail="$(windows_native_available "$windows_tunnel_exe" 'Tern tunnel')"; then
    windows_tunnel_unknown "$detail"
    return
  fi
  output="$(windows_native_exec "$windows_tunnel_exe" "$mode")" || status=$?
  jq -cse --arg mode "$mode" --argjson exitCode "$status" \
    --slurpfile manifest "${windows_tunnel_exe%.exe}.json" '
    if length == 1 then .[0] else empty end
    | select(type == "object" and keys == ["detail","enrolled","publicKey","status"])
    | select(.status as $status | ["missing","change","configured","inspect","client-missing","blocked"] | index($status) != null)
    | select(.status != "client-missing" or ($mode == "Plan" and .publicKey == null))
    | select(.detail | type == "string" and length > 0)
    | select(.publicKey == null or (.publicKey | type == "string" and length == 44 and test("^[A-Za-z0-9+/]{43}=$")))
    | select((.enrolled | type == "boolean") and (.status != "configured" or .publicKey != null))
    | select(if .publicKey != null and (.status == "configured" or .status == "change") then
        if $manifest[0].expectedPublicKey == null then .enrolled == false
        else .enrolled and .publicKey == $manifest[0].expectedPublicKey end
      else .enrolled == false end)
    | if $exitCode != 0 and .status != "blocked" and ($mode != "Apply" or .status != "inspect") then
        .status = "unknown" | .enrolled = false | .publicKey = null
      else . end
  ' <<<"$output" 2>/dev/null ||
    windows_tunnel_unknown "native Tern tunnel $mode returned no valid public status (exit $status); check WSL interop and Windows App Control"
}

# The placed guest secret reaches the native helper over stdin only: never argv,
# environment, a file or output. alex has passwordless sudo on this guest
# (wheel NOPASSWD, asserted by checks/fleet/osquery.nix), so sudo -n works in the
# supervised apply job, the live apply and a direct run; root (the settings
# bootstrap) reads it directly. An unreadable secret yields empty input, which
# the helper reports as missing-secret.
windows_guest_secret() {
  local path=/run/secrets/vars/fleet-osquery/enroll-secret
  local -a elevate=()
  [[ "$(id -u)" -eq 0 ]] || elevate=(sudo -n)
  if [[ "$test_hooks" == 1 && -n "${_ATYRODE_TEST_OSQUERY_SECRET:-}" ]]; then
    path="$_ATYRODE_TEST_OSQUERY_SECRET"
    elevate=(sudo -n)
  fi
  "${elevate[@]}" cat -- "$path" 2>/dev/null || true
}

windows_osquery() { # Plan|Apply
  local mode="$1" output status=0 detail
  if detail="$(windows_native_available "$windows_osquery_exe" osquery)"; then
    output="$(windows_guest_secret | windows_native_exec "$windows_osquery_exe" "$mode" stdin)" || status=$?
    if jq -cse --arg mode "$mode" --argjson exitCode "$status" '
      select(length == 1) | .[0]
      | select(type == "object" and keys == ["detail","status"])
      | select(.detail | type == "string" and length > 0)
      | select(if $exitCode != 0 then .status == "blocked" or .status == "permission"
        elif $mode == "Apply" then .status == "configured" or .status == "inspect" or .status == "missing-secret"
        else .status as $status | ["missing","change","configured","inspect","missing-secret"] | index($status) != null end)
    ' <<<"$output" 2>/dev/null; then
      return
    fi
    detail="native osquery $mode returned no valid public status (exit $status); check WSL interop and Windows App Control"
  fi
  jq -nc --arg detail "$detail" '{status:"unknown",detail:$detail}'
}

# The attestation's inbound firewall rules, reconciled by a PowerShell script
# over WSL interop (the attestation already runs powershell.exe the same way).
# The script prints one {status, detail} line; its exit code is not the verdict.
windows_firewall() { # Plan|Apply
  local mode="$1" output payload
  local -a command
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_TERN_TUNNEL:-}" ]]; then
    command=("$ATYRODE_TERN_TUNNEL" "$windows_firewall_script" "$mode")
  else
    if ! command -v powershell.exe >/dev/null 2>&1; then
      jq -nc '{status:"unknown",detail:"powershell.exe is not on the Windows PATH; check WSL interop"}'
      return
    fi
    payload="$({
      printf "\$mode='%s'; \$port=%d; \$networkingMode='%s';\n" "$mode" "$windows_canary_port" "$windows_networking_mode"
      cat "$windows_firewall_script"
    } | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
    command=(powershell.exe -NoProfile -NonInteractive -EncodedCommand "$payload")
  fi
  [[ "$mode" != Apply ]] || show_command powershell.exe -NoProfile -NonInteractive -EncodedCommand "<${windows_firewall_script##*/} $mode>"
  output="$("${command[@]}" </dev/null 2>/dev/null)" || output=
  jq -cse '
    select(length == 1) | .[0]
    | select(type == "object" and keys == ["detail","status"])
    | select(.status as $status | ["configured","change","inspect","blocked"] | index($status) != null)
    | select(.detail | type == "string" and length > 0)
  ' <<<"$output" 2>/dev/null ||
    jq -nc --arg mode "$mode" '{status:"unknown",detail:("native firewall \($mode) returned no valid status; check WSL interop and Windows App Control")}'
}

# When the running VM started (Unix seconds; empty when unknown): WSL reads
# .wslconfig at that moment and not again. Under WSL2 /proc/stat tracks the VM,
# which `wsl --shutdown` restarts and `wsl --terminate` of one distro does not.
windows_vm_boot_epoch() {
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_VM_BOOT:-}" ]]; then
    printf '%s' "$ATYRODE_VM_BOOT"
  else
    awk '$1 == "btime" { print $2 }' /proc/stat 2>/dev/null || true
  fi
}

# The networking mode the running VM has, which is not what .wslconfig says
# until WSL restarts. Prints "unknown" when the guest cannot tell.
windows_networking_runtime() {
  local answer=
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_WSLINFO:-}" ]]; then
    answer="$("$ATYRODE_WSLINFO" --networking-mode 2>/dev/null)" || answer=
  elif [[ -x /bin/wslinfo ]]; then
    answer="$(/bin/wslinfo --networking-mode 2>/dev/null)" || answer=
  fi
  printf '%s' "${answer:-unknown}"
}

# The VM's networking mode, declared in fleet/machines/wsl/address.nix and kept
# in %UserProfile%\.wslconfig by a PowerShell script over WSL interop (the file
# needs no elevation). The script prints one {status, detail} line; WSL reads
# the file only at VM start, so this adds whether a restart is still owed.
windows_wslconfig() { # Plan|Apply
  local mode="$1" output payload result runtime boot
  local -a command
  if [[ "$test_hooks" == 1 && -n "${ATYRODE_TERN_TUNNEL:-}" ]]; then
    command=("$ATYRODE_TERN_TUNNEL" "$windows_wslconfig_script" "$mode")
  else
    if ! command -v powershell.exe >/dev/null 2>&1; then
      jq -nc '{status:"unknown",detail:"powershell.exe is not on the Windows PATH; check WSL interop",restartRequired:false}'
      return
    fi
    payload="$({
      printf "\$mode='%s'; \$networkingMode='%s';\n" "$mode" "$windows_networking_mode"
      # Whole-line comments and indentation are dropped: the encoded command may not pass
      # 32767 characters, and the script's comments are for readers of the source.
      awk '/^[[:space:]]*(#|$)/ { next } { sub(/^[[:space:]]+/, ""); print }' "$windows_wslconfig_script"
    } | iconv -f UTF-8 -t UTF-16LE | base64 -w0)"
    command=(powershell.exe -NoProfile -NonInteractive -EncodedCommand "$payload")
  fi
  [[ "$mode" != Apply ]] || show_command powershell.exe -NoProfile -NonInteractive -EncodedCommand "<${windows_wslconfig_script##*/} $mode>"
  output="$("${command[@]}" </dev/null 2>/dev/null)" || output=
  result="$(jq -cse '
    select(length == 1) | .[0]
    | select(type == "object" and (keys == ["detail","status"] or keys == ["detail","modified","status"]))
    | select(.status as $status | ["configured","change","inspect","blocked"] | index($status) != null)
    | select(.detail | type == "string" and length > 0)
    | select(.modified == null or (.modified | type == "number"))
  ' <<<"$output" 2>/dev/null)" ||
    result="$(jq -nc --arg mode "$mode" '{status:"unknown",detail:("native .wslconfig \($mode) returned no valid status; check WSL interop and Windows App Control")}')"
  runtime="$(windows_networking_runtime)"
  boot="$(windows_vm_boot_epoch)"
  jq -c --arg runtime "$runtime" --arg declared "$windows_networking_mode" --argjson boot "${boot:-null}" '
    .runtime = $runtime
    | (.status == "configured" or .status == "inspect") as $written
    | ($written and $runtime != "unknown" and $runtime != $declared) as $modeDiffers
    # WSL reads .wslconfig only when the VM starts: a file newer than the VM is a restart owed
    # even when the mode already matches (a corrected firewall=true, a removed experimental key).
    # Whole seconds: a file written in the second the VM started cannot be ordered, so it counts.
    | ($written and $boot != null and .modified != null and .modified >= $boot) as $fileNewer
    | .restartRequired = ($modeDiffers or $fileNewer)
    | if $modeDiffers
      then .detail += "; the running VM is in \($runtime) mode: run \"wsl --shutdown\" in Windows, then reopen WSL"
      elif $fileNewer
      then .detail += "; .wslconfig changed after the VM started: run \"wsl --shutdown\" in Windows, then reopen WSL"
      else . end
  ' <<<"$result"
}

windows_tern_settings() { # plan|apply [expected fingerprint]
  local mode="$1" output visibility=quiet
  local -a args=("$mode" --json)
  if [[ "$mode" == apply ]]; then
    visibility=visible
    args+=(--expect "$2")
  fi
  if [[ -n "$windows_tern_settings_exe" ]] &&
    output="$(tool_exec "$visibility" ATYRODE_TERN_SETTINGS "$windows_tern_settings_exe" "${args[@]}" </dev/null)" &&
    jq -cse --arg mode "$mode" '
      select(length == 1) | .[0]
      | select(type == "object" and keys == ["changes","fingerprint","settings"])
      | select((.settings | type == "string" and length > 0)
        and (.fingerprint | type == "string" and length > 0)
        and (.changes | type == "array" and all(.[];
          (.key | type == "string" and length > 0)
          and (.live | type == "string" or type == "null")
          and (.declared | type == "string"))))
      | . + {status:"readable",mode:$mode}
    ' <<<"$output" 2>/dev/null; then
    return
  fi
  jq -nc --arg mode "$mode" '{status:"unknown",mode:$mode,detail:"could not read or apply the interactive Windows user profile; check WSL interop and Tern settings.json"}'
}

# An unelevated Apply must not try protected tunnel operations. Without the
# declared client, a retained tunnel identity cannot be checked before native
# packages change, so only an elevated run may proceed.
windows_tunnel_skip_note() {
  printf '%s' 'Windows tunnel not checked: this terminal is not elevated. To verify or change the tunnel, open Windows Terminal as Administrator, run `wsl -d atyrode-nixos`, then `atyrode apply wsl`.'
}

windows_unelevated_refusal() {
  printf '%s' 'this terminal is not elevated and the WireGuard client is not installed. Open Windows Terminal as Administrator, run `wsl -d atyrode-nixos`, then run `atyrode apply wsl` again.'
}

windows_with_native() { # plan tunnel settings osquery [tunnel skipped] [applying] [firewall] [wslconfig]
  jq -c --argjson tunnel "$2" --argjson settings "$3" --argjson osquery "$4" \
    --argjson tunnelSkipped "${5:-false}" --argjson applying "${6:-false}" --argjson firewall "${7:-null}" \
    --argjson wslconfig "${8:-null}" '
    ($osquery.status == "inspect" or $osquery.status == "missing-secret") as $osquerySkipped
    | .tunnel = $tunnel | .settings = $settings | .osquery = $osquery | .firewall = $firewall | .wslConfig = $wslconfig
    | .packages |= map(if .id == "osquery.osquery" and .status == "missing" and $osquerySkipped
      then .status = "deferred" else . end)
    | .changes = ([.packages[] | select(.status != "installed" and .status != "deferred")] | length)
    | .ready = (all(.packages[]; .status != "blocked") and ($tunnel.status != "blocked" and $tunnel.status != "unknown")
      and (["blocked","permission","unknown"] | index($osquery.status) == null)
      # Known to fail after activation (a Hyper-V firewall that accepts inbound traffic): refuse before it.
      and ($wslconfig.status != "blocked"))
    | .canApply = (.ready and ((["missing","change","configured"] | index($tunnel.status) != null)
      or ($tunnel.status == "inspect" and any(.packages[]; .id == "WireGuard.WireGuard" and .status == "installed"))))
    | .nativeConverged = (all(.packages[]; .status == "installed" or .status == "deferred")
      and ($tunnel.status == "configured" or ($tunnelSkipped and $tunnel.status == "inspect"))
      and ($osquery.status == "configured" or ($applying and $osquerySkipped))
      and ($firewall.status == "configured" or ($applying and $firewall.status == "inspect"))
      and ($wslconfig.status == "configured" or ($applying and $wslconfig.status == "inspect")))
    | .settingsConverged = ($settings.status == "readable"
      and ($settings.mode == "apply" or ($settings.changes | length == 0)))
    | .enrollmentPending = ($tunnel.publicKey != null and
        ($tunnel.status == "configured" or $tunnel.status == "change") and ($tunnel.enrolled | not))
    | .restartRequired = ($wslconfig.restartRequired == true)
    | .converged = (.nativeConverged and $tunnel.enrolled and .settingsConverged and $osquery.status == "configured"
      and $firewall.status == "configured" and $wslconfig.status == "configured" and (.restartRequired | not))
  ' <<<"$1"
}

windows_check_guest() {
  local data
  data="$(host_json "$1")"
  [[ "$(jq -r '.activation' <<<"$data")" == nixos-wsl ]] ||
    die "$EX_USAGE" "Windows reconciliation is owned only by a registered nixos-wsl host"
  is_wsl ||
    die "$EX_UNAVAILABLE" "Windows reconciliation requires a live WSL session"
}

windows_check_host() {
  local host="$1"
  doctor_host "$host" 1 >/dev/null ||
    die "$EX_DATAERR" "host identity does not match the registered NixOS-WSL host $host"
}

windows_plan() {
  windows_check_host "$1"
  windows_inventory_plan "$1"
}

windows_inventory_plan() { # host, after caller identity check
  windows_check_guest "$1"
  local host="$1" winget winget_version package id name installed status remediation
  local rows='[]' conflicts conflict_id packages tunnel settings osquery firewall wslconfig
  windows_environment
  jq -e '
    .schemaVersion == 2
    and (.packages | type == "array" and length > 0)
    and all(.packages[];
      (.id | type == "string" and length > 0)
      and (.name | type == "string" and length > 0)
      and (.versionPolicy | type == "string" and length > 0)
      and (.mutableStateOwner | type == "string" and length > 0)
      and (.installVersion == null or (.installVersion | type == "string" and length > 0))
      and (.source == "winget")
      and (.conflicts | type == "array"))
  ' "$windows_package_inventory" >/dev/null ||
    die "$EX_SOFTWARE" "embedded Windows package inventory is invalid"
  winget="$(windows_winget)"
  winget_version="$("$winget" --version 2>/dev/null | awk 'NR == 1 { gsub(/\r/, ""); print; exit }')" ||
    die "$EX_UNAVAILABLE" "winget.exe could not report its version through WSL interop"
  [[ -n "$winget_version" ]] ||
    die "$EX_UNAVAILABLE" "winget.exe returned an empty version through WSL interop"
  while IFS= read -r package; do
    id="$(jq -r '.id' <<<"$package")"
    name="$(jq -r '.name' <<<"$package")"
    installed=false
    windows_package_present "$winget" "$id" && installed=true
    conflicts='[]'
    while IFS= read -r conflict_id; do
      [[ -n "$conflict_id" ]] || continue
      if windows_package_present "$winget" "$conflict_id"; then
        conflicts="$(jq -nc --argjson current "$conflicts" --arg id "$conflict_id" '$current + [$id]')"
      fi
    done < <(jq -r '.conflicts[]?' <<<"$package")
    remediation=""
    if [[ "$(jq -r 'length' <<<"$conflicts")" -gt 0 ]]; then
      status=blocked
      remediation="fully close Zen, back up its profile, then explicitly uninstall the stable Zen package before applying Twilight"
    elif [[ "$installed" == true ]]; then status=installed; else status=missing; fi
    rows="$(jq -nc --argjson rows "$rows" --argjson package "$package" --argjson installed "$installed" --argjson conflicts "$conflicts" --arg status "$status" --arg remediation "$remediation" '$rows + [$package + {installed:$installed,status:$status,detectedConflicts:$conflicts,remediation:$remediation}]')"
  done < <(jq -c '.packages[]' "$windows_package_inventory")
  packages="$(jq -nc --arg host "$host" --arg backend "$winget" --arg wingetVersion "$winget_version" --argjson packages "$rows" '{
    schemaVersion: 2, command: "windows plan", host: $host, backend: $backend,
    wingetVersion: $wingetVersion,
    packages: $packages,
    transactional: false,
    mutationBoundary: "Native Windows packages, osquery, tunnel and Tern settings are outside Nix generations and rollback"
  }')"
  tunnel="$(windows_tunnel Plan)"
  settings="$(windows_tern_settings plan)"
  osquery="$(windows_osquery Plan)"
  firewall="$(windows_firewall Plan)"
  wslconfig="$(windows_wslconfig Plan)"
  # Do not install over an unrecognized service or silently leave a broken
  # registration in place simply because WinGet reports the package present.
  osquery="$(jq -c --argjson packages "$rows" '
    (any($packages[]; .id == "osquery.osquery" and .installed)) as $installed
    | if (.status == "missing" and $installed) or
      ((.status == "configured" or .status == "change") and ($installed | not))
      then {status:"blocked",detail:"WinGet and the native osquery service disagree; repair the stock MSI installation before applying."}
      else . end
  ' <<<"$osquery")"
  windows_with_native "$packages" "$tunnel" "$settings" "$osquery" false false "$firewall" "$wslconfig"
}

windows_render_plan() {
  jq -r --arg detail "${2:-full}" '
    "windows backend: \(.backend) (\(.wingetVersion))",
    (.packages[] | "  \(.status): \(.name) [\(.id)]"
      + (if (.detectedConflicts | length) > 0 then "\n    conflicts: \(.detectedConflicts | join(", "))\n    remediation: \(.remediation)" else "" end)),
    "  Tern tunnel: \(.tunnel.status) — \(.tunnel.detail)",
    (if .osquery != null then "  osquery: \(.osquery.status) — \(.osquery.detail)" else empty end),
    (if .firewall != null then "  attestation firewall rules: \(.firewall.status) — \(.firewall.detail)" else empty end),
    (if .wslConfig != null then "  WSL networking (.wslconfig): \(.wslConfig.status) — \(.wslConfig.detail)" else empty end),
    (if .settings == null then empty
     elif .settings.status == "unknown" then "  Tern settings: unknown — \(.settings.detail)"
     else .settings | (if .mode == "apply" then "applied" else "pending" end) as $action
      | "  Tern settings: \(.changes | length) \($action) — \(.settings)",
      (if $detail == "summary" then empty
       else .changes[] | "    \(.key): \(.live // "(absent)") -> \(.declared)"
       end)
     end),
    (if .tunnel.publicKey != null then "  Tern public key: \(.tunnel.publicKey)" else empty end),
    (if .enrollmentPending then "  Tern enrollment: pending; add the public key to the reviewed Windows peer inventory"
     elif .tunnel.enrolled then "  Tern enrollment: registered" else "  Tern enrollment: not verified" end),
    "windows package changes: \(.changes)", "transactional: no -- \(.mutationBoundary)"' <<<"$1"
}

windows_emit() {
  if [[ "$2" == 1 ]]; then printf '%s\n' "$1"; else windows_render_plan "$1"; fi
}

# Unlike context rendering, native readiness cannot be inferred using the
# launcher's inventory or its pinned tunnel manifest.
windows_candidate_cli() { # candidate user
  local program
  if ! program="$(activated_atyrode "$1" "$2")" || [[ "$program" != "$1/"* ]]; then
    die "$EX_UNAVAILABLE" "candidate $1 has no atyrode executable to preflight native Windows"
  fi
  printf '%s\n' "$program"
}

windows_candidate_plan() { # candidate-cli host
  local report status=0
  report="$("$1" windows plan "$2" --json)" || status=$?
  # A blocked probe can still explain the refusal. Older CLI releases did
  # not prove elevation for a fresh tunnel and lack the canApply field.
  jq -cse --arg host "$2" --argjson status "$status" '
    select(length == 1) | .[0]
    | select(.schemaVersion == 2 and .command == "windows plan" and .host == $host
      and .ready == ($status == 0) and (.canApply | type == "boolean")
      and (.ready or (.canApply | not)))
  ' <<<"$report" ||
    die "$EX_UNAVAILABLE" "candidate Windows preflight did not report native mutation readiness; nothing was activated"
}

windows_install_package() { # winget package
  local winget="$1" package="$2" id version
  local -a install_args
  id="$(jq -r '.id' <<<"$package")"
  version="$(jq -r '.installVersion // empty' <<<"$package")"
  install_args=(
    install --id "$id" --exact --source winget
    --accept-package-agreements --accept-source-agreements --disable-interactivity
  )
  [[ -z "$version" ]] || install_args+=(--version "$version")
  show_command "$winget" "${install_args[@]}"
  "$winget" "${install_args[@]}" </dev/null >&2
}

windows_reconcile() {
  local action="$1" host="$2" json="$3" plan winget package tunnel settings osquery firewall wslconfig final repair_package tunnel_skipped=false
  # Omission leaves review to this command. An explicit empty fingerprint
  # means the caller declined or had no readable settings to review.
  local expected="${4:-}" changes
  # Both the reporting subprocess and the subsequent mutators need the
  # recovered PATH, not just the planning subshell.
  windows_check_host "$host"
  windows_check_guest "$host"
  windows_environment
  plan="$(windows_inventory_plan "$host")"
  if [[ "$action" == plan ]]; then
    windows_emit "$plan" "$json"
    jq -e '.ready' <<<"$plan" >/dev/null || return "$EX_UNAVAILABLE"
    return 0
  fi
  # A retained profile with an unavailable client is not safe to activate
  # against. Standalone reconciliation can restore the declared client only,
  # then repeat the protected identity and conflict checks before continuing.
  if repair_package="$(jq -ce '
    select(.ready and .tunnel.status == "client-missing")
    | [.packages[] | select(.id == "WireGuard.WireGuard" and .source == "winget" and .status == "missing")]
    | select(length == 1) | .[0]
  ' <<<"$plan")"; then
    winget="$(windows_winget)"
    printf 'atyrode: restoring the native WireGuard client before verifying the retained Tern identity\n' >&2
    windows_install_package "$winget" "$repair_package" || return "$EX_SOFTWARE"
    plan="$(windows_plan "$host")"
    if ! jq -e '.canApply and (.tunnel.publicKey != null)
      and (.tunnel.status == "configured" or .tunnel.status == "change")
      and any(.packages[]; .id == "WireGuard.WireGuard" and .status == "installed")' <<<"$plan" >/dev/null; then
      windows_emit "$plan" "$json"
      return "$EX_UNAVAILABLE"
    fi
  fi
  if ! jq -e '.canApply' <<<"$plan" >/dev/null; then
    # Without elevation the retained profile is unread; with no WireGuard
    # client the identity cannot be vetted before packages change.
    ! jq -e '.ready and .tunnel.status == "inspect"' <<<"$plan" >/dev/null ||
      printf 'atyrode: %s\n' "$(windows_unelevated_refusal)" >&2
    windows_emit "$plan" "$json"
    return "$EX_UNAVAILABLE"
  fi
  if jq -e '.changes > 0' <<<"$plan" >/dev/null; then
    winget="$(windows_winget)"
    printf 'atyrode: reconciling native Windows packages through WSL interop (non-transactional)\n' >&2
    while IFS= read -r package; do
      windows_install_package "$winget" "$package" || return "$EX_SOFTWARE"
    done < <(jq -c '.packages[] | select(.source == "winget" and .status == "missing")' <<<"$plan")
    plan="$(windows_plan "$host")"
    if ! jq -e '.canApply and .changes == 0' <<<"$plan" >/dev/null; then
      windows_emit "$plan" "$json"
      return "$EX_UNAVAILABLE"
    fi
  fi
  # Report the unchecked tunnel without requesting protected operations. If
  # Apply itself loses access after a readable Plan, it failed to converge.
  if jq -e '.tunnel.status == "inspect"' <<<"$plan" >/dev/null; then
    tunnel="$(jq -c '.tunnel' <<<"$plan")"
    tunnel_skipped=true
  else
    tunnel="$(windows_tunnel Apply)"
  fi
  # Independent of the tunnel: the attestation needs these rules either way.
  firewall="$(jq -c '.firewall' <<<"$plan")"
  if jq -e '.status == "change"' <<<"$firewall" >/dev/null; then
    firewall="$(windows_firewall Apply)"
  fi
  # Independent of the tunnel and of elevation: a file in the user's profile.
  wslconfig="$(jq -c '.wslConfig' <<<"$plan")"
  if jq -e '.status == "change"' <<<"$wslconfig" >/dev/null; then
    wslconfig="$(windows_wslconfig Apply)"
  fi
  settings="$(jq -c '.settings' <<<"$plan")"
  osquery="$(jq -c '.osquery' <<<"$plan")"
  # Always finish package and tunnel reconciliation before touching settings.
  if [[ "$tunnel_skipped" == true ]] || jq -e '.status == "configured"' <<<"$tunnel" >/dev/null; then
    if jq -e '.status == "change"' <<<"$osquery" >/dev/null; then
      osquery="$(windows_osquery Apply)"
      if jq -e '.status == "inspect" or .status == "missing-secret"' <<<"$osquery" >/dev/null; then
        osquery="$(jq -c '.status = "blocked"' <<<"$osquery")"
      fi
    fi
    if [[ $# == 3 ]] && jq -e '.status == "readable"' <<<"$settings" >/dev/null; then
      changes="$(jq -c '.changes' <<<"$settings")"
      if settings_confirm "$changes"; then
        expected="$(jq -r '.fingerprint' <<<"$settings")"
      fi
    fi
    if [[ -n "$expected" ]]; then
      settings="$(windows_tern_settings apply "$expected")"
    fi
  fi
  final="$(windows_with_native "$plan" "$tunnel" "$settings" "$osquery" "$tunnel_skipped" true "$firewall" "$wslconfig")"
  windows_emit "$final" "$json"
  [[ "$tunnel_skipped" != true || "$json" == 1 ]] || printf 'atyrode: %s\n' "$(windows_tunnel_skip_note)" >&2
  jq -e '.ready' <<<"$final" >/dev/null || return "$EX_UNAVAILABLE"
  jq -e '.nativeConverged' <<<"$final" >/dev/null || return "$EX_SOFTWARE"
  jq -e '.settings.status != "unknown"' <<<"$final" >/dev/null || return "$EX_UNAVAILABLE"
  return 0
}

cmd_windows() {
  local action="${1:-}" requested="" json=0 host
  local -a expected=()
  # The verified stock guest does not have the managed Linux user or hostname
  # yet. Its root can inspect native state, never reconcile it via this path.
  if [[ "$action" == bootstrap-preflight ]]; then
    [[ $# == 2 && "$2" == --json ]] ||
      die "$EX_USAGE" "windows bootstrap-preflight requires --json and accepts no host"
    [[ "$EUID" == 0 ]] || die "$EX_DATAERR" "Windows bootstrap preflight requires guest root"
    local plan
    plan="$(windows_inventory_plan wsl)" || return $?
    printf '%s\n' "$plan"
    jq -e '.ready' <<<"$plan" >/dev/null || return "$EX_UNAVAILABLE"
    return 0
  fi
  # The activated guest refreshes this part of its candidate plan immediately
  # before the shared review, without repeating package or tunnel probes.
  if [[ "$action" == settings-plan ]]; then
    [[ $# == 3 && "$3" == --json ]] ||
      die "$EX_USAGE" "windows settings-plan requires a host and --json"
    host="$(resolve_host "$2")"
    windows_check_host "$host"
    windows_check_guest "$host"
    windows_environment
    windows_tern_settings plan
    return
  fi
  case "$action" in
    plan | apply) shift ;;
    *) die "$EX_USAGE" "windows expects plan or apply" ;;
  esac
  if [[ $# -gt 0 && "$1" != --* ]]; then
    requested="$1"
    shift
  fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1 ;;
      --expect)
        [[ "$action" == apply && $# -ge 2 && ${#expected[@]} == 0 ]] ||
          die "$EX_USAGE" "--expect requires one settings fingerprint on windows apply"
        expected=("$2")
        shift
        ;;
      *) die "$EX_USAGE" "unknown windows option: $1" ;;
    esac
    shift
  done
  [[ "$action" != apply ]] || guard_production_mutation "windows apply"
  host="$(resolve_host "$requested")"
  windows_reconcile "$action" "$host" "$json" "${expected[@]}"
}
