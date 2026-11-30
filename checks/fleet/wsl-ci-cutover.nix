{ pkgs, wslConfig }:
let
  app = import ../../pkgs/atyrode/wsl-ci-cutover.nix {
    inherit pkgs;
    revision = "0123456789abcdef0123456789abcdef01234567";
  };
  privateFixture = (import ../../fleet/machines/wsl/address.nix).cutoverFixture.lan4;
  manager = pkgs.lib.findFirst (
    p: pkgs.lib.getName p == "ci-burst"
  ) (throw "ci-burst is missing from the WSL system packages") wslConfig.environment.systemPackages;
  probe = ../../modules/nixos/myparcelle-ci-wsl-probe.sh;
  canary = ../../modules/nixos/myparcelle-ci-wsl-canary.py;
in
pkgs.runCommand "check-wsl-ci-cutover" { nativeBuildInputs = [ pkgs.powershell ]; } ''
  status=0
  PATH=/nonexistent ${pkgs.lib.getExe app} unexpected > error 2>&1 || status=$?
  test "$status" = 64
  grep -Fx 'FAIL: usage: wsl-ci-cutover [--release-cutover-hold]' error

  status=0
  PATH=/nonexistent ${pkgs.lib.getExe app} --release-cutover-hold > error 2>&1 || status=$?
  test "$status" = 1
  grep -F 'FAIL: WSL CI local console preflight' error

  # Load the actual packaged manager's PATH declaration, without a login
  # profile or any Nix builder tools. Exercise the same host probe that
  # ci-burst verify launches, against a sandbox-local listener.
  runtime_path=$(grep '^export PATH=' ${pkgs.lib.getExe manager})
  (
    PATH=/nonexistent
    eval "$runtime_path"
    for tool in awk bash blockdev cat curl cut date dd df docker env find findmnt flock grep install ip journalctl jq losetup mktemp mountpoint mv nft nproc python3 readlink rm runuser sha256sum sleep sort stat sync systemctl tail timeout touch tr uname; do
      command -v "$tool" >/dev/null || { echo "ci-burst runtime PATH lacks $tool" >&2; exit 1; }
    done
    endpoint=host4=127.0.0.1:45938
    python3 ${canary} "$endpoint" > listener.log 2>&1 &
    listener=$!
    trap 'kill "$listener"; wait "$listener" || true' EXIT
    for _ in {1..40}; do
      if grep -q '^READY:' listener.log; then break; fi
      kill -0 "$listener"
      sleep 0.05
    done
    bash ${probe} --positive "$endpoint"

    # A manual off --hold calls this same marker writer under the admission
    # lock. No sleep: two assertions on an already-held pool must differ.
    source ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
    hold=$PWD/operator-hold
    test "$(hold_id "$hold")" = absent
    touch "$hold"
    legacy=$(hold_id "$hold")
    test "$legacy" != absent
    replace_hold "$hold"
    first=$(hold_id "$hold")
    replace_hold "$hold"
    second=$(hold_id "$hold")
    test "$first" != "$legacy"
    test "$second" != "$first"
    echo 'PASS: reasserting an existing operator hold invalidates the prior release identity'
  )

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
