# Runs pkgs/atyrode/windows/wsl-ci-firewall.ps1 against the real NetSecurity
# cmdlets, as an elevated Windows PowerShell 5.1 (a GitHub Windows runner). It
# goes through the same encoded command the CLI sends over WSL interop.
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..\..\pkgs\atyrode\windows\wsl-ci-firewall.ps1'
$program = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$port = 45938
$prompt = 'Windows PowerShell 5.1'
$names = 'atyrode-wsl-ci-canary-tcp', 'atyrode-wsl-ci-canary-udp'
$planted = 'atyrode-test-prompt-allow-tcp', 'atyrode-test-prompt-allow-udp', 'atyrode-test-prompt-block'
$kept = 'atyrode-test-other-program', 'atyrode-test-outbound', 'atyrode-test-unrelated'

function Assert([bool]$condition, [string]$message) { if (-not $condition) { throw "FAILED: $message" } }
function Get-Rules([string[]]$name) { @(Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue) }
function Remove-All {
    $all = @(Get-Rules ($names + $planted + $kept))
    if ($all.Count -gt 0) { $all | Remove-NetFirewallRule }
}
function Invoke-Firewall([string]$mode, [string]$network = 'nat') {
    $text = "`$mode='$mode'; `$port=$port; `$networkingMode='$network';`n" + [IO.File]::ReadAllText($script)
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($text))
    $lines = @(& powershell.exe -NoProfile -NonInteractive -EncodedCommand $encoded 2>$null)
    Assert ($lines.Count -eq 1) "one result line, got: $lines"
    return ($lines[0] | ConvertFrom-Json)
}
function Add-Prompt([string]$name, [string]$action, [string]$protocol, [string]$path, [string]$direction) {
    New-NetFirewallRule -Name $name -DisplayName $prompt -Direction $direction -Action $action -Program $path `
        -Protocol $protocol -Profile Public | Out-Null
}
function Assert-Managed([string]$local = 'Any', [string]$remote = 'LocalSubnet') {
    foreach ($definition in @(@('atyrode-wsl-ci-canary-tcp', 'TCP'), @('atyrode-wsl-ci-canary-udp', 'UDP'))) {
        $rule = @(Get-Rules $definition[0])
        Assert ($rule.Count -eq 1) "$($definition[0]) exists once"
        $rule = $rule[0]
        $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule
        $ports = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule
        $address = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule
        $adapter = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule
        Assert ($rule.DisplayName -ceq "Atyrode WSL CI attestation canary ($($definition[1]))") "$($rule.Name) display name"
        Assert ("$($rule.Enabled)" -eq 'True' -and "$($rule.Direction)" -eq 'Inbound' -and "$($rule.Action)" -eq 'Allow') "$($rule.Name) is an enabled inbound allow"
        Assert ($rule.Group -eq 'atyrode' -and "$($rule.Profile)" -eq 'Any' -and "$($rule.EdgeTraversalPolicy)" -eq 'Block') "$($rule.Name) group, profile and edge traversal"
        Assert ($app.Program -ieq $program) "$($rule.Name) program is $program, got $($app.Program)"
        Assert ("$($ports.Protocol)" -eq $definition[1] -and "$($ports.LocalPort)" -eq "$port" -and "$($ports.RemotePort)" -eq 'Any') "$($rule.Name) protocol and ports"
        Assert ("$($address.LocalAddress)" -eq $local -and "$($address.RemoteAddress)" -eq $remote) "$($rule.Name) addresses: $($address.LocalAddress) / $($address.RemoteAddress)"
        Assert ("$($adapter.InterfaceAlias)" -eq 'Any') "$($rule.Name) has no interface filter"
    }
}

try {
    Remove-All
    Assert (@(Get-NetFirewallRule -DisplayName $prompt -ErrorAction SilentlyContinue | Where-Object { $_.Direction -eq 'Inbound' }).Count -eq 0) 'the runner starts with no prompt rules'

    $plan = Invoke-Firewall 'Plan'
    Assert ($plan.status -eq 'change') "a clean machine plans a change: $($plan.status) $($plan.detail)"

    Add-Prompt $planted[0] 'Allow' 'TCP' $program 'Inbound'
    Add-Prompt $planted[1] 'Allow' 'UDP' $program 'Inbound'
    Add-Prompt $planted[2] 'Block' 'TCP' $program 'Inbound'
    Add-Prompt $kept[0] 'Allow' 'TCP' (Join-Path $env:SystemRoot 'System32\notepad.exe') 'Inbound'
    Add-Prompt $kept[1] 'Allow' 'TCP' $program 'Outbound'
    New-NetFirewallRule -Name $kept[2] -DisplayName 'atyrode test unrelated' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 45999 | Out-Null

    $plan = Invoke-Firewall 'Plan'
    Assert ($plan.status -eq 'change' -and $plan.detail -match '3 inbound') "plan sees the three planted prompt rules: $($plan.detail)"
    Assert ((Get-Rules ($planted + $kept)).Count -eq 6) 'plan changes nothing'

    $apply = Invoke-Firewall 'Apply'
    Assert ($apply.status -eq 'configured') "apply converges: $($apply.status) $($apply.detail)"
    Assert ((Get-Rules $planted).Count -eq 0) 'apply removed exactly the planted prompt rules'
    Assert ((Get-Rules $kept).Count -eq 3) 'apply kept the other-program, outbound and unrelated rules'
    Assert ((Get-Rules $names).Count -eq 2) 'two managed rules'
    Assert-Managed
    Assert ((Invoke-Firewall 'Plan').status -eq 'configured') 'plan agrees'

    # A second apply must not touch the rules: a marker survives only if they are not recreated.
    Get-Rules $names | Set-NetFirewallRule -Description 'untouched'
    Assert ((Invoke-Firewall 'Apply').status -eq 'configured') 'second apply'
    Assert (@(Get-Rules $names | Where-Object { $_.Description -eq 'untouched' }).Count -eq 2) 'second apply is a no-op'

    # Drift is repaired by replacing the rule.
    Set-NetFirewallRule -Name $names[0] -LocalPort 45999
    Set-NetFirewallRule -Name $names[1] -NewDisplayName 'renamed'
    Assert ((Invoke-Firewall 'Plan').status -eq 'change') 'port and name drift are seen'
    Assert ((Invoke-Firewall 'Apply').status -eq 'configured') 'drift is repaired'
    Assert-Managed
    Assert ((Get-Rules $kept).Count -eq 3) 'repair kept the other rules'

    # Mirrored: the same rules move to IPv4 loopback on both ends. The real store rejects an
    # IPv6 loopback scope, so this is where a ::1 in the declared scope fails.
    Assert ((Invoke-Firewall 'Plan' 'mirrored').status -eq 'change') 'the mirrored scope is a change'
    $mirrored = Invoke-Firewall 'Apply' 'mirrored'
    Assert ($mirrored.status -eq 'configured') "mirrored apply converges: $($mirrored.status) $($mirrored.detail)"
    Assert-Managed '127.0.0.1' '127.0.0.1'
    Assert ((Invoke-Firewall 'Plan' 'mirrored').status -eq 'configured') 'mirrored plan agrees'
    Assert ((Invoke-Firewall 'Apply' 'nat').status -eq 'configured') 'the way back to NAT converges'
    Assert-Managed
    Write-Output 'PASS: the firewall script converges against the real NetSecurity cmdlets'
} finally {
    Remove-All
}
