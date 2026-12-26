# The receiver supplies an exact generation; PID 1 owns confinement and ingress.
{
  config,
  lib,
  machineDirectory,
  pkgs,
  ...
}:
let
  inherit (import (machineDirectory + "/address.nix")) ipv4 previewIPv4;
  inherit (previewIPv4) gateway guest;
  cfg = config.atyrode.myparcellePreview;
  inherit (cfg) owner;
  group = "myparcelle-preview-work";
  proxyUser = "myparcelle-preview-proxy";
  proxyGroup = "myparcelle-preview-proxy";
  root = "/var/lib/myparcelle-preview";
  ingress = "/run/myparcelle-preview-ingress";
  slice = "myparcellepreview.slice";
  fence = "myparcelle-preview-fence.service";
  namespace = "myparcelle-preview";
  hostLink = "mpreview-host";
  peerLink = "mpreview-peer";
  socket = "myparcelle-preview@%i.socket";
  stage = "${root}/%i";
  resolver = "/run/systemd/resolve/resolv.conf";
  backend = "/run/myparcelle-preview-app-%i";
  emptyRoot = pkgs.runCommand "myparcelle-preview-root" { } ''
    mkdir -p "$out"/{backend,bin,control,dev,etc/ssl/certs,home,nix/store,proc,root,run,socket,sys,tmp,usr/bin,var/tmp,work}
    touch "$out"/{bin/sh,etc/resolv.conf,etc/ssl/certs/ca-certificates.crt,usr/bin/env}
  '';
  closeFds = pkgs.stdenv.mkDerivation {
    pname = "myparcelle-preview-close-fds";
    version = "1";
    src = ./myparcelle-preview-close-fds.c;
    dontUnpack = true;
    buildPhase = ''$CC -Wall -Wextra -Werror "$src" -o close-fds'';
    installPhase = ''install -Dm755 close-fds "$out/bin/close-fds"'';
  };
  control = pkgs.writeShellApplication {
    name = "myparcelle-preview-unit";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      [[ $# == 3 && $3 =~ ^[1-9][0-9]{0,9}-[0-9a-f]{32}$ ]] || {
        printf 'usage: myparcelle-preview-unit prepare|retire stage INSTANCE | start|stop build|runtime|ingress INSTANCE\n' >&2
        exit 2
      }
      # Serialize this wrapper's starts/stops with validation and retirement.
      # The candidate cannot access the root-only lock or ask PID 1 to start units.
      exec 9>/run/myparcelle-preview-control/lock
      flock 9
      # Only ever called with units built from the validated $3 above.
      unitctl() { ${pkgs.coreutils}/bin/env -i ${pkgs.systemd}/bin/systemctl --system --no-ask-password "$@"; }
      if [[ $1 == retire && $2 == stage ]]; then
        for unit in "myparcelle-preview@$3.socket" "myparcelle-preview-build@$3.service" \
                    "myparcelle-preview-runtime@$3.service" "myparcelle-preview-proxy@$3.service"; do
          state=$(unitctl show --property=ActiveState --value "$unit")
          # A candidate that exited non-zero (or hit RuntimeMaxSec) leaves its
          # unit "failed": it is stopped, but systemd keeps it until reset.
          # Clear exactly this validated, fully-qualified unit; any other
          # non-inactive state (active, activating, deactivating) still refuses.
          if [[ $state == failed ]]; then
            unitctl reset-failed -- "$unit"
            state=$(unitctl show --property=ActiveState --value "$unit")
          fi
          [[ $state == inactive ]] || { printf 'preview unit is not inactive: %s\n' "$unit" >&2; exit 1; }
        done
        stage="${root}/$3"
        [[ ! -L ${root} && -d ${root} && ! -L $stage ]] || exit 1
        if [[ ! -e $stage ]]; then exit 0; fi
        [[ -d $stage ]] || exit 1
        mounts=$(findmnt --raw --noheadings --output TARGET)
        while IFS= read -r target; do
          if [[ $target == "$stage" || $target == "$stage/"* ]]; then
            printf 'preview stage contains a host mount\n' >&2
            exit 1
          fi
        done <<<"$mounts"
        # GNU rm traverses physical entries, not symlink referents; mode-000
        # subtrees can be retired as root without making them writable to peers.
        rm -rf --one-file-system -- "$stage"
        [[ ! -e $stage && ! -L $stage ]]
        exit
      fi
      if [[ $1 == prepare && $2 == stage ]]; then
        stage="${root}/$3"
        # Do not expose the stage to its owner until the directory group and
        # setgid mount sources exist. Candidate units can never traverse it.
        mkdir -m 0700 -- "$stage"
        install -d -o ${owner} -g ${group} -m 2770 "$stage"/{src,build-home,home,var}
        install -d -o ${owner} -g ${group} -m 2750 "$stage/control"
        install -d -o ${owner} -g ${group} -m 2750 "$stage/control/vite-env"
        chown ${owner}:${group} "$stage"
        chmod 2700 "$stage"
        exit 0
      fi
      [[ $1 =~ ^(start|stop)$ && $2 =~ ^(build|runtime|ingress)$ ]] || {
        printf 'invalid preview unit operation\n' >&2
        exit 2
      }
      case "$2" in
        ingress) unit="myparcelle-preview@$3.socket" ;;
        *) unit="myparcelle-preview-$2@$3.service" ;;
      esac
      exec ${pkgs.coreutils}/bin/env -i ${pkgs.systemd}/bin/systemctl --system --no-ask-password "$1" "$unit"
    '';
  };
  network = pkgs.writeShellApplication {
    name = "myparcelle-preview-network";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.nftables
      pkgs.procps
    ];
    text = ''
      ownership="''${RUNTIME_DIRECTORY:?}/owns-network"
      cleanup() {
        [[ -f $ownership ]] || return 0
        # Remove the veth and namespace while the declarative nft boundary remains active.
        if ip link show dev ${hostLink} >/dev/null 2>&1; then ip link delete ${hostLink}; fi
        if [[ -e /run/netns/${namespace} ]]; then ip netns delete ${namespace}; fi
        rm -f "$ownership"
      }
      case "$1" in
        start)
          # Refuse to take over foreign links or run without the declarative nft boundary.
          [[ ! -e /run/netns/${namespace} ]]
          if ip link show dev ${hostLink} >/dev/null 2>&1; then exit 1; fi
          if [[ "$(ip -4 route show exact ${previewIPv4.subnet})" ]]; then exit 1; fi
          nft list table ip myparcelle_preview >/dev/null 2>&1
          touch "$ownership"
          ip netns add ${namespace}
          ip netns exec ${namespace} sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1
          ip link add ${hostLink} type veth peer name ${peerLink} netns ${namespace}
          ip address add ${gateway}/30 dev ${hostLink}
          ip -n ${namespace} address add ${guest}/30 dev ${peerLink}
          ip -n ${namespace} link set lo up
          ip -n ${namespace} link set ${peerLink} up
          ip -n ${namespace} route add default via ${gateway}
          ip link set ${hostLink} up
          ;;
        stop) cleanup ;;
        *) exit 2 ;;
      esac
    '';
  };
  service = build: {
    description = "myParcelle preview ${if build then "build" else "runtime"} (%i)";
    after = [ fence ];
    bindsTo = [ fence ];
    serviceConfig = {
      Type = "exec";
      Slice = slice;
      DynamicUser = true;
      SupplementaryGroups = [ group ];
      UMask = "0007";
      WorkingDirectory = "/work/src";
      # Output stays null on purpose (#914): candidate stdio is the only channel
      # it could write host-side log lines, forged "trusted" text or harvested
      # secrets into the journal, and an unbounded writer could flood it. Failure
      # reasons come from a narrow validated file and bounded private stage tails
      # written by launcher.sh that the receiver reads, not the host journal.
      StandardInput = "null";
      StandardOutput = "null";
      StandardError = "null";
      # These are staged by the trusted receiver outside candidate mounts.
      # env -i also protects against host-manager environment inherited by Bash.
      ExecStart = "${closeFds}/bin/close-fds ${pkgs.coreutils}/bin/env -i ${pkgs.bash}/bin/bash --noprofile --norc /control/launcher.sh ${
        if build then "build" else "runtime"
      }";
      RootDirectory = emptyRoot;
      MountAPIVFS = true;
      # systemd 262 binds the host journal sockets into /run/systemd of
      # this root, a world-writable log channel (#914) the canary refuses.
      BindLogSockets = false;
      ProtectSystem = "strict";
      ProtectHome = true;
      NetworkNamespacePath = "/run/netns/${namespace}";
      PrivatePIDs = true;
      PrivateUsers = true;
      PrivateTmp = "disconnected";
      PrivateIPC = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      RestrictNamespaces = true;
      # AF_UNIX abstract peers and IP listeners stay in the shared preview
      # netns. Pathname peers are limited by the curated filesystem root.
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      SocketBindDeny = "any";
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~io_uring_setup"
      ];
      # Deny with an error instead of SIGSYS: toolchains probe optional kernel
      # interfaces and fall back when refused (tsgo calls fanotify_init). The
      # set of permitted calls is unchanged; denials just leave no audit record.
      SystemCallErrorNumber = "EPERM";
      CapabilityBoundingSet = "";
      TemporaryFileSystem = [
        "/work"
        "/control"
        "/run"
        "/dev/shm"
      ];
      BindReadOnlyPaths = [
        "/nix/store"
        "${pkgs.coreutils}/bin/env:/usr/bin/env"
        "${pkgs.bash}/bin/bash:/bin/sh"
        "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt:/etc/ssl/certs/ca-certificates.crt"
        "${stage}/control:/control"
        "${resolver}:/etc/resolv.conf"
      ]
      ++ lib.optional (!build) "${stage}/src:/work/src";
      BindPaths = [
        "${stage}/${if build then "build-home" else "home"}:/work/home"
      ]
      ++ (
        if build then
          [ "${stage}/src:/work/src" ]
        else
          [
            "${stage}/var:/work/var"
            "${backend}:/socket"
          ]
      );
      ReadWritePaths = [
        "/work/home"
      ]
      ++ (
        if build then
          [ "/work/src" ]
        else
          [
            "/work/var"
            "/socket"
          ]
      );
      KillMode = "control-group";
      TimeoutStopSec = 20;
      MemoryHigh = if build then cfg.buildMemoryHigh else cfg.runtimeMemoryHigh;
      MemoryMax = if build then cfg.buildMemoryMax else cfg.runtimeMemoryMax;
      OOMScoreAdjust = cfg.oomScoreAdjust;
    }
    // lib.optionalAttrs build {
      RuntimeMaxSec = 900;
      SystemCallFilter = [
        "@system-service"
        "~io_uring_setup listen"
      ];
    }
    // lib.optionalAttrs (!build) {
      Group = proxyGroup;
      RuntimeDirectory = "myparcelle-preview-app-%i";
      RuntimeDirectoryMode = "0750";
    };
  };
