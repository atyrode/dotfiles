# dev-01's release-first reader. Separate from both the agents and the runner
# registrar: one App key, one broker process and one socket for ci-01 alone.
{
  config,
  hostId,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.atyrode.githubReleaseRead;
  user = "gh-release-read";
  caller = "ci-read-ci-01";
  address = import ../../fleet/machines/ci-01/address.nix;
  generator = "github-release-read-app";
  reported = config.clan.core.vars.generators.${generator}.files.private-key.path;
  socket = "/run/github-release-read/read-ci-01.sock";
  program = import ./github-agent-broker-program.nix { inherit pkgs; };
  configFile = pkgs.writeText "github-release-read.json" (
    builtins.toJSON {
      inherit (cfg) api clientId;
      keyFile = cfg.appKeyFile;
      owners.tyrode-dev = [ "myParcelle" ];
      agentSockets = false;
      upstreams."api.github.com" = cfg.api;
      floor = {
        reserve = 1000;
        emergency = 100;
      };
      releaseRead = {
        callerUser = caller;
        requestsPerHour = 400;
      };
    }
  );

  # Match the entire request, not just its first line. No shell evaluation,
  # caller-supplied headers, URL decoding or proxy/curl configuration.
  forced = pkgs.writeTextFile {
    name = caller;
    destination = "/libexec/atyrode/${caller}";
    executable = true;
    text = ''
      #!${pkgs.python3}/bin/python3 -I
      import base64
      import binascii
      import os
      import re

      match = re.fullmatch(
          r"(runs (?:queued|in_progress)|jobs [1-9][0-9]{0,15}) (-|[A-Za-z0-9+/=]{1,512})",
          os.environ.get("SSH_ORIGINAL_COMMAND", ""),
      )
      if not match:
          raise SystemExit(64)
      route, tag = match.groups()
      if tag != "-":
          try:
              raw = base64.b64decode(tag, validate=True)
          except binascii.Error:
              raise SystemExit(64)
          if base64.b64encode(raw).decode() != tag or not re.fullmatch(rb'(?:W/)?"[!#-~]*"', raw):
              raise SystemExit(64)
      curl = "${lib.getExe pkgs.curl}"
      os.execve(curl, [
          curl, "-q", "--silent", "--fail", "--max-time", "10", "--unix-socket", "${socket}",
          "-H", "Host: github-agent-broker", "-H", "Accept:", "-H", "User-Agent:",
          "http://broker/" + route.replace(" ", "/") + "?etag=" + tag,
      ], {})
    '';
  };
  command = "${forced}/libexec/atyrode/${caller}";
in
{
  options.atyrode.githubReleaseRead = {
    clientId = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_.-]+");
      default = null;
      description = "The dedicated release reader App's public Client ID or App ID. Null declares no key, account, SSH access, socket or service.";
    };
    publicKey = lib.mkOption {
      # One bare ed25519 public key, never key options or a second line.
      type = lib.types.nullOr (
        lib.types.strMatching "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-P][A-Za-z0-9+/]{42}( [A-Za-z0-9_@.-]+)?"
      );
      default =
        let
          path = ../../vars/per-machine/ci-01/myparcelle-ci-release-read/public-key/value;
        in
        if cfg.clientId != null && builtins.pathExists path then
          lib.removeSuffix "\n" (builtins.readFile path)
        else
          null;
      description = "The published SSH public half of ci-01's myparcelle-ci-release-read key.";
    };
    appKeyFile = lib.mkOption {
      type = lib.types.strMatching "/[^[:space:]]+";
      default = "/run/secrets/vars/${generator}/private-key";
      description = "Absolute path of the dedicated release reader App's private key.";
    };
    api = lib.mkOption {
      type = lib.types.strMatching "https://api[.]github[.]com|http://127[.]0[.]0[.]1:[0-9]{1,5}";
      default = "https://api.github.com";
      description = "The GitHub API, or the loopback test server in the VM check.";
    };
  };

  config = lib.mkIf (cfg.clientId != null) {
    assertions = [
      {
        assertion = hostId == "dev-01";
        message = "Only dev-01 may hold the release reader App key.";
      }
      {
        assertion = cfg.publicKey != null;
        message = "githubReleaseRead requires ci-01's published myparcelle-ci-release-read public key.";
      }
      {
        assertion = reported == "/no-such-path" || reported == cfg.appKeyFile;
        message = "githubReleaseRead.appKeyFile must match the placement of ${generator}/private-key.";
      }
    ];

    clan.core.vars.generators.${generator} = {
      prompts.private-key = {
        type = "multiline-hidden";
        description = "The dedicated release reader GitHub App's downloaded RSA private key (PEM)";
      };
      files.private-key = {
        secret = true;
        owner = user;
        group = user;
        mode = "0400";
      };
      runtimeInputs = [
        pkgs.coreutils
        pkgs.openssl
      ];
      script = ''
        openssl rsa -check -noout -passin pass: -in "$prompts/private-key" >/dev/null 2>&1 ||
          { echo '${generator}: expected a GitHub App RSA private key' >&2; exit 1; }
        install -m 0400 "$prompts/private-key" "$out/private-key"
      '';
    };

    users.groups.${user} = { };
    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };
    users.groups.${caller} = { };
    users.users.${caller} = {
      isSystemUser = true;
      group = caller;
      # sshd runs the forced command with $SHELL -c; dash reads no rc file.
      shell = pkgs.dash;
      openssh.authorizedKeys.keys = lib.optional (
        cfg.publicKey != null
      ) ''restrict,from="${address.ipv4}/32,${address.ipv6}/128",command="${command}" ${cfg.publicKey}'';
    };
    services.openssh = {
      settings.AllowUsers = [
        "${caller}@${address.ipv4}"
        "${caller}@${address.ipv6}"
      ];
      extraConfig = ''
        Match User ${caller}
          AuthenticationMethods publickey
          ForceCommand ${command}
          DisableForwarding yes
          PermitTTY no
          PermitUserRC no
      '';
    };

    systemd.sockets.github-release-read = {
      description = "Release-first read socket for ci-01";
      wantedBy = [ "sockets.target" ];
      unitConfig.ConditionPathExists = cfg.appKeyFile;
      socketConfig = {
        ListenStream = socket;
        FileDescriptorName = "read-ci-01";
        Service = "github-release-read.service";
        SocketUser = caller;
        SocketMode = "0600";
        DirectoryMode = "0755";
        RemoveOnStop = true;
      };
    };
    systemd.services.github-release-read = {
      description = "myParcelle release-first GitHub Actions reader";
      requires = [ "github-release-read.socket" ];
      after = [ "github-release-read.socket" ];
      serviceConfig = {
        User = user;
        Group = user;
        Sockets = [ "github-release-read.socket" ];
        ExecStart = "${program}/libexec/atyrode/github-agent-broker ${configFile}";
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        CapabilityBoundingSet = "";
        LimitCORE = 0;
      };
    };
  };
}
