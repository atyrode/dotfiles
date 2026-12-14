# Run by `atyrode windows plan|apply` through WSL interop; the launcher sets
# $mode ('Plan' or 'Apply') and $networkingMode ('mirrored' or 'nat'), and a
# test may set $configPath. Prints one JSON line {status, detail}: configured,
# change, or blocked. It never prompts and needs no elevation: the file is in
# the profile of the user whose distro this is.
#
# It owns two keys of the [wsl2] section of %UserProfile%\.wslconfig and nothing
# else; every other line, section, comment and the file's line endings are kept:
#  - networkingMode: how the VM is networked (see fleet/machines/wsl/address.nix);
#  - firewall=true: the Hyper-V firewall that filters the VM's traffic stays on
#    (its default; pinned because the CI isolation argument leans on it).
# WSL reads the file only when the VM starts, so a change takes effect after
# `wsl --shutdown`. This cannot do that itself (it would stop the session that
# is running the apply); the caller reports the restart.
$ErrorActionPreference = 'Stop'
if (-not $configPath) { $configPath = [IO.Path]::Combine($env:USERPROFILE, '.wslconfig') }
$declared = [ordered]@{ networkingMode = $networkingMode; firewall = 'true' }
function Write-Result([string]$status, [string]$detail) {
    Write-Output (ConvertTo-Json -Compress @{ status = $status; detail = $detail })
}
# Splits the file into lines, remembering its line ending and whether it ended with one.
function Read-Config {
    $text = ''
    if (Test-Path -LiteralPath $configPath) { $text = [IO.File]::ReadAllText($configPath) }
    $newline = "`r`n"
    if ($text.Length -gt 0 -and $text.IndexOf("`r`n") -lt 0 -and $text.IndexOf("`n") -ge 0) { $newline = "`n" }
    $lines = @()
    if ($text.Length -gt 0) {
        $lines = @([regex]::Split($text, "\r?\n"))
        if ($lines[$lines.Count - 1] -eq '') { $lines = @($lines | Select-Object -First ($lines.Count - 1)) }
    }
    return @{ Lines = $lines; Newline = $newline }
}
# Where each declared key sits (line indexes, any [wsl2] section) and the first [wsl2] header.
function Get-Layout($lines) {
    $found = @{}
    foreach ($key in $declared.Keys) { $found[$key] = @() }
    $header = -1
    $inWsl2 = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[([^\]]*)\]\s*(?:[#;].*)?$') {
            $inWsl2 = ($Matches[1].Trim() -ieq 'wsl2')
            if ($inWsl2 -and $header -lt 0) { $header = $i }
            continue
        }
        if (-not $inWsl2) { continue }
        foreach ($key in $declared.Keys) {
            if ($lines[$i] -match ('^\s*' + [regex]::Escape($key) + '\s*=\s*(.*?)\s*$')) {
                $found[$key] += , @($i, $Matches[1])
            }
        }
    }
    return @{ Found = $found; Header = $header }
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
    return $drift
}
function Build-Config($lines) {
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
    $out = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($drop.ContainsKey($i)) { continue }
        if ($replace.ContainsKey($i)) { $out.Add($replace[$i]) } else { $out.Add($lines[$i]) }
        if ($i -eq $layout.Header) { foreach ($key in $missing) { $out.Add("$key=$($declared[$key])") } }
    }
    if ($layout.Header -lt 0 -and $missing.Count -gt 0) {
        if ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -ne '') { $out.Add('') }
        $out.Add('[wsl2]')
        foreach ($key in $missing) { $out.Add("$key=$($declared[$key])") }
    }
    return @($out)
}
try {
    $config = Read-Config
    $drift = @(Get-Drift $config.Lines)
    if ($drift.Count -gt 0 -and $mode -eq 'Apply') {
        $text = ((Build-Config $config.Lines) -join $config.Newline) + $config.Newline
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
    Write-Result 'configured' "[wsl2] networkingMode=$($declared['networkingMode']) firewall=$($declared['firewall']) in $configPath"
} catch {
    Write-Result 'blocked' ('.wslconfig reconciliation failed: ' + $_.Exception.Message)
}
