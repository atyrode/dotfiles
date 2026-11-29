# The receiver supplies an exact generation; PID 1 owns confinement and ingress.
{
  host,
  lib,
  machineDirectory,
  pkgs,
  ...
}:
let
  inherit (import (machineDirectory + "/address.nix")) ipv4 ipv6;
  owner = host.username;
  group = "myparcelle-preview-work";
  root = "/var/lib/myparcelle-preview";
  ingress = "/run/myparcelle-preview-ingress";
  slice = "myparcellepreview.slice";
  fence = "myparcelle-preview-fence.service";
  socket = "myparcelle-preview@%i.socket";
  stage = "${root}/%i";
  resolver = "/run/systemd/resolve/resolv.conf";
  backend = "/run/myparcelle-preview-app-%i";
  emptyRoot = pkgs.runCommand "myparcelle-preview-root" { } ''
    mkdir -p "$out"/{backend,bin,control,dev,etc/ssl/certs,nix/store,proc,run,socket,sys,tmp,usr/bin,var/tmp,work}
    touch "$out"/{bin/sh,etc/resolv.conf,etc/ssl/certs/ca-certificates.crt,usr/bin/env}
  '';
  unixScope = pkgs.stdenv.mkDerivation {
    pname = "myparcelle-preview-unix-scope";
    version = "1";
    src = ./myparcelle-preview-unix-scope.c;
    dontUnpack = true;
    buildPhase = ''$CC -Wall -Wextra -Werror "$src" -o unix-scope'';
    installPhase = ''install -Dm755 unix-scope "$out/bin/unix-scope"'';
  };
  control = pkgs.writeShellApplication {
    name = "myparcelle-preview-unit";
    text = ''
      [[ $# == 3 && $1 =~ ^(start|stop)$ && $2 =~ ^(build|runtime|ingress)$ &&
         $3 =~ ^[1-9][0-9]{0,9}-[0-9a-f]{32}$ ]] || {
        printf 'usage: myparcelle-preview-unit start|stop build|runtime|ingress INSTANCE\n' >&2
        exit 2
      }
      case "$2" in
        ingress) unit="myparcelle-preview@$3.socket" ;;
        *) unit="myparcelle-preview-$2@$3.service" ;;
      esac
      exec ${pkgs.coreutils}/bin/env -i ${pkgs.systemd}/bin/systemctl --system --no-ask-password "$1" "$unit"
    '';
  };
  # Host identity also lives on this edge. Match its exact public addresses
  # and TLS port, never all of the owner's ports or loopback. Caddy must not
  # trust requests by source IP. The local FIB guard covers future host IPs.
  rules = pkgs.writeText "myparcelle-preview.nft" ''
    destroy table inet myparcelle_preview
    table inet myparcelle_preview {
      chain input {
        type filter hook input priority filter; policy accept;
        meta l4proto { tcp, udp } ct state != { established, related } socket cgroupv2 level 1 "${slice}" counter reject
      }
      chain output {
        type filter hook output priority filter; policy accept;
        socket cgroupv2 level 1 "${slice}" jump preview
      }
      chain preview {
        ip daddr ${ipv4} tcp dport 443 accept
        ip6 daddr ${ipv6} tcp dport 443 accept
        fib daddr type { local, broadcast, anycast, multicast } counter reject
        ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } counter reject
        ip6 daddr != 2000::/3 counter reject
      }
    }
  '';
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
      StandardInput = "null";
      StandardOutput = "null";
      StandardError = "null";
      # These are staged by the trusted receiver outside candidate mounts.
      # env -i also protects against host-manager environment inherited by Bash.
      ExecStart = "${unixScope}/bin/unix-scope ${
        if build then "build" else "runtime"
      } ${pkgs.coreutils}/bin/env -i CREDENTIALS_DIRECTORY=\${CREDENTIALS_DIRECTORY} ${pkgs.bash}/bin/bash --noprofile --norc /control/launcher.sh ${
        if build then "build" else "runtime"
      }";
      RootDirectory = emptyRoot;
      MountAPIVFS = true;
      ProtectSystem = "strict";
      PrivatePIDs = true;
      PrivateUsers = true;
      PrivateTmp = "disconnected";
      PrivateIPC = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      RestrictNamespaces = true;
      # AF_UNIX is safe only inside the curated pathname root and Landlock
      # peer scope. Block named IP binds; the input fence rejects unsolicited
      # packets even if listen() allocates an implicit ephemeral port.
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
      MemoryMax = if build then "8G" else "2G";
    }
    // lib.optionalAttrs build {
      RuntimeMaxSec = 900;
      SystemCallFilter = [
        "@system-service"
        "~io_uring_setup listen"
      ];
    }
    // lib.optionalAttrs (!build) {
      MemoryHigh = "1536M";
      RuntimeDirectory = "myparcelle-preview-app-%i";
      RuntimeDirectoryMode = "0700";
      # A credential-free proof supplies no file. The trusted launcher refuses
      # a missing credential outside that explicit locally admitted proof.
      LoadCredential = "runtime.env:${stage}/runtime.env";
    };
  };
in
{
  users.groups.${group} = { };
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
    "d ${root} 2700 ${owner} ${group} -"
    "d ${ingress} 0700 ${owner} root -"
  ];
  systemd.slices.myparcellepreview.description = "Isolated myParcelle pull-request previews";
  systemd.services = {
    myparcelle-preview-fence = {
      description = "Install the dev-only preview egress boundary";
      requires = [ slice ];
      after = [ slice ];
      restartTriggers = [ rules ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # One nft transaction replaces only this table. Leave it installed if
        # this unit stops; BindsTo also stops preview units on that transition.
        ExecStart = "${pkgs.nftables}/bin/nft --file ${rules}";
        CapabilityBoundingSet = "CAP_NET_ADMIN";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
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
        CapabilityBoundingSet = "CAP_DAC_OVERRIDE";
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
