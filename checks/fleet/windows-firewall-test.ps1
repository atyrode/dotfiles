# Runs wsl-ci-firewall.ps1 against an in-memory rule store that mimics the
# NetSecurity cmdlets it uses. Windows' own enforcement is proven on the PC.
$ErrorActionPreference = 'Stop'
$script = $env:FIREWALL_SCRIPT
$env:SystemRoot = 'C:\Windows'
$program = [IO.Path]::Combine($env:SystemRoot, 'System32\WindowsPowerShell\v1.0\powershell.exe')
$global:Rules = @()
$global:Elevated = $false
$global:Created = 0

function whoami {
    if ($global:Elevated) { 'Mandatory Label\High Mandatory Level    Label            S-1-16-12288' }
    else { 'Mandatory Label\Medium Mandatory Level  Label            S-1-16-8192' }
}
function Get-NetFirewallRule {
    param($Name, $DisplayName, $Direction, $ErrorAction)
    # The real cmdlet: -DisplayName and -Direction are different parameter sets.
    if ($DisplayName -and $Direction) { throw 'Parameter set cannot be resolved using the specified named parameters.' }
    $global:Rules | Where-Object {
        (-not $Name -or $_.Name -eq $Name) -and (-not $DisplayName -or $_.DisplayName -eq $DisplayName) -and
        (-not $Direction -or $_.Direction -eq $Direction)
    }
}
function Get-NetFirewallApplicationFilter { param($AssociatedNetFirewallRule) [pscustomobject]@{ Program = $AssociatedNetFirewallRule.Program } }
function Get-NetFirewallPortFilter {
    param($AssociatedNetFirewallRule)
    [pscustomobject]@{ Protocol = $AssociatedNetFirewallRule.Protocol; LocalPort = $AssociatedNetFirewallRule.LocalPort; RemotePort = $AssociatedNetFirewallRule.RemotePort }
}
function Get-NetFirewallAddressFilter {
    param($AssociatedNetFirewallRule)
    [pscustomobject]@{ LocalAddress = $AssociatedNetFirewallRule.LocalAddress; RemoteAddress = $AssociatedNetFirewallRule.RemoteAddress }
}
function Get-NetFirewallInterfaceFilter { param($AssociatedNetFirewallRule) [pscustomobject]@{ InterfaceAlias = $AssociatedNetFirewallRule.InterfaceAlias } }
function New-NetFirewallRule {
    param($Name, $DisplayName, $Group, $Direction, $Action, $Enabled, $Profile, $Program, $Protocol, $LocalPort, $LocalAddress = 'Any', $RemoteAddress, $EdgeTraversalPolicy)
    if (-not $global:Elevated) { throw 'Access is denied.' }
    # The real cmdlet refuses an IPv6 loopback address in either scope, whatever its spelling.
    foreach ($address in @($LocalAddress) + @($RemoteAddress)) {
        $parsed = $null
        if ([Net.IPAddress]::TryParse(("$address" -replace '/128$', ''), [ref]$parsed) -and $parsed.Equals([Net.IPAddress]::IPv6Loopback)) {
            throw 'An unspecified, multicast, broadcast, or loopback IPv6 address was specified.'
        }
    }
    $global:Created++
    $global:Rules += [pscustomobject]@{
        Name = $Name; DisplayName = $DisplayName; Group = $Group; Direction = "$Direction"; Action = "$Action"; Enabled = "$Enabled"
        Profile = "$Profile"; Program = $Program; Protocol = $Protocol; LocalPort = "$LocalPort"; RemotePort = 'Any'; LocalAddress = @($LocalAddress)
        RemoteAddress = @($RemoteAddress); InterfaceAlias = @('Any'); EdgeTraversalPolicy = "$EdgeTraversalPolicy"
    }
}
function Remove-NetFirewallRule {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, $Name)
    end {
        if (-not $InputObject -and -not $Name) { throw 'Parameter set cannot be resolved using the specified named parameters.' }
    }
    process {
        if (-not $global:Elevated) { throw 'Access is denied.' }
        $target = if ($InputObject) { $InputObject.Name } else { $Name }
        $global:Rules = @($global:Rules | Where-Object { $_.Name -ne $target })
    }
}
function Add-Prompt([string]$name, [string]$action, [string]$protocol, [string]$path, [string]$direction = 'Inbound') {
    $global:Rules += [pscustomobject]@{
        Name = "{$([guid]::NewGuid())}"; DisplayName = $name; Group = ''; Direction = $direction; Action = $action; Enabled = 'True'
        Profile = 'Public'; Program = $path; Protocol = $protocol; LocalPort = 'Any'; RemotePort = 'Any'; LocalAddress = 'Any'
        RemoteAddress = 'Any'; InterfaceAlias = @('Any'); EdgeTraversalPolicy = 'Block'
    }
}
function Invoke-Firewall([string]$m, [string]$network = 'nat') {
    $mode = $m
    $networkingMode = $network
    $port = 45938
    $output = @(. $script)
    if ($output.Count -ne 1) { throw "expected one result line, got: $output" }
    return ($output[0] | ConvertFrom-Json)
}
function Assert($condition, [string]$message) { if (-not $condition) { throw "FAILED: $message" } }

