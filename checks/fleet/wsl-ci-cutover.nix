{ pkgs }:
let
  app = import ../../pkgs/atyrode/wsl-ci-cutover.nix {
    inherit pkgs;
    revision = "0123456789abcdef0123456789abcdef01234567";
  };
  privateFixture = (import ../../fleet/machines/wsl/address.nix).cutoverFixture.lan4;
in
pkgs.runCommand "check-wsl-ci-cutover" { nativeBuildInputs = [ pkgs.powershell ]; } ''
  status=0
  ${pkgs.lib.getExe app} unexpected > error 2>&1 || status=$?
  test "$status" = 64
  grep -Fx 'FAIL: wsl-ci-cutover takes no arguments.' error

  status=0
  ${pkgs.lib.getExe app} > error 2>&1 || status=$?
  test "$status" = 1
  grep -F 'FAIL: WSL CI local console preflight' error

  PRIVATE_FIXTURE=${privateFixture} NATIVE_SCRIPT=${../../pkgs/atyrode/wsl-ci-cutover-native.ps1} pwsh -NoProfile -NonInteractive -Command '
    $ErrorActionPreference = "Stop"
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($env:NATIVE_SCRIPT, [ref]$tokens, [ref]$errors)
    if ($errors) { $errors | Out-String | Write-Error }
    $source = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.StringConstantType -eq "SingleQuotedHereString" }, $true)
    if (!$source) { throw "native canary class missing" }
    Add-Type -TypeDefinition $source.Value
    [WslCiCanary].FullName

    $stopEncoded = "Y2ktY2FudXRvdmVyLXN0b3A="
    $gateway = $env:PRIVATE_FIXTURE; $source4 = $env:PRIVATE_FIXTURE; $source6 = "fe80::2"
    function Get-NetIPAddress { [pscustomobject]@{ InterfaceAlias = "vEthernet (WSL fake)"; InterfaceIndex = 47 } }
    try {
      . $env:NATIVE_SCRIPT
      throw "unsafe adapter passed"
    } catch {
      if ($_.Exception.Message -ne "The NAT gateway is not on the native WSL virtual switch.") { throw }
    }

    function Get-NetIPAddress { [pscustomobject]@{ InterfaceAlias = "vEthernet (WSL)"; InterfaceIndex = 47 } }
    function Get-NetAdapter { [pscustomobject]@{ ifIndex = 47; HardwareInterface = $false; InterfaceDescription = "Hyper-V Virtual Ethernet Adapter" } }
    function Get-NetIPInterface { [pscustomobject]@{ InterfaceIndex = 12; ConnectionState = "Connected"; WeakHostReceive = "Enabled" } }
    try {
      . $env:NATIVE_SCRIPT
      throw "weak-host receive passed"
    } catch {
      if ($_.Exception.Message -ne "An active non-WSL interface permits weak-host receive.") { throw }
    }
    exit 0
  '
  touch "$out"
''
