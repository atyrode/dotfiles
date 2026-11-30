{
  lib,
  mono,
  runCommand,
}:

let
  fleetFlags = import ../../../fleet/osquery.nix {
    secretPath = ''@ProgramFiles@\Atyrode Fleet\osquery-enroll-secret'';
    certsPath = ''@ProgramFiles@\osquery\certs\certs.pem'';
  };
  flagTemplate = builtins.toFile "osquery.flags" (lib.concatLines fleetFlags);
in
runCommand "atyrode-windows-helpers"
  {
    nativeBuildInputs = [ mono ];
  }
  ''
    mkdir -p "$out/bin"
    mcs -sdk:4.8 -langversion:5 -platform:anycpu -target:exe -optimize+ \
      -r:System.Core -r:System.Security -r:System.Management \
      -r:System.ServiceProcess -r:System.Web.Extensions \
      -out:"$out/bin/tern-tunnel.exe" \
      '${./TernTunnel.cs}' '${./TernProfileStore.cs}' '${./TernPlatform.cs}'
    mcs -sdk:4.8 -langversion:5 -platform:anycpu -target:exe -optimize+ \
      -r:System.Core -r:System.ServiceProcess -r:System.Web.Extensions \
      -resource:${flagTemplate},FleetFlags \
      -out:"$out/bin/osquery-fleet.exe" '${./OsqueryFleet.cs}'
    chmod 0555 "$out/bin/"*.exe
  ''
