# shellcheck shell=bash
# This gate rejects ordinary automation. Windows elevation, GitHub device
# approval and the apply prompt, not a TTY alone, are the human controls.
require_gpu_console() {
  [[ -t 0 && -t 1 && -n ${WSL_INTEROP:-} && ${WSL_DISTRO_NAME:-} == atyrode-nixos &&
    -z ${SSH_CONNECTION:-}${SSH_TTY:-}${CI:-}${ATYRODE_AGENT_SESSION:-}${OMP_SESSION_ID:-} ]] || {
    printf '%s\n' "Use the operator's managed WSL terminal, not SSH, CI or an agent." >&2
    return 1
  }
  # shellcheck disable=SC2016 # Expanded by PowerShell, not Bash.
  powershell.exe -NoProfile -NonInteractive -Command '
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 1 }
  ' </dev/null >/dev/null 2>&1 || {
    printf '%s\n' 'Open Windows Terminal as Administrator, then enter the managed WSL distribution.' >&2
    return 1
  }
}