in
{
  # The account that runs the receiver (modules/nixos/myparcelle-dev-account.nix
  # on dev-01). It owns the stages and the ingress sockets and may call the one
  # sudo-able wrapper below; nothing else.
  imports = [
    {
      options.atyrode.myparcellePreview = {
        owner = lib.mkOption {
          type = lib.types.str;
          description = "Account that receives previews and starts their fixed units.";
        };
        buildMemoryHigh = lib.mkOption {
          type = lib.types.str;
          default = "7G";
          description = "MemoryHigh per preview build, or infinity to disable throttling.";
        };
        buildMemoryMax = lib.mkOption {
          type = lib.types.str;
          default = "8G";
          description = "MemoryMax per preview build.";
        };
        runtimeMemoryHigh = lib.mkOption {
          type = lib.types.str;
          default = "1536M";
          description = "MemoryHigh per running preview, or infinity to disable throttling.";
        };
        runtimeMemoryMax = lib.mkOption {
          type = lib.types.str;
          default = "2G";
          description = "MemoryMax per running preview.";
        };
        oomScoreAdjust = lib.mkOption {
          type = lib.types.ints.between (-1000) 1000;
          default = 200;
          description = "Kernel OOM score adjustment for recreatable preview builds and runtimes.";
        };
      };
    }
  ];

  users.groups.${group} = { };
  users.groups.${proxyGroup} = { };
  users.users.${proxyUser} = {
    isSystemUser = true;
    group = proxyGroup;
  };
  networking.nftables = {
    enable = true;
    tables.myparcelle_preview = {
      family = "ip";
      content = ''
        chain input {
          type filter hook input priority filter; policy accept;
          iifname "${hostLink}" ip saddr ${guest} ip daddr ${ipv4} tcp dport 443 accept
          iifname "${hostLink}" counter drop
        }
        chain output {
          type filter hook output priority filter; policy accept;
          oifname "${hostLink}" ct state { established, related } accept
          oifname "${hostLink}" counter drop
        }
        # Scope forwarding drops strictly to the preview veth so other host
        # forwarding paths are never blocked by a global FORWARD DROP policy.
        chain forward {
          type filter hook forward priority filter; policy accept;
          oifname "${hostLink}" ip daddr ${guest} ct state { established, related } accept
          oifname "${hostLink}" counter drop
          iifname "${hostLink}" ip saddr ${guest} jump public
          iifname "${hostLink}" counter drop
        }
        chain public {
          oifname "${hostLink}" counter drop
          fib daddr type { local, broadcast, anycast, multicast } counter drop
          ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } counter drop
          accept
        }
        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          iifname "${hostLink}" ip saddr ${guest} masquerade
        }
      '';
    };
  };
  # Enable IPv4 forwarding declaratively instead of toggling it imperatively
  # when the preview namespace starts or stops.
  boot.kernel.sysctl."net.ipv4.ip_forward" = lib.mkDefault 1;
  environment.systemPackages = [ control ];
  security.sudo.extraRules = [
    {
      users = [ owner ];
      commands = [
        {
          command = "/run/current-system/sw/bin/myparcelle-preview-unit";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
  systemd.tmpfiles.rules = [
    # Root-owned parents: the receiver's account must not be able to swap a
    # stage or socket path for a symlink between root's mkdir and its
    # install/chown (prepare), or before systemd chowns the ingress socket to
    # SocketUser. Both stay traversable so the account reaches its own stage and
    # socket (the receiver globs them); neither can be created in or renamed in by it.
    "d ${root} 0755 root root -"
    "d ${ingress} 0755 root root -"
    "d /run/myparcelle-preview-control 0700 root root -"
  ];
  systemd.slices.myparcellepreview.description = "Isolated myParcelle pull-request previews";
  systemd.services = {
    myparcelle-preview-fence = {
      description = "Set up the fenced dev-only preview network namespace";
      requires = [
        slice
        "nftables.service"
      ];
      bindsTo = [ "nftables.service" ];
      after = [
        slice
        "nftables.service"
      ];
      restartTriggers = [ network ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "myparcelle-preview-network";
        RuntimeDirectoryMode = "0700";
        ExecStart = "${network}/bin/myparcelle-preview-network start";
        ExecStopPost = "${network}/bin/myparcelle-preview-network stop";
      };
    };
    "myparcelle-preview-build@" = service true;
    "myparcelle-preview-runtime@" = service false;
    "myparcelle-preview-proxy@" = {
      description = "Relay private ingress to the myParcelle preview (%i)";
      after = [ "myparcelle-preview-runtime@%i.service" ];
      bindsTo = [ "myparcelle-preview-runtime@%i.service" ];
      partOf = [ socket ];
      serviceConfig = {
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd /backend/app.sock";
        RootDirectory = emptyRoot;
        BindReadOnlyPaths = [
          "/nix/store"
          "${backend}:/backend"
        ];
        BindLogSockets = false;
        # systemd-socket-proxyd logs via libsystemd's journal socket (sendmsg)
        # by default, which seccomp kills with SIGSYS on connection errors such
        # as a backend socket that is not bound yet. Log to stderr (captured by
        # systemd over its stream socket via writev) so sendmsg stays blocked.
        Environment = [ "SYSTEMD_LOG_TARGET=console" ];
        User = proxyUser;
        Group = proxyGroup;
        PrivateNetwork = true;
        ProtectSystem = "strict";
        PrivateDevices = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        # The relay moves stream bytes only. Never relay ancillary FDs between
        # Caddy and an app, even if one peer sends SCM_RIGHTS on the stream.
        SystemCallFilter = [
          "@system-service"
          "~io_uring_setup sendmsg sendmmsg recvmsg recvmmsg"
        ];
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
      };
    };
  };
  systemd.sockets."myparcelle-preview@" = {
    description = "Private ingress for a myParcelle preview generation (%i)";
    after = [ fence ];
    bindsTo = [ fence ];
    socketConfig = {
      ListenStream = "${ingress}/%i.sock";
      SocketMode = "0600";
      SocketUser = owner;
      RemoveOnStop = true;
      Service = "myparcelle-preview-proxy@%i.service";
    };
  };
}
