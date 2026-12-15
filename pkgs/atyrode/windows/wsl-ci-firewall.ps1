# Run by `atyrode windows plan|apply` through WSL interop; the launcher sets
# $mode ('Plan' or 'Apply'), $port and $networkingMode ('nat' or 'mirrored'). Prints one JSON line {status, detail}:
# configured, change, inspect (apply without the Administrator token),
# blocked or unknown. It never prompts and never touches another rule.
#
# The WSL CI attestation hosts a TCP and a UDP listener in powershell.exe that
# the guest must reach. Windows prompts to allow it and an accepted prompt
# leaves an app-wide inbound Allow rule, so this reconciles instead:
#  - two named rules, one per protocol, for that powershell.exe only, local
#    port $port only, from the local subnet only (the LocalSubnet keyword is
#    re-evaluated by Windows, so the rules need no change across restarts). No
#    interface filter: the firewall stores one by adapter identity, which WSL
#    recreates at boot. The LAN is kept out by the canary itself, which binds
#    only the WSL gateway and link-local addresses and aborts if a non-WSL
#    interface has weak-host receive enabled (myparcelle-ci-wsl-attest-native.ps1);
#    Under mirrored networking the canary listens on 127.0.0.1 only and the guest
#    reaches it over the loopback it shares with Windows, so the rules are scoped
#    to that address on both ends and the LAN is not admitted at all. Never ::1:
#    the firewall rejects an IPv6 loopback address in a rule, and mirrored mode
#    has no IPv6 localhost between the guest and Windows to admit anyway;
#  - removal of the inbound "Windows PowerShell 5.1" rules for that program
#    that the prompt created (its Allow, or the Block a Cancel leaves, which
#    would override the managed rules).
$ErrorActionPreference = 'Stop'
$program = [IO.Path]::Combine($env:SystemRoot, 'System32\WindowsPowerShell\v1.0\powershell.exe')
$promptName = 'Windows PowerShell 5.1'
$group = 'atyrode'
# NAT: the guest arrives from the WSL subnet. Mirrored: from IPv4 loopback, to IPv4 loopback.
$localScope = 'Any'
$remoteScope = 'LocalSubnet'
if ($networkingMode -eq 'mirrored') { $localScope = '127.0.0.1'; $remoteScope = '127.0.0.1' }
$managed = @(
    @{ Name = 'atyrode-wsl-ci-canary-tcp'; DisplayName = 'Atyrode WSL CI attestation canary (TCP)'; Protocol = 'TCP' },
    @{ Name = 'atyrode-wsl-ci-canary-udp'; DisplayName = 'Atyrode WSL CI attestation canary (UDP)'; Protocol = 'UDP' }
)
function Write-Result([string]$status, [string]$detail) {
    Write-Output (ConvertTo-Json -Compress @{ status = $status; detail = $detail })
}
function Join-Filter($value) { return (@($value) | ForEach-Object { "$_" } | Sort-Object) -join ',' }
# Any difference, including an interface filter or a renamed rule, is drift.
function Test-Managed($rule, $declared) {
    $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule
    $ports = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule
    $address = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule
    $adapter = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule
    return ("$($rule.Enabled)" -eq 'True' -and "$($rule.Direction)" -eq 'Inbound' -and "$($rule.Action)" -eq 'Allow' -and
        "$($rule.Profile)" -eq 'Any' -and "$($rule.EdgeTraversalPolicy)" -eq 'Block' -and $rule.Group -eq $group -and
        $rule.DisplayName -ceq $declared.DisplayName -and
        $app.Program -ieq $program -and "$($ports.Protocol)" -eq $declared.Protocol -and (Join-Filter $ports.LocalPort) -eq "$port" -and
        (Join-Filter $ports.RemotePort) -eq 'Any' -and (Join-Filter $address.LocalAddress) -eq (Join-Filter $localScope) -and
        (Join-Filter $address.RemoteAddress) -eq (Join-Filter $remoteScope) -and (Join-Filter $adapter.InterfaceAlias) -eq 'Any')
}
# Exactly what the prompt creates: its name, this program, inbound.
function Get-PromptRules {
    # -DisplayName and -Direction are different parameter sets: filter after.
    foreach ($rule in @(Get-NetFirewallRule -DisplayName $promptName -ErrorAction SilentlyContinue | Where-Object { "$($_.Direction)" -eq 'Inbound' })) {
        $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule
        if ([Environment]::ExpandEnvironmentVariables("$($app.Program)") -ieq $program) { $rule }
    }
}
function Get-State {
    $missing = @($managed | Where-Object {
        $rule = @(Get-NetFirewallRule -Name $_.Name -ErrorAction SilentlyContinue)
        $rule.Count -ne 1 -or -not (Test-Managed $rule[0] $_)
    })
    return @{ Missing = $missing; Prompt = @(Get-PromptRules) }
}
function Format-Detail($state) {
    $parts = @()
    if ($state.Missing.Count -gt 0) { $parts += 'the attestation canary rules are missing or differ from the declared scope' }
    if ($state.Prompt.Count -gt 0) { $parts += "$($state.Prompt.Count) inbound '$promptName' rule(s) from the Windows prompt remain" }
    return ($parts -join '; ')
}
try {
    $state = Get-State
    if ($mode -eq 'Apply' -and ($state.Missing.Count -gt 0 -or $state.Prompt.Count -gt 0)) {
        if (-not ((@(whoami /groups) -join "`n") -match 'S-1-16-(12288|16384)')) {
            Write-Result 'inspect' 'Open Windows Terminal as Administrator and rerun atyrode apply wsl to place the attestation firewall rules.'
            return
        }
        # Never call it with an empty pipe: it binds its default GetAll set and removes EVERY rule in the store.
        if ($state.Prompt.Count -gt 0) { $state.Prompt | Remove-NetFirewallRule }
        foreach ($rule in $state.Missing) {
            if (@(Get-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue).Count -gt 0) { Remove-NetFirewallRule -Name $rule.Name }
            New-NetFirewallRule -Name $rule.Name -DisplayName $rule.DisplayName -Group $group -Direction Inbound -Action Allow -Enabled True `
                -Profile Any -Program $program -Protocol $rule.Protocol -LocalPort $port -LocalAddress $localScope -RemoteAddress $remoteScope `
                -EdgeTraversalPolicy Block | Out-Null
        }
        $state = Get-State
        if ($state.Missing.Count -gt 0 -or $state.Prompt.Count -gt 0) {
            Write-Result 'blocked' ('Windows did not keep the attestation firewall rules: ' + (Format-Detail $state))
            return
        }
    }
    if ($state.Missing.Count -gt 0 -or $state.Prompt.Count -gt 0) { Write-Result 'change' (Format-Detail $state); return }
    $scope = if ($networkingMode -eq 'mirrored') { 'IPv4 loopback only' } else { 'the local subnet only' }
    Write-Result 'configured' "inbound $port TCP and UDP for powershell.exe from $scope; no prompt-created rules"
} catch {
    Write-Result 'blocked' ('Windows firewall reconciliation failed: ' + $_.Exception.Message)
}
