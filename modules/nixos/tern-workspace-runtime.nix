{
  config,
  host,
  lib,
  pkgs,
  utils,
  ...
}:
let
  workspace = import ../../fleet/tern-workspace.nix;
  user = "tern-workspace";
  home = "/var/lib/${user}";
  runtime = "/run/${user}";
  configDir = "${home}/.config/tern";
  # Tern checkpoints panes beside its socket. A socket in /run loses that state at boot.
  socket = "${configDir}/daemon.sock";
  binaryDirectory = "/var/lib/tern-workspace-bin";
  tern = "${binaryDirectory}/tern";
  workspaceEtc = "tern-workspace";
  toolsDirectory = "${workspaceEtc}/tools";
  # Approved vendor executable for dev-01.
  approvedTern = {
    version = "0.9.40";
    sha256 = "28549fc75e9352a1dea8627116652ca03b4c3bb50ecb24388f30c4a36ed35a92";
  };
  installUnit = "tern-workspace-install.service";
  installTern = pkgs.writeShellApplication {
    name = "tern-workspace-install";
    inheritPath = false;
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = builtins.readFile ./tern-workspace-install.sh;
  };

  # Check the kernel's listener table: the socket file alone can be stale.
  waitForDaemon = pkgs.writeShellScript "tern-workspace-wait-for-daemon" ''
    until [[ -S ${socket} && -n "$(${pkgs.iproute2}/bin/ss -Hx state listening src ${socket})" ]]; do
      ${pkgs.coreutils}/bin/sleep 0.1
    done
  '';
  daemonUnit = "tern-workspace-daemon.service";
  webUnit = "tern-workspace-web.service";
  wireguardUnit = "wireguard-${workspace.interface}.service";
  nativeName = "tern-workspace-native";
  nativeState = "/var/lib/${nativeName}";
  nativeRuntime = "/run/${nativeName}";
  nativePort = toString workspace.nativePort;
  nativePeers = lib.attrValues (workspace.selectNativePeers workspace.peers);
  nativeEnabled = workspace.serverPublicKey != null && nativePeers != [ ];
  nativeDependencies = [
    daemonUnit
    wireguardUnit
    "tern-workspace-ingress.service"
    "${utils.escapeSystemdPath "/sys/subsystem/net/devices/${workspace.interface}"}.device"
  ];
  nativeAuthorizedKeys = pkgs.writeText "tern-workspace-native-authorized-keys" (
    lib.concatMapStrings (peer: "${peer.nativePublicKey}\n") nativePeers
  );

  # systemd can proceed without a cgroup filter if BPF is unavailable. Check
  # the actual attachments before running Tern, with no test traffic.
  requireNativeFilters = pkgs.writeShellScript "tern-workspace-native-require-filters" ''
    set -euo pipefail
    if ! {
      IFS=: read -r hierarchy _ cgroup < /proc/self/cgroup &&
      [[ "$hierarchy" == 0 && "$cgroup" == /* ]] &&
      ${pkgs.bpftools}/bin/bpftool -j cgroup show "/sys/fs/cgroup$cgroup" |
        ${lib.getExe pkgs.jq} -e '
          map(.name) as $attached |
          ["sd_fw_ingress", "sd_fw_egress", "sd_restrictif_i", "sd_restrictif_e", "sd_bind4"] - $attached == []
        ' >/dev/null
    }; then
      echo "Tern native requires the systemd cgroup IP, interface and bind filters" >&2
      exit 1
    fi
  '';

  common = {
    environment = {
      # System services do not inherit nix-ld's login environment.
      inherit (config.environment.sessionVariables) NIX_LD NIX_LD_LIBRARY_PATH;
      HOME = home;
      # NixOS atomically repoints /etc/static, unlike the managed directory link in /etc.
      PATH = lib.mkForce "${binaryDirectory}:/etc/static/${toolsDirectory}/bin:/run/current-system/sw/bin";
      SHELL = "${pkgs.bashInteractive}/bin/bash";
      TERN_CONFIG_DIR = configDir;
      TERN_DAEMON_SOCKET = socket;
      XDG_RUNTIME_DIR = runtime;
    };
    serviceConfig = {
      User = user;
      Group = user;
      Type = "exec";
      StateDirectory = user;
      StateDirectoryMode = "0700";
      WorkingDirectory = home;
      UMask = "0077";
      Restart = "on-failure";
      RestartSec = "2s";
      NoNewPrivileges = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      PrivateTmp = true;
      LimitCORE = 0;
    };
  };
in
{
  environment.etc = {
    # Make pinned tools available without exposing them globally.
    ${toolsDirectory}.source = pkgs.buildEnv {
      name = "tern-workspace-tools";
      paths = [
        pkgs.omp
        pkgs.git
      ];
      pathsToLink = [ "/bin" ];
    };
    # These run only at service start. A Git update can rebuild their
    # dependencies (including iproute2) without changing the unit files.
    "${workspaceEtc}/install".source = lib.getExe installTern;
    "${workspaceEtc}/wait-for-daemon".source = waitForDaemon;
  };

  users.groups.${user} = { };
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    inherit home;
    shell = pkgs.bashInteractive;
  };

  # Copy only the approved executable from the existing local installation;
  # the vendor binary and the operator's account state stay outside the store.
  systemd.services.tern-workspace-install = {
    description = "Provision the approved private Tern workspace executable";
    # NixOS starts the active target again on switch. The oneshot stages a new
    # executable without restarting the protected daemon or its frontends.
    wantedBy = [ "multi-user.target" ];
    # The installer wrapper supplies the full path it needs.
    path = lib.mkForce [ ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "/etc/${workspaceEtc}/install ${host.username} ${host.homeDirectory} ${binaryDirectory} ${approvedTern.version} ${approvedTern.sha256}";
      TimeoutStartSec = "45s";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateTmp = true;
      ProtectHome = "read-only";
      ProtectSystem = "full";
      LimitCORE = 0;
    };
  };

  systemd.services.tern-workspace-daemon = common // {
    description = "Private Tern workspace session daemon";
    wantedBy = [ "multi-user.target" ];
    wants = [ webUnit ];
    requires = [ installUnit ];
    after = [ installUnit ];
    unitConfig."X-Atyrode-SessionOwner" = true;
    # A switch never restarts or stops the daemon: that would end every pane.
    # Changes to the unit take effect at the next deliberate restart or boot.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = common.serviceConfig // {
      RuntimeDirectory = user;
      RuntimeDirectoryMode = "0700";
      ExecStartPre = "${pkgs.coreutils}/bin/install -d -m 0700 ${configDir}";
      ExecStart = "${tern} daemon";
      # The last client can leave an empty owner to exit cleanly. Restart it
      # without connecting at startup, which would arm that idle timeout again.
      Restart = "always";
      # SIGTERM from a deliberate stop ends Tern with 143.
      SuccessExitStatus = 143;
      ExecStartPost = "/etc/${workspaceEtc}/wait-for-daemon";
      TimeoutStartSec = "15s";
    };
  };

  systemd.services.tern-workspace-web = common // {
    description = "Private Tern workspace web frontend";
    after = [ daemonUnit ];
    bindsTo = [ daemonUnit ];
    partOf = [ daemonUnit ];
    serviceConfig = common.serviceConfig // {
      ExecStart = "${tern} web serve --listen 127.0.0.1:${toString workspace.webPort} --allow-origin https://${workspace.hostname}";
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      SocketBindDeny = "any";
      SocketBindAllow = "ipv4:tcp:${toString workspace.webPort}";
      # Tern creates and reuses .config/tern/web-token, but prints it to both streams.
      StandardOutput = "null";
      StandardError = "null";
    };
  };

  systemd.services.${nativeName} = lib.mkIf nativeEnabled (
    common
    // {
      description = "Private Tern workspace native frontend";
      # Dependency links leave the retained daemon unit definition unchanged.
      wantedBy = [
        daemonUnit
        wireguardUnit
      ];
      after = nativeDependencies;
      bindsTo = nativeDependencies;
      partOf = [
        daemonUnit
        wireguardUnit
      ];
      unitConfig."X-Atyrode-SessionOwner" = false;
      # Keep the native host identity across restarts, outside the daemon's
      # config and the browser token. The daemon socket remains unchanged.
      environment = common.environment // {
        HOME = nativeState;
        TERN_CONFIG_DIR = nativeState;
        XDG_RUNTIME_DIR = nativeRuntime;
      };
      serviceConfig = common.serviceConfig // {
        StateDirectory = nativeName;
        RuntimeDirectory = nativeName;
        RuntimeDirectoryMode = "0700";
        WorkingDirectory = nativeState;
        InaccessiblePaths = [
          "-${configDir}/web-token"
          "-${home}/.ssh"
        ];
        ExecStartPre = [
          # The root probe must not load jq modules or shell state from the workspace.
          "+${pkgs.coreutils}/bin/env -i -C / HOME=/var/empty ${requireNativeFilters}"
          "/etc/${workspaceEtc}/wait-for-daemon"
        ];
        TimeoutStartSec = "15s";
        # The built-in user-mode policy authenticates the explicit SSH key
        # list. This is Tern authentication, not an SSH server.
        ExecStart = "${tern} remote serve --user --listen ${workspace.serverAddress}:${nativePort} --state-dir ${nativeState} --relay none --authorized-keys ${nativeAuthorizedKeys}";
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_NETLINK"
          "AF_UNIX"
        ];
        RestrictNetworkInterfaces = workspace.interface;
        IPAddressDeny = "any";
        IPAddressAllow = map (peer: "${peer.address}/32") nativePeers;
        SocketBindDeny = "any";
        SocketBindAllow = "ipv4:udp:${nativePort}";
      };
    }
  );
}