# What the Windows prompt leaves, plus rules that must never be touched.
Add-Prompt 'Windows PowerShell 5.1' 'Allow' 'TCP' $program
Add-Prompt 'Windows PowerShell 5.1' 'Allow' 'UDP' $program
Add-Prompt 'Windows PowerShell 5.1' 'Block' 'TCP' $program
Add-Prompt 'Windows PowerShell 5.1' 'Allow' 'TCP' 'C:\Other\powershell.exe'
Add-Prompt 'Windows PowerShell 5.1' 'Allow' 'TCP' $program 'Outbound'
Add-Prompt 'Windows PowerShell ISE' 'Allow' 'TCP' $program
$untouched = 3

$plan = Invoke-Firewall 'Plan'
Assert ($plan.status -eq 'change' -and $plan.detail -match '3 inbound') "plan reports the missing rules and the three prompt rules: $($plan.detail)"
$apply = Invoke-Firewall 'Apply'
Assert ($apply.status -eq 'inspect') 'an unelevated apply only reports'
Assert ($global:Rules.Count -eq 6 -and $global:Created -eq 0) 'an unelevated apply changes nothing'

$global:Elevated = $true
$apply = Invoke-Firewall 'Apply'
Assert ($apply.status -eq 'configured') "elevated apply converges: $($apply.detail)"
Assert ($global:Rules.Count -eq $untouched + 2) 'prompt rules gone, one rule per protocol added, unrelated rules kept'
foreach ($rule in @($global:Rules | Where-Object { $_.Group -eq 'atyrode' })) {
    Assert ($rule.Program -eq $program -and $rule.Direction -eq 'Inbound' -and $rule.Action -eq 'Allow' -and $rule.Enabled -eq 'True') "$($rule.Name) is an enabled inbound allow for powershell.exe"
    Assert ($rule.LocalPort -eq '45938' -and $rule.RemotePort -eq 'Any' -and $rule.Profile -eq 'Any' -and $rule.EdgeTraversalPolicy -eq 'Block') "$($rule.Name) names one port and no edge traversal"
    Assert ($rule.RemoteAddress -eq 'LocalSubnet' -and ($rule.InterfaceAlias -join ',') -eq 'Any') "$($rule.Name) is scoped to the local subnet, with no interface filter"
}
Assert ((@($global:Rules | Where-Object { $_.Group -eq 'atyrode' } | ForEach-Object { $_.Protocol } | Sort-Object) -join ',') -eq 'TCP,UDP') 'one TCP and one UDP rule'
Assert (@($global:Rules | Where-Object { $_.DisplayName -eq 'Windows PowerShell 5.1' }).Count -eq 2) 'only the other program and the outbound rule keep the prompt name'

