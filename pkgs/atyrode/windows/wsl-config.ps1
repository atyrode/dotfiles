# Run by `atyrode windows plan|apply` through WSL interop; the launcher sets
# $mode ('Plan' or 'Apply') and $networkingMode ('mirrored' or 'nat'), and a
# test may set $configPath. Prints one JSON line {status, detail}: configured,
# change, inspect (the Hyper-V firewall could not be read without the
# Administrator token) or blocked. It never prompts; the file is in the profile
# of the user whose distro this is, so writing it needs no elevation.
#
# It owns two keys of the [wsl2] section of %UserProfile%\.wslconfig and nothing
# else; every other line, section, comment and the file's line endings are kept:
#  - networkingMode: how the VM is networked (see fleet/machines/wsl/address.nix);
#  - firewall=true: the Hyper-V firewall that filters the VM's traffic stays on
#    (its default; pinned because the CI isolation argument leans on it);
#  - [experimental] hostAddressLoopback=true is removed: it would let the guest
#    reach Windows through the host's own address;
#  - WSL reads each of the two keys from [wsl2] or from [experimental] (the first
#    occurrence in the file wins), so the alias is reconciled too, and values are
#    read as WSL reads them (quotes, trailing comments).
# Under mirrored networking the guest shares the host's addresses, and what keeps
# the LAN away from its listeners is the Hyper-V firewall that filters the VM. It
# is read, never changed: enabled, inbound default Block, and no enabled inbound
# Allow rule for the WSL VM creator but the platform defaults WSL itself installs
# (ICMP error replies and mDNS, matched by exact name, display name, protocol and scope). A violation is blocked and nothing is written;
# a setting this token cannot read is inspect (the guest's own input drop on its
# uplink stays as the second barrier).
# WSL reads the file only when the VM starts, so a change takes effect after
# `wsl --shutdown`. This cannot do that itself (it would stop the session that
# is running the apply); the caller reports the restart.
$ErrorActionPreference = 'Stop'
if (-not $configPath) { $configPath = [IO.Path]::Combine($env:USERPROFILE, '.wslconfig') }
$declared = [ordered]@{ networkingMode = $networkingMode; firewall = 'true' }
$vmCreator = '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}'
# `modified` (Unix seconds) lets the caller tell whether the file changed after the VM started.
function Write-Result([string]$status, [string]$detail) {
    $result = @{ status = $status; detail = $detail }
    if (Test-Path -LiteralPath $configPath) {
        $result.modified = [DateTimeOffset]::new((Get-Item -LiteralPath $configPath).LastWriteTimeUtc).ToUnixTimeSeconds()
    }
    Write-Output (ConvertTo-Json -Compress $result)
}
# The inbound Allow rules WSL installs itself with the Hyper-V firewall (WslCoreFirewallSupport.cpp):
# ICMP error replies and mDNS to its multicast groups. Each is named prefix + the VM creator GUID WSL
# registers under, and carries a fixed protocol, local ports (when the platform could set them: it
# retries without ports, so an omitted list is accepted, an unexpected one is not) and, for mDNS, its
# multicast group as the local address. Matched exactly, never by prefix alone: anything else that
# allows inbound traffic to the VM is a hole.
# (The group address is spelled as octets: the repository holds no address literals.)
$mdns4 = (224, 0, 0, 251) -join '.'
$creatorGuid = $vmCreator.Trim('{', '}')
$stockRules = @(
    @{ Prefix = 'WslCore-Allow-Inbound-ICMPv6-1-'; Display = 'WslCore Inbound ICMPv6 Default Allow Rule'; Protocol = @('ICMPv6', '58'); Ports = @('135', '136', '1', '3'); Address = $null },
    @{ Prefix = 'WslCore-Allow-Inbound-ICMPv4-1-'; Display = 'WslCore Inbound ICMPv4 Default Allow Rule'; Protocol = @('ICMPv4', '1'); Ports = @('3', '11'); Address = $null },
    @{ Prefix = 'WslCore-Allow-Inbound-mDNS-IPv4-1-'; Display = 'WslCore Inbound IPv4 mDNS Default Allow Rule'; Protocol = @('UDP', '17'); Ports = @('5353'); Address = $mdns4 },
    @{ Prefix = 'WslCore-Allow-Inbound-mDNS-IPv6-1-'; Display = 'WslCore Inbound IPv6 mDNS Default Allow Rule'; Protocol = @('UDP', '17'); Ports = @('5353'); Address = 'ff02::fb' }
)
function Test-StockRule($rule) {
    foreach ($stock in $stockRules) {
        if (("$($rule.Name)" -ine ($stock.Prefix + $creatorGuid)) -or ("$($rule.DisplayName)" -cne $stock.Display)) { continue }
        if ($stock.Protocol -notcontains "$($rule.Protocol)") { return $false }
        $ports = @(@($rule.LocalPorts) | ForEach-Object { "$_" } | Where-Object { $_ -ne '' -and $_ -ne 'Any' })
        foreach ($port in $ports) { if ($stock.Ports -notcontains $port) { return $false } }
        if ($stock.Address) {
            $local = @(@($rule.LocalAddresses) | ForEach-Object { "$_" } | Where-Object { $_ -ne '' })
            if ($local.Count -ne 1 -or $local[0] -ine $stock.Address) { return $false }
        }
        return $true
    }
    return $false
}
# ok, bad (with the reasons) or unknown (the cmdlets are missing or refuse this token). What the VM
# setting shows is judged first and on its own: a violation it proves stays bad even when the rules
# cannot be listed afterwards.
function Get-HyperVFirewall {
    $reasons = @()
    try {
        $setting = Get-NetFirewallHyperVVMSetting -Name $vmCreator -PolicyStore ActiveStore -ErrorAction Stop
    } catch {
        return @{ State = 'unknown'; Reasons = @("the Hyper-V firewall of the WSL VM could not be read: $($_.Exception.Message)") }
    }
    if ("$($setting.Enabled)" -ne 'True') { $reasons += "the Hyper-V firewall is not enabled for the WSL VM ($($setting.Enabled))" }
    if ("$($setting.DefaultInboundAction)" -ne 'Block') { $reasons += "the WSL VM's default inbound action is $($setting.DefaultInboundAction), not Block" }
    try {
        $allow = @(Get-NetFirewallHyperVRule -VMCreatorId $vmCreator -PolicyStore ActiveStore -ErrorAction Stop |
            Where-Object { "$($_.Direction)" -eq 'Inbound' -and "$($_.Action)" -eq 'Allow' -and "$($_.Enabled)" -eq 'True' } |
            Where-Object { -not (Test-StockRule $_) })
    } catch {
        if ($reasons.Count -gt 0) { return @{ State = 'bad'; Reasons = $reasons } }
        return @{ State = 'unknown'; Reasons = @("the Hyper-V firewall rules of the WSL VM could not be read: $($_.Exception.Message)") }
    }
    if ($allow.Count -gt 0) { $reasons += "$($allow.Count) enabled inbound Allow Hyper-V rule(s) for the WSL VM beyond WSL's own defaults: $((@($allow | ForEach-Object { $_.DisplayName })) -join ', ')" }
    if ($reasons.Count -gt 0) { return @{ State = 'bad'; Reasons = $reasons } }
    return @{ State = 'ok'; Reasons = @() }
}
# Each line keeps its own terminator (T text, E terminator) so that mixed endings and a
# missing final newline survive an edit. New lines take the file's first terminator.
function Read-Config {
    $text = ''
    if (Test-Path -LiteralPath $configPath) { $text = [IO.File]::ReadAllText($configPath) }
    $lines = New-Object System.Collections.Generic.List[object]
    $newline = $null
    foreach ($m in [regex]::Matches($text, '([^\r\n]*)(\r\n|\n|\r|$)')) {
        if ($m.Index -ge $text.Length) { break }
        $lines.Add(@{ T = $m.Groups[1].Value; E = $m.Groups[2].Value })
        if ($null -eq $newline -and $m.Groups[2].Value.Length -gt 0) { $newline = $m.Groups[2].Value }
    }
    if ($null -eq $newline) { $newline = "`r`n" }
    return @{ Lines = $lines; Newline = $newline }
}
# The right side of `key = value` as WSL's own parser reads it (configfile.cpp): quotes toggle and
# vanish, an unquoted # starts a comment, \\ \" \b \n \t are escapes, trailing blanks go. $null when
# WSL would skip the line (an unknown escape, an unclosed quote) or the value continues on the next line.
function ConvertFrom-WslValue([string]$raw) {
    $value = New-Object System.Text.StringBuilder
    $quoted = $false
    $kept = 0
    for ($i = 0; $i -lt $raw.Length; $i++) {
        $ch = $raw[$i]
        if ($ch -eq '"') { $quoted = -not $quoted }
        elseif ($ch -eq '\') {
            $i++
            if ($i -ge $raw.Length) { return $null }
            $next = $raw[$i]
            if ($next -eq '\' -or $next -eq '"') { [void]$value.Append($next) }
            elseif ($next -eq 'b') { [void]$value.Append([char]8) }
            elseif ($next -eq 'n') { [void]$value.Append("`n") }
            elseif ($next -eq 't') { [void]$value.Append("`t") }
            else { return $null }
        }
        elseif ($ch -eq '#' -and -not $quoted) { break }
        else { [void]$value.Append($ch) }
        if ($ch -ne ' ' -and $ch -ne "`t") { $kept = $value.Length }
    }
    if ($quoted) { return $null }
    return $value.ToString().Substring(0, $kept)
}
# Where each declared key sits in [wsl2] or its [experimental] alias (file order, parsed values),
# the first [wsl2] header, and any [experimental] hostAddressLoopback that is not false.
function Get-Layout($lines) {
    $found = @{}
    foreach ($key in $declared.Keys) { $found[$key] = @() }
    $header = -1
    $loop = @()
    $section = ''
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $text = $lines[$i].T
        if ($text -match '^\s*\[([^\]]*)\]\s*(?:[#;].*)?$') {
            $section = $Matches[1].Trim()
            if ($section -ieq 'wsl2' -and $header -lt 0) { $header = $i }
            continue
        }
        if ($section -ine 'wsl2' -and $section -ine 'experimental') { continue }
        if ($text -notmatch '^\s*([A-Za-z0-9_.-]+)\s*=\s*(.*)$') { continue }
        $name = $Matches[1]
        $value = ConvertFrom-WslValue $Matches[2]
        if ($section -ieq 'experimental' -and $name -ieq 'hostAddressLoopback' -and ($null -eq $value -or ($value -ine 'false' -and $value -ne '0'))) { $loop += $i; continue }
        foreach ($key in $declared.Keys) {
            if ($name -ieq $key) { $found[$key] += , @($i, $value, $section) }
        }
    }
    return @{ Found = $found; Header = $header; Loop = $loop }
}
function Get-Drift($lines) {
    $layout = Get-Layout $lines
    $drift = @()
    foreach ($key in $declared.Keys) {
        $hits = @($layout.Found[$key])
        $own = @($hits | Where-Object { $_[2] -ieq 'wsl2' })
        $alias = @($hits | Where-Object { $_[2] -ieq 'experimental' })
        if ($hits.Count -eq 0) { $drift += "$key is not set"; continue }
        if ($alias.Count -gt 0) { $drift += "$key is also set in [experimental] (WSL reads the first of the two)" }
        if ($own.Count -eq 0) { $drift += "$key is not set in [wsl2]" }
        elseif ($own.Count -gt 1) { $drift += "$key is set $($own.Count) times in [wsl2]" }
        elseif ($own[0][1] -ine $declared[$key]) { $drift += "$key is $($own[0][1])" }
    }
    if (@($layout.Loop).Count -gt 0) { $drift += '[experimental] hostAddressLoopback is true' }
    return $drift
}
function Build-Config($config) {
    $lines = $config.Lines
    $newline = $config.Newline
    $layout = Get-Layout $lines
    $drop = @{}
    $replace = @{}
    $missing = @()
    foreach ($key in $declared.Keys) {
        $hits = @($layout.Found[$key])
        $own = @($hits | Where-Object { $_[2] -ieq 'wsl2' })
        if ($own.Count -eq 0) { $missing += $key }
        else {
            # Keep the first [wsl2] line (its comment too, when its value is already right).
            if ($own[0][1] -ine $declared[$key]) { $replace[[int]$own[0][0]] = "$key=$($declared[$key])" }
        }
        foreach ($hit in $hits) { if ($own.Count -eq 0 -or $hit[0] -ne $own[0][0]) { $drop[[int]$hit[0]] = $true } }
    }
    foreach ($index in @($layout.Loop)) { $drop[[int]$index] = $true }
    $out = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($drop.ContainsKey($i)) { continue }
        $text = $lines[$i].T
        if ($replace.ContainsKey($i)) { $text = $replace[$i] }
        $entry = @{ T = $text; E = $lines[$i].E }
        $out.Add($entry)
        if ($i -eq $layout.Header -and $missing.Count -gt 0) {
            # A header that ends the file without a newline gets one before its keys, and the file
            # still ends without one.
            $unterminated = ($entry.E -eq '')
            if ($unterminated) { $entry.E = $newline }
            foreach ($key in $missing) { $out.Add(@{ T = "$key=$($declared[$key])"; E = $newline }) }
            if ($unterminated) { $out[$out.Count - 1].E = '' }
        }
    }
    if ($layout.Header -lt 0 -and $missing.Count -gt 0) {
        $base = $out.Count
        if ($base -gt 0 -and $out[$base - 1].E -eq '') { $out[$base - 1].E = $newline }
        if ($base -gt 0 -and $out[$base - 1].T.Trim() -ne '') { $out.Add(@{ T = ''; E = $newline }) }
        $out.Add(@{ T = '[wsl2]'; E = $newline })
        foreach ($key in $missing) { $out.Add(@{ T = "$key=$($declared[$key])"; E = $newline }) }
        # A file that ended without a newline still does.
        if ($base -gt 0 -and $lines[$lines.Count - 1].E -eq '') { $out[$out.Count - 1].E = '' }
    }
    return (@($out | ForEach-Object { $_.T + $_.E }) -join '')
}
try {
    $hv = $null
    if ($networkingMode -eq 'mirrored') {
        $hv = Get-HyperVFirewall
        if ($hv.State -eq 'bad') {
            Write-Result 'blocked' ('mirrored networking needs the Hyper-V firewall to keep the LAN out of the guest, and it does not: ' + ($hv.Reasons -join '; ') + '; nothing was written')
            return
        }
    }
    $config = Read-Config
    $drift = @(Get-Drift $config.Lines)
    if ($drift.Count -gt 0 -and $mode -eq 'Apply') {
        $text = Build-Config $config
        $temporary = $configPath + '.atyrode-new'
        [IO.File]::WriteAllText($temporary, $text, (New-Object System.Text.UTF8Encoding($false)))
        # Keep the operator's original once, the first time this reconciles it.
        if ((Test-Path -LiteralPath $configPath) -and -not (Test-Path -LiteralPath ($configPath + '.atyrode-bak'))) {
            Copy-Item -LiteralPath $configPath -Destination ($configPath + '.atyrode-bak')
        }
        Move-Item -LiteralPath $temporary -Destination $configPath -Force
        $config = Read-Config
        $drift = @(Get-Drift $config.Lines)
        if ($drift.Count -gt 0) {
            Write-Result 'blocked' ("the .wslconfig edit did not stick: " + ($drift -join '; '))
            return
        }
    }
    if ($drift.Count -gt 0) { Write-Result 'change' ('.wslconfig [wsl2]: ' + ($drift -join '; ')); return }
    $note = ''
    if ($networkingMode -eq 'mirrored') { $note = ' and the Hyper-V firewall blocks inbound to the VM' }
    if ($hv -and $hv.State -eq 'unknown') {
        Write-Result 'inspect' ("[wsl2] networkingMode=$networkingMode is set, but " + ($hv.Reasons -join '; ') + '. Open Windows Terminal as Administrator and rerun atyrode apply wsl to verify it.')
        return
    }
    Write-Result 'configured' "[wsl2] networkingMode=$($declared['networkingMode']) firewall=$($declared['firewall'])$note in $configPath"
} catch {
    Write-Result 'blocked' ('.wslconfig reconciliation failed: ' + $_.Exception.Message)
}
