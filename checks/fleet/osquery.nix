{
  lib,
  pkgs,
  nixosConfigs,
  darwinConfigs,
}:
let
  # The CI hosts run pull-request code and each enrolls with its own
  # credential; every other machine shares one.
  ciHosts = import ../../fleet/ci-hosts.nix;
  isCi = name: builtins.elem name ciHosts;
  generatorFor = name: if isCi name then "fleet-osquery-${name}" else "fleet-osquery";
  secretPathFor = name: "/run/secrets/vars/${generatorFor name}/enroll-secret";
  requiredFlags = {
    config_plugin = "tls";
    config_tls_endpoint = "/api/v1/osquery/config";
    config_refresh = "60";
    logger_plugin = "tls";
    logger_tls_endpoint = "/api/v1/osquery/log";
    disable_distributed = "false";
    distributed_plugin = "tls";
    distributed_tls_read_endpoint = "/api/v1/osquery/distributed/read";
    distributed_tls_write_endpoint = "/api/v1/osquery/distributed/write";
    enroll_tls_endpoint = "/api/v1/osquery/enroll";
    host_identifier = "uuid";
    disable_carver = "true";
    carver_disable_function = "true";
    disable_extensions = "true";
  };
  forbiddenTables = [
    "augeas"
    "azure_instance_metadata"
    "carves"
    "curl"
    "curl_certificate"
    "device_file"
    "device_hash"
    "docker_container_envs"
    "docker_container_processes"
    "docker_containers"
    "ec2_instance_metadata"
    "ec2_instance_tags"
    "file_events"
    "hash"
    "plist"
    "powershell_events"
    "process_envs"
    "prometheus_metrics"
    "shell_history"
    "wifi_scan"
    "windows_eventlog"
    "yara"
    "yara_events"
    "yara_file"
    "ycloud_instance_metadata"
  ];
  checkSecret =
    name: machine:
    let
      inherit (machine.config.clan.core.vars) generators;
      generator = generators.${generatorFor name};
      secret = generator.files.enroll-secret;
      secretPath = secretPathFor name;
      # Clan derives a shared generator's audience from the machines that
      # declare it: a CI host must not declare the shared one, nor others their own.
      declared = lib.attrNames (lib.filterAttrs (n: _: lib.hasPrefix "fleet-osquery" n) generators);
    in
    lib.assertMsg
      (
        declared == [ (generatorFor name) ]
        && generator.share == !(isCi name)
        && secret.deploy
        && secret.secret
        && secret.owner == "root"
        && secret.mode == "0600"
        && (secret.path == "/no-such-path" || secret.path == secretPath)
      )
      "${name}: osquery must use exactly its own deployed, root-only runtime secret (shared except on the CI hosts)";
  checkNixos =
    name: machine:
    let
      inherit (machine.config.services) osquery;
      inherit (osquery) flags;
    in
    checkSecret name machine
    && lib.assertMsg (
      osquery.enable
      && lib.all (flag: flags.${flag} == requiredFlags.${flag}) (lib.attrNames requiredFlags)
      && flags.enroll_secret_path == secretPathFor name
      && lib.hasSuffix ".cleverapps.io" flags.tls_hostname
      && lib.hasSuffix "/etc/ssl/certs/ca-bundle.crt" flags.tls_server_certs
      && !(flags ? enroll_secret_env)
      && lib.all (table: lib.elem table (lib.splitString "," flags.disable_tables)) forbiddenTables
      && !(lib.elem "file" (lib.splitString "," flags.disable_tables))
    ) "${name}: unsafe or incomplete osquery flags";
  darwinFlagfiles = lib.mapAttrsToList (
    name: machine:
    let
      job = machine.config.launchd.daemons.osqueryd.serviceConfig;
    in
    assert checkSecret name machine;
    assert lib.assertMsg (
      lib.elem "osquery" (map (cask: cask.name) machine.config.homebrew.casks)
      && job.Label == "org.nixos.osqueryd"
      && lib.head job.ProgramArguments == "/opt/osquery/lib/osquery.app/Contents/MacOS/osqueryd"
      && job.KeepAlive
    ) "${name}: expected the stock cask daemon in the nix-darwin system job";
    lib.removePrefix "--flagfile=" (lib.last job.ProgramArguments)
  ) darwinConfigs;
in
assert lib.all (name: checkNixos name nixosConfigs.${name}) (lib.attrNames nixosConfigs);
# The Windows phase reads the placed secret with `sudo -n` from the supervised
# apply job, which has no terminal: it needs passwordless sudo for the wheel.
assert lib.assertMsg (
  !(nixosConfigs ? wsl) || !nixosConfigs.wsl.config.security.sudo.wheelNeedsPassword
) "wsl: the native osquery secret placement needs passwordless sudo for the wheel group";
pkgs.runCommand "check-fleet-osquery" { } (
  lib.concatMapStrings (flagfile: ''
    flagfile=${flagfile}
    ${lib.concatStrings (
      lib.mapAttrsToList (flag: value: ''
        grep -Fx -- ${lib.escapeShellArg "--${flag}=${value}"} "$flagfile"
      '') requiredFlags
    )}
    grep -Fx -- '--enroll_secret_path=${secretPathFor "macbook"}' "$flagfile"
    grep -Ex -- '--tls_hostname=[a-z0-9-]+\.cleverapps\.io' "$flagfile"
    grep -Ex -- '--tls_server_certs=/nix/store/.+/etc/ssl/certs/ca-bundle\.crt' "$flagfile"
    test "$(grep -c '^--enroll_secret_' "$flagfile")" = 1
    tables=$(grep '^--disable_tables=' "$flagfile")
    ${lib.concatMapStrings (table: ''
      printf '%s\n' "''${tables#*=}" | tr ',' '\n' | grep -Fx -- ${lib.escapeShellArg table}
    '') forbiddenTables}
  '') darwinFlagfiles
  + ''
    touch "$out"
  ''
)
