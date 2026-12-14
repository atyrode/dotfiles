# Runs the real wsl-config.ps1 against files in a temporary directory.
# Windows only decides where the file is (a profile directory); nothing else of
# it is Windows-specific.
$ErrorActionPreference = 'Stop'
$script = $env:WSL_CONFIG_SCRIPT
$dir = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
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
    Assert-Equal (Read-Raw $path) "[experimental]`r`nsparseVhd=true`r`n`r`n[wsl2]`r`nnetworkingMode=mirrored`r`nfirewall=true`r`n" 'no section content'

    # A key outside [wsl2] is not the setting; firewall=false is drift.
    $path = Join-Path $dir 'outside.wslconfig'
    [IO.File]::WriteAllText($path, "networkingMode=mirrored`r`n[wsl2]`r`nfirewall=false`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $plan = Invoke-Config 'Plan' 'mirrored' $path
    Assert-Equal $plan.status 'change' 'outside plan'
    if ($plan.detail -notmatch 'networkingMode is not set' -or $plan.detail -notmatch 'firewall is false') { throw "outside detail: $($plan.detail)" }

    # An unwritable location is blocked, not silently ignored.
    $locked = Join-Path $dir 'missing-directory/.wslconfig'
    Assert-Equal (Invoke-Config 'Apply' 'mirrored' $locked).status 'blocked' 'blocked apply'
    Write-Output 'PASS: wsl-config.ps1 reconciles only networkingMode and firewall in [wsl2]'
} finally {
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
}