$created = $global:Created
Assert ((Invoke-Firewall 'Apply').status -eq 'configured' -and $global:Created -eq $created) 'a second apply changes nothing'
Assert ((Invoke-Firewall 'Plan').status -eq 'configured') 'plan agrees'
Assert (@($global:Rules | Where-Object { $_.Group -eq 'atyrode' } | Where-Object { ($_.LocalAddress -join ',') -ne 'Any' }).Count -eq 0) 'NAT rules name no local address'

# Drift is fixed, and a Block left by a later Cancel is removed.
($global:Rules | Where-Object { $_.Name -eq 'atyrode-wsl-ci-canary-udp' }).LocalPort = 'Any'
Add-Prompt 'Windows PowerShell 5.1' 'Block' 'UDP' $program
Assert ((Invoke-Firewall 'Plan').status -eq 'change') 'drift and a new Block are seen'
Assert ((Invoke-Firewall 'Apply').status -eq 'configured') 'drift is fixed'
$udp = @($global:Rules | Where-Object { $_.Name -eq 'atyrode-wsl-ci-canary-udp' })
Assert ($udp.Count -eq 1 -and $udp[0].LocalPort -eq '45938') 'the drifted rule was replaced, not duplicated'
Assert (@($global:Rules | Where-Object { $_.Action -eq 'Block' -and $_.Program -eq $program }).Count -eq 0) 'the new Block is gone'

# An interface filter, a renamed rule, a widened remote scope or a disabled rule are drift.
foreach ($drift in @(
        @{ Field = 'InterfaceAlias'; Value = @('vEthernet (WSL)') },
        @{ Field = 'DisplayName'; Value = 'Renamed canary rule' },
        @{ Field = 'RemoteAddress'; Value = 'Any' },
        @{ Field = 'Enabled'; Value = 'False' })) {
    ($global:Rules | Where-Object { $_.Name -eq 'atyrode-wsl-ci-canary-tcp' })."$($drift.Field)" = $drift.Value
    Assert ((Invoke-Firewall 'Plan').status -eq 'change') "$($drift.Field) drift is seen"
    Assert ((Invoke-Firewall 'Apply').status -eq 'configured') "$($drift.Field) drift is repaired"
    $tcp = @($global:Rules | Where-Object { $_.Name -eq 'atyrode-wsl-ci-canary-tcp' })
    Assert ($tcp.Count -eq 1 -and ($tcp[0].InterfaceAlias -join ',') -eq 'Any' -and $tcp[0].DisplayName -eq 'Atyrode WSL CI attestation canary (TCP)') "$($drift.Field) rule was replaced with the declared shape"
}
Assert ($global:Rules.Count -eq $untouched + 2) 'repairs never duplicate or drop rules'

# Mirrored: the same rules are re-scoped to IPv4 loopback on both ends, and the NAT scope is drift.
Assert ((Invoke-Firewall 'Plan' 'mirrored').status -eq 'change') 'switching to mirrored is a change of the rule scope'
$mirrored = Invoke-Firewall 'Apply' 'mirrored'
Assert ($mirrored.status -eq 'configured') "mirrored apply converges: $($mirrored.status) $($mirrored.detail)"
foreach ($rule in @($global:Rules | Where-Object { $_.Group -eq 'atyrode' })) {
    Assert ((@($rule.LocalAddress) -join ',') -eq '127.0.0.1') "$($rule.Name) listens on IPv4 loopback only"
    Assert ((@($rule.RemoteAddress) -join ',') -eq '127.0.0.1') "$($rule.Name) admits IPv4 loopback only, not the subnet"
}
Assert ((Invoke-Firewall 'Plan' 'mirrored').status -eq 'configured') 'mirrored plan agrees'
Assert ((Invoke-Firewall 'Plan' 'nat').status -eq 'change') 'the way back to NAT is a change too'
Assert ((Invoke-Firewall 'Apply' 'nat').status -eq 'configured' -and $global:Rules.Count -eq $untouched + 2) 'NAT scope restored'
Write-Output 'PASS: the firewall script converges, is idempotent and touches only its own and the prompt-created rules'
