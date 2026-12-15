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
#    reach Windows through the host's own address.
# Under mirrored networking the guest shares the host's addresses, and what keeps
# the LAN away from its listeners is the Hyper-V firewall that filters the VM. It
# is read, never changed: enabled, inbound default Block, and no enabled inbound
# Allow rule for the WSL VM creator. A violation is blocked and nothing is written;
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
# ok, bad (with the reasons) or unknown (the cmdlets are missing or refuse this token).
function Get-HyperVFirewall {
    try {
        $setting = Get-NetFirewallHyperVVMSetting -Name $vmCreator -PolicyStore ActiveStore -ErrorAction Stop
        $allow = @(Get-NetFirewallHyperVRule -VMCreatorId $vmCreator -PolicyStore ActiveStore -ErrorAction Stop |
            Where-Object { "$($_.Direction)" -eq 'Inbound' -and "$($_.Action)" -eq 'Allow' -and "$($_.Enabled)" -eq 'True' })
    } catch {
        return @{ State = 'unknown'; Reasons = @("the Hyper-V firewall of the WSL VM could not be read: $($_.Exception.Message)") }
    }
    $reasons = @()
    if ("$($setting.Enabled)" -ne 'True') { $reasons += "the Hyper-V firewall is not enabled for the WSL VM ($($setting.Enabled))" }
    if ("$($setting.DefaultInboundAction)" -ne 'Block') { $reasons += "the WSL VM's default inbound action is $($setting.DefaultInboundAction), not Block" }
    if ($allow.Count -gt 0) { $reasons += "$($allow.Count) enabled inbound Allow Hyper-V rule(s) for the WSL VM: $((@($allow | ForEach-Object { $_.DisplayName })) -join ', ')" }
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
# Where each declared key sits (line indexes, any [wsl2] section), the first [wsl2]
# header, and any [experimental] hostAddressLoopback=true line.
function Get-Layout($lines) {
    $found = @{}
    foreach ($key in $declared.Keys) { $found[$key] = @() }
    $header = -1
    $loop = @()
    $section = ''
    $inWsl2 = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $text = $lines[$i].T
        if ($text -match '^\s*\[([^\]]*)\]\s*(?:[#;].*)?$') {
            $section = $Matches[1].Trim()
            $inWsl2 = ($section -ieq 'wsl2')
            if ($inWsl2 -and $header -lt 0) { $header = $i }
            continue
        }
        if ($section -ieq 'experimental' -and $text -match '^\s*hostAddressLoopback\s*=\s*(.*?)\s*$' -and $Matches[1] -ieq 'true') { $loop += $i; continue }
        if (-not $inWsl2) { continue }
        foreach ($key in $declared.Keys) {
            if ($text -match ('^\s*' + [regex]::Escape($key) + '\s*=\s*(.*?)\s*$')) {
                $found[$key] += , @($i, $Matches[1])
            }
        }
    }
    return @{ Found = $found; Header = $header; Loop = $loop }
}
function Get-Drift($lines) {
    $layout = Get-Layout $lines
    $drift = @()
    foreach ($key in $declared.Keys) {
        $hits = @($layout.Found[$key])
        if ($hits.Count -eq 0) { $drift += "$key is not set" }
        elseif ($hits.Count -gt 1) { $drift += "$key is set $($hits.Count) times" }
        elseif ($hits[0][1] -ine $declared[$key]) { $drift += "$key is $($hits[0][1])" }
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
        if ($hits.Count -eq 0) { $missing += $key; continue }
        $replace[[int]$hits[0][0]] = "$key=$($declared[$key])"
        foreach ($extra in @($hits | Select-Object -Skip 1)) { $drop[[int]$extra[0]] = $true }
    }
    foreach ($index in @($layout.Loop)) { $drop[[int]$index] = $true }
    $out = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($drop.ContainsKey($i)) { continue }
        $text = $lines[$i].T
        if ($replace.ContainsKey($i)) { $text = $replace[$i] }
        $out.Add(@{ T = $text; E = $lines[$i].E })
        if ($i -eq $layout.Header) { foreach ($key in $missing) { $out.Add(@{ T = "$key=$($declared[$key])"; E = $newline }) } }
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
