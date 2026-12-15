# The attestation's native canary under mirrored networking, run for real on
# loopback: it must bind IPv4 loopback only (Microsoft excludes IPv6 localhost in
# mirrored mode, so there is no ::1 listener), answer a connection from any
# local source (Windows cannot know which source the guest's traffic carries),
# and count it. Needs no Windows API: the mirrored path calls none.
$ErrorActionPreference = 'Stop'
$script = [IO.File]::ReadAllText($env:NATIVE_SCRIPT)
$dir = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
$stop = Join-Path $dir 'stop'
$stopEncoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($stop))
$port = 45999
$prefix = "`$stopEncoded='$stopEncoded'; `$mode='mirrored'; `$gateway='127.0.0.1'; `$source4=''; `$source6=''; `$port=$port; `$lifetime=30;"
$runner = Join-Path $dir 'run.ps1'
[IO.File]::WriteAllText($runner, $prefix + "`n" + $script)
$log = Join-Path $dir 'out.log'
$pwsh = (Get-Process -Id $PID).Path
$proc = Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $runner) -RedirectStandardOutput $log -RedirectStandardError (Join-Path $dir 'err.log') -PassThru
try {
    $ready = $false
    for ($i = 0; $i -lt 150 -and -not $ready; $i++) {
        if ((Test-Path $log) -and ((Get-Content $log -Raw) -match "READY:127.0.0.1")) { $ready = $true } else { Start-Sleep -Milliseconds 200 }
        if ($proc.HasExited) { Get-Content (Join-Path $dir 'err.log'); throw 'native canary failed to start' }
    }
    if (-not $ready) { throw 'native canary never reported READY:127.0.0.1' }
    foreach ($address in @('127.0.0.1')) {
        $client = [Net.Sockets.TcpClient]::new([Net.IPAddress]::Parse($address).AddressFamily)
        $client.Connect($address, $port)
        $stream = $client.GetStream()
        $bytes = [Text.Encoding]::ASCII.GetBytes("GET / HTTP/1.0`r`n`r`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $reader = [IO.StreamReader]::new($stream)
        $body = $reader.ReadToEnd()
        $client.Close()
        $name = 'windows4'
        if (-not $body.EndsWith($name)) { throw "$address answered '$body', not $name" }
    }
    foreach ($address in @('127.0.0.1')) {
        $client = [Net.Sockets.TcpClient]::new([Net.IPAddress]::Parse($address).AddressFamily)
        $client.Connect($address, $port)
        $stream = $client.GetStream()
        $bytes = [Text.Encoding]::ASCII.GetBytes("GET /counts HTTP/1.0`r`n`r`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $body = [IO.StreamReader]::new($stream).ReadToEnd()
        $client.Close()
        $json = ($body -split "`r`n`r`n", 2)[1] | ConvertFrom-Json
        if ($json.tcp -ne 1) { throw "$address counted $($json.tcp) TCP probes, expected 1" }
    }
    # IPv4 loopback only: nothing listens on ::1, and nothing on a wildcard or LAN address.
    $v6 = [Net.Sockets.TcpClient]::new([Net.Sockets.AddressFamily]::InterNetworkV6)
    try { $v6.Connect('::1', $port); throw 'something listens on ::1' } catch [Net.Sockets.SocketException] { } finally { $v6.Close() }
    $listening = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
        Where-Object Port -eq $port
    foreach ($endpoint in $listening) {
        if (-not [Net.IPAddress]::IsLoopback($endpoint.Address)) { throw "listener on $($endpoint.Address) is not loopback" }
    }
    New-Item -ItemType File -Path $stop | Out-Null
    if (-not $proc.WaitForExit(20000) -or $proc.ExitCode -ne 0) { throw 'native canary did not end cleanly after the stop file' }
    Write-Output 'PASS: mirrored native canary binds IPv4 loopback only, answers and counts'
} finally {
    if ($proc -and -not $proc.HasExited) { $proc.Kill() }
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
}
