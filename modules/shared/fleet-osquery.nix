{
  config,
  lib,
  pkgs,
  _class,
  ...
}:
let
  isDarwin = _class == "darwin";
  machine = config.clan.core.settings.machine.name;
  # ci-01 runs pull-request code: it enrolls with its own credential, so it
  # never holds the one shared by the operator's machines and Fleet can revoke
  # it alone. Clan derives a shared generator's audience from the machines that
  # declare it, hence the two generators are declared on disjoint machines.
  perMachine = machine == "ci-01";
  generatorName = if perMachine then "fleet-osquery-ci-01" else "fleet-osquery";
  secret = config.clan.core.vars.generators.${generatorName}.files.enroll-secret;
  # Clan reports /no-such-path until the encrypted value has been generated.
  secretPath = "/run/secrets/vars/${generatorName}/enroll-secret";
  flags = import ../../fleet/osquery.nix {
    inherit secretPath;
    certsPath = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  };
  flagAttr =
    line:
    let
      parts = builtins.match "--([^=]+)=(.*)" line;
    in
    lib.nameValuePair (builtins.elemAt parts 0) (builtins.elemAt parts 1);
  flagfile = pkgs.writeText "osquery.flags" (lib.concatLines flags);
  generator = {
    share = !perMachine;
    files.enroll-secret = {
      secret = true;
      deploy = true;
      owner = "root";
      group = if isDarwin then "wheel" else "root";
      mode = "0600";
    };
    runtimeInputs = [ pkgs.openssl ];
    script = ''
      openssl rand -hex 32 >"$out/enroll-secret"
    '';
  };
in
{
  clan.core.vars.generators = lib.mkMerge [
    (lib.mkIf perMachine { fleet-osquery-ci-01 = generator; })
    (lib.mkIf (!perMachine) { fleet-osquery = generator; })
  ];

  assertions = [
    {
      assertion = secret.path == "/no-such-path" || secret.path == secretPath;
      message = "${generatorName} expects its enrolled secret at ${secretPath}, not ${secret.path}";
    }
  ];
}
// lib.optionalAttrs isDarwin {
  launchd.daemons.osqueryd.serviceConfig = {
    # The cask's pkg ships an example plist under /var/osquery but does not
    # install or start a LaunchDaemon. nix-darwin owns the only system job.
    ProgramArguments = [
      "/opt/osquery/lib/osquery.app/Contents/MacOS/osqueryd"
      "--flagfile=${flagfile}"
    ];
    # nix-darwin loads jobs before running brew bundle on first activation;
    # launchd retries once the cask and the secret are both available.
    KeepAlive = true;
    ThrottleInterval = 30;
  };
}
// lib.optionalAttrs (!isDarwin) {
  services.osquery = {
    enable = true;
    flags = builtins.listToAttrs (map flagAttr flags);
  };
}
