# Runs the real wsl-config.ps1 against files in a temporary directory.
# Windows only decides where the file is (a profile directory); nothing else of
# it is Windows-specific.
$ErrorActionPreference = 'Stop'
$script = $env:WSL_CONFIG_SCRIPT
$dir = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
# Stand-ins for the Hyper-V firewall cmdlets (Windows only): a healthy VM unless a test changes it.
$global:HvInbound = 'Block'; $global:HvRules = @(); $global:HvUnreadable = $false
function Get-NetFirewallHyperVVMSetting {
    param($Name, $PolicyStore, $ErrorAction)
    if ($global:HvUnreadable) { throw 'Access is denied.' }
    [pscustomobject]@{ Enabled = 'True'; DefaultInboundAction = $global:HvInbound }
}
$global:HvRulesUnreadable = $false
function Get-NetFirewallHyperVRule {
    param($VMCreatorId, $PolicyStore, $ErrorAction)
    if ($global:HvRulesUnreadable) { throw 'The rule store is unavailable.' }
    $global:HvRules
}
function Invoke-Config([string]$runMode, [string]$declaredMode, [string]$path) {
    $mode = $runMode; $networkingMode = $declaredMode; $configPath = $path
    $line = @(. $script)
    if ($line.Count -ne 1) { throw "expected one result line, got $($line.Count): $line" }
    return ($line[0] | ConvertFrom-Json)
}
function Assert-Equal($actual, $expected, [string]$what) {
    if ($actual -cne $expected) { throw "$what`: expected [$expected], got [$actual]" }
}
function Read-Raw([string]$path) { return [IO.File]::ReadAllText($path) }
try {
    # No file: Plan reports a change and writes nothing; Apply creates exactly the declared keys.
    $path = Join-Path $dir 'absent.wslconfig'
    Assert-Equal (Invoke-Config 'Plan' 'mirrored' $path).status 'change' 'absent plan'
    if (Test-Path $path) { throw 'Plan created the file' }
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'absent apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`r`nnetworkingMode=mirrored`r`nfirewall=true`r`n" 'absent content'
    if (Test-Path ($path + '.atyrode-bak')) { throw 'a backup of a file that did not exist' }
    # Converged is idempotent: no rewrite.
    $stamp = (Get-Item $path).LastWriteTimeUtc
    Start-Sleep -Milliseconds 50
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'idempotent apply'
    Assert-Equal (Get-Item $path).LastWriteTimeUtc $stamp 'idempotent write time'

    # Other sections, other keys, comments, blank lines and LF endings survive; the
    # wrong value is replaced in place, a duplicate dropped, and the original is kept once.
    $path = Join-Path $dir 'mixed.wslconfig'
    $original = "# mine`n[wsl2]`nmemory=24GB`nnetworkingMode = NAT # was`nprocessors=8`nnetworkingmode=nat`n`n[experimental]`nautoMemoryReclaim=gradual`n[wsl2]`nswap=0`n"
    [IO.File]::WriteAllText($path, $original, (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'mixed plan'
    if ($plan.detail -notmatch 'networkingMode is set 2 times' -or $plan.detail -notmatch 'firewall is not set') { throw "mixed plan detail: $($plan.detail)" }
    Assert-Equal (Read-Raw $path) $original 'Plan left the file alone'
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'mixed apply'
    Assert-Equal (Read-Raw $path) "# mine`n[wsl2]`nfirewall=true`nmemory=24GB`nnetworkingMode=mirrored`nprocessors=8`n`n[experimental]`nautoMemoryReclaim=gradual`n[wsl2]`nswap=0`n" 'mixed content'
    Assert-Equal (Read-Raw ($path + '.atyrode-bak')) $original 'backup'
    # The way back: declaring nat rewrites the value and keeps the rest.
    Assert-Equal (Invoke-Config 'Apply' 'nat' $path).status 'configured' 'back to nat'
    if ((Read-Raw $path) -notmatch 'networkingMode=nat') { throw 'nat not written' }
    Assert-Equal (Read-Raw ($path + '.atyrode-bak')) $original 'backup kept once'

    # A file without a [wsl2] section gets one appended after a blank line, in its CRLF style.
    $path = Join-Path $dir 'nowsl2.wslconfig'
    [IO.File]::WriteAllText($path, "[experimental]`r`nsparseVhd=true", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'no section apply'
    # The file ended without a newline and still does; nothing else about it changed.
    Assert-Equal (Read-Raw $path) "[experimental]`r`nsparseVhd=true`r`n`r`n[wsl2]`r`nnetworkingMode=mirrored`r`nfirewall=true" 'no section content'

    # A key outside [wsl2] is not the setting; firewall=false is drift.
    $path = Join-Path $dir 'outside.wslconfig'
    [IO.File]::WriteAllText($path, "networkingMode=mirrored`r`n[wsl2]`r`nfirewall=false`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'outside plan'
    if ($plan.detail -notmatch 'networkingMode is not set' -or $plan.detail -notmatch 'firewall is false') { throw "outside detail: $($plan.detail)" }

    # Mixed line endings are kept per line; new lines take the first ending seen.
    $path = Join-Path $dir 'mixed-endings.wslconfig'
    [IO.File]::WriteAllText($path, "[wsl2]`r`nmemory=1GB`nnetworkingMode=nat`r`nprocessors=2`n", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'mixed endings apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`r`nfirewall=true`r`nmemory=1GB`nnetworkingMode=mirrored`r`nprocessors=2`n" 'mixed endings content'

    # hostAddressLoopback=true in [experimental] is drift and is removed with only that line.
    $path = Join-Path $dir 'loopback.wslconfig'
    [IO.File]::WriteAllText($path, "[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n[experimental]`nhostAddressLoopback=true`nsparseVhd=true`n", (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'loopback plan'
    if ($plan.detail -notmatch 'hostAddressLoopback') { throw "loopback detail: $($plan.detail)" }
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'loopback apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n[experimental]`nsparseVhd=true`n" 'loopback content'

    # The result carries the file's modification time (Unix seconds), so the caller can tell whether
    # it changed after the VM started.
    $result = Invoke-Config 'Plan' 'mirrored' $path
    if ($result.modified -lt 1700000000) { throw "modified is not a Unix time: $($result.modified)" }

    # Mirrored networking relies on the Hyper-V firewall: a VM that accepts inbound traffic blocks
    # the item and nothing is written; NAT does not look; a setting this token cannot read is inspect.
    $path = Join-Path $dir 'hyperv.wslconfig'
    $global:HvInbound = 'Allow'
    $result = Invoke-Config 'Apply' 'mirrored' $path
    Assert-Equal $result.status 'blocked' 'inbound Allow blocks'
    if ($result.detail -notmatch 'default inbound action is Allow') { throw "hyper-v detail: $($result.detail)" }
    if (Test-Path $path) { throw 'wrote .wslconfig although the Hyper-V firewall allows inbound' }
    Assert-Equal (Invoke-Config 'Apply' 'nat' $path).status 'configured' 'NAT does not consult the Hyper-V firewall'
    Remove-Item $path
    $global:HvInbound = 'Block'
    $global:HvRules = @([pscustomobject]@{ Direction = 'Inbound'; Action = 'Allow'; Enabled = 'True'; DisplayName = 'open to the LAN' })
    $result = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $result.status 'blocked' 'inbound Allow rule blocks'
    if ($result.detail -notmatch 'open to the LAN') { throw "rule detail: $($result.detail)" }
    $global:HvRules = @([pscustomobject]@{ Direction = 'Inbound'; Action = 'Allow'; Enabled = 'False'; DisplayName = 'disabled' }, [pscustomobject]@{ Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; DisplayName = 'outbound' })
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'disabled and outbound rules are harmless'
    $global:HvUnreadable = $true
    $result = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $result.status 'inspect' 'unreadable Hyper-V firewall is inspect'
    if ($result.detail -notmatch 'Administrator') { throw "inspect detail: $($result.detail)" }
    $global:HvUnreadable = $false

    # The values are read as WSL reads them: quotes and trailing comments do not hide
    # hostAddressLoopback, and a correct value with a comment or quotes is left untouched.
    $path = Join-Path $dir 'values.wslconfig'
    $original = "[wsl2]`nnetworkingMode = `"mirrored`" # why`nfirewall=`"true`"`n[experimental]`nhostAddressLoopback = true # old`nsparseVhd=true`n"
    [IO.File]::WriteAllText($path, $original, (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'commented loopback is drift'
    if ($plan.detail -notmatch 'hostAddressLoopback' -or $plan.detail -match 'networkingMode') { throw "values detail: $($plan.detail)" }
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'values apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`nnetworkingMode = `"mirrored`" # why`nfirewall=`"true`"`n[experimental]`nsparseVhd=true`n" 'values content: only the loopback line goes'
    $path = Join-Path $dir 'values2.wslconfig'
    [IO.File]::WriteAllText($path, "[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n[experimental]`nhostAddressLoopback=`"true`"`nhostAddressLoopback=false`n", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'quoted loopback apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n[experimental]`nhostAddressLoopback=false`n" 'quoted loopback removed, false kept'

    # The [experimental] alias of a managed key: WSL takes the first occurrence in the file, so a
    # legacy networkingMode=nat before [wsl2] overrides it. The alias goes, [wsl2] keeps one line.
    $path = Join-Path $dir 'alias.wslconfig'
    [IO.File]::WriteAllText($path, "[experimental]`nnetworkingMode=nat`nsparseVhd=true`n[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n", (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'alias is drift'
    if ($plan.detail -notmatch 'networkingMode is also set in \[experimental\]') { throw "alias detail: $($plan.detail)" }
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'alias apply'
    Assert-Equal (Read-Raw $path) "[experimental]`nsparseVhd=true`n[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n" 'alias removed'
    $path = Join-Path $dir 'alias-only.wslconfig'
    [IO.File]::WriteAllText($path, "[experimental]`nnetworkingMode=mirrored`nfirewall=true`n", (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'alias-only plan'
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'alias-only apply'
    Assert-Equal (Read-Raw $path) "[experimental]`n`n[wsl2]`nnetworkingMode=mirrored`nfirewall=true`n" 'alias-only moved to [wsl2]'

    # A file that ends with the [wsl2] header and no newline: the keys go on their own lines
    # and the file still ends without one.
    $path = Join-Path $dir 'header-last.wslconfig'
    [IO.File]::WriteAllText($path, "[wsl2]", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'header last apply'
    Assert-Equal (Read-Raw $path) "[wsl2]`r`nnetworkingMode=mirrored`r`nfirewall=true" 'header last content'
    [IO.File]::WriteAllText($path, "x=1`n[wsl2]`nmemory=1GB", (New-Object System.Text.UTF8Encoding($false)))
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $path).status 'configured' 'header then key, no newline'
    Assert-Equal (Read-Raw $path) "x=1`n[wsl2]`nnetworkingMode=mirrored`nfirewall=true`nmemory=1GB" 'header then key content'

    # WSL's own inbound Allow rules (ICMP errors, mDNS) are not holes; the same names with another
    # protocol or scope, and any other allow (a local-subnet rule, a TCP rule), are.
    $path = Join-Path $dir 'stock.wslconfig'
    function New-HvRule($name, $display, $protocol, $addresses, $ports = @()) {
        [pscustomobject]@{ Name = $name; DisplayName = $display; Direction = 'Inbound'; Action = 'Allow'; Enabled = 'True'; Protocol = $protocol; LocalAddresses = $addresses; LocalPorts = $ports }
    }
    $mdns4 = (224, 0, 0, 251) -join '.'
    $id = '40e0ac32-46a5-438a-a0b2-2b479e8f2e90'
    $stock = @(
        (New-HvRule "WslCore-Allow-Inbound-ICMPv6-1-$id" 'WslCore Inbound ICMPv6 Default Allow Rule' 'ICMPv6' @()),
        (New-HvRule "WslCore-Allow-Inbound-ICMPv4-1-$id" 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @()),
        (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv4-1-$id" 'WslCore Inbound IPv4 mDNS Default Allow Rule' 'UDP' @($mdns4)),
        (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv6-1-$id" 'WslCore Inbound IPv6 mDNS Default Allow Rule' 'UDP' @('ff02::fb'))
    )
    # Ports as WSL sets them, or omitted when it had to retry without them (a Windows bug), are both stock.
    $global:HvRules = $stock + @(
        (New-HvRule "WslCore-Allow-Inbound-ICMPv4-1-$id" 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @() @('3', '11')),
        (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv4-1-$id" 'WslCore Inbound IPv4 mDNS Default Allow Rule' 'UDP' @($mdns4) @('5353')))
    $result = Invoke-Config 'Apply' 'mirrored' $path
    Assert-Equal $result.status 'configured' "stock rules with their ports are not blocked: $($result.detail)"
    Remove-Item $path
    $global:HvRules = $stock
    $result = Invoke-Config 'Apply' 'mirrored' $path
    Assert-Equal $result.status 'configured' "a stock WSL install is not blocked: $($result.detail)"
    Remove-Item $path
    foreach ($bad in @(
            (New-HvRule "WslCore-Allow-Inbound-ICMPv4-1-$id" 'WslCore Inbound ICMPv4 Default Allow Rule' 'TCP' @()),
            (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv4-1-$id" 'WslCore Inbound IPv4 mDNS Default Allow Rule' 'UDP' @($mdns4, $mdns4 -replace '251$', '7')),
            (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv4-1-$id" 'WslCore Inbound IPv4 mDNS Default Allow Rule' 'UDP' @()),
            (New-HvRule "WslCore-Allow-Inbound-ICMPv4-1-$id-extra" 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @()),
            (New-HvRule 'WslCore-Allow-Inbound-ICMPv4-1-0c4b7e1e-2f3a-4d3b-9c55-0a1b2c3d4e5f' 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @()),
            (New-HvRule "WslCore-Allow-Inbound-ICMPv4-1-$id" 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @() @('3', '8')),
            (New-HvRule "WslCore-Allow-Inbound-mDNS-IPv6-1-$id" 'WslCore Inbound IPv6 mDNS Default Allow Rule' 'UDP' @('ff02::fb') @('5353', '22')),
            (New-HvRule "WslCore-LocalSubnet-Allow-Rule-1-$id" 'WslCore LocalSubnet Allow Rule' $null @()),
            (New-HvRule 'someone-elses-rule' 'WslCore Inbound ICMPv4 Default Allow Rule' 'ICMPv4' @()))) {
        $global:HvRules = $stock + @($bad)
        $result = Invoke-Config 'Plan' 'mirrored' $path
        Assert-Equal $result.status 'blocked' "not a stock rule: $($bad.Name) $($bad.Protocol) $($bad.LocalAddresses -join ',')"
        if ($result.detail -notmatch 'beyond WSL') { throw "stock detail: $($result.detail)" }
    }
    $global:HvRules = @()

    # A violation the VM setting proves is not forgotten when the rules cannot be listed afterwards;
    # a clean setting with unreadable rules is only unverified.
    $path = Join-Path $dir 'partial.wslconfig'
    $global:HvRulesUnreadable = $true
    $global:HvInbound = 'Allow'
    $result = Invoke-Config 'Apply' 'mirrored' $path
    Assert-Equal $result.status 'blocked' 'a proven violation stays blocked when the rules are unreadable'
    if ($result.detail -notmatch 'default inbound action is Allow' -or (Test-Path $path)) { throw "partial detail: $($result.detail)" }
    $global:HvInbound = 'Block'
    $result = Invoke-Config 'Apply' 'mirrored' $path
    Assert-Equal $result.status 'inspect' 'a clean setting with unreadable rules is inspect'
    if ($result.detail -notmatch 'rules of the WSL VM could not be read') { throw "partial inspect detail: $($result.detail)" }
    $global:HvRulesUnreadable = $false
    Remove-Item $path -ErrorAction SilentlyContinue

    # An unwritable location is blocked, not silently ignored.
    $locked = Join-Path $dir 'missing-directory/.wslconfig'
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $locked).status 'blocked' 'blocked apply'
    Write-Output 'PASS: wsl-config.ps1 reconciles only networkingMode and firewall in [wsl2]'
} finally {
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
}
