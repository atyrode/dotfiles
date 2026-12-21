# Host-local read-only Docker Hub pull-through cache for a CI host
# (tyrode-dev/myParcelle#6267, BP-17b).
#
# Each heavy CI job boots an empty Docker-in-Docker engine, so every job cold-
# pulls its Docker Hub service and build images (`postgres:17-alpine`,
# `axllent/mailpit`, `moby/buildkit`, `oven/bun`, `node`). Running CNCF
# distribution (`services.dockerRegistry`) as a localhost-only pull-through
# proxy eliminates those repeated cold downloads while preserving every CI host
# isolation boundary:
#
#   - Strictly read-only: distribution's `proxy` mode rejects HTTP PUT, POST and
#     DELETE with 405, so untrusted PR jobs cannot push or poison cached layers.
#     `storage.delete.enabled = true` is required solely for the internal TTL
#     expiration scheduler to purge expired cached blobs from disk.
#   - No firewall or TLS coupling: `docker-registry` binds only `127.0.0.1` with
#     `openFirewall = false`, keeping the host's public exposure at TCP 22 alone.
#   - Host loopback stays hidden: rootless Docker keeps slirp4netns's default
#     `--disable-host-loopback` (and the protected user `docker.service` is
#     untouched). Jobs reach only this one mirror port via a root-owned Unix
#     socket (`/run/myparcelle-ci-registry-mirror/mirror.sock`, 0660
#     root:myparcelle-ci) relayed by `systemd-socket-proxyd` (restricted to
#     `127.0.0.1/32` over TCP) and a static TCP-to-Unix
#     bridge mounted read-only into each heavy slot's DinD engine.
#   - Graceful fallback: the inner daemon lists the local mirror first and
#     `https://mirror.gcr.io` second, so a restarting or temporarily unavailable
#     mirror falls back automatically without failing jobs.
#   - Scope boundary: Docker Engine's `registry-mirrors` applies only to
#     `docker.io` pulls; `ghcr.io` and `quay.io` (for example Keycloak images)
#     continue pulling directly unless mirrored separately.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.myparcelle.ciHost.registryMirror;
  socketDirectory = "/run/myparcelle-ci-registry-mirror";
  socketPath = "${socketDirectory}/mirror.sock";

  # Built statically with CGO_ENABLED=0 so it runs inside Alpine `docker:dind`
  # with zero dynamic-linker or Nix-store dependencies. Kept under
  # libexec/atyrode (never on PATH).
  registryBridge = pkgs.stdenvNoCC.mkDerivation {
    pname = "myparcelle-ci-registry-bridge";
    version = "1";
    src = ./myparcelle-ci-registry-bridge.go;
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.go ];
    buildPhase = ''
      export GOCACHE="$TMPDIR/go-cache"
      export HOME="$TMPDIR"
      CGO_ENABLED=0 GOOS=linux GOARCH=${pkgs.go.GOARCH} \
        go build -trimpath -ldflags="-s -w" -o myparcelle-ci-registry-bridge "$src"
    '';
    installPhase = ''
      install -Dm755 myparcelle-ci-registry-bridge "$out/libexec/atyrode/myparcelle-ci-registry-bridge"
    '';
  };
in
{
  options.myparcelle.ciHost.registryMirror = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run a localhost-only read-only Docker Hub pull-through mirror for heavy CI job engines.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 5000;
      description = "Loopback TCP port for the host-side pull-through mirror (and the DinD container's local bridge port).";
    };
    remoteUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://registry-1.docker.io";
      description = "Upstream OCI registry URL for the pull-through cache.";
    };
    ttl = lib.mkOption {
      type = lib.types.str;
      default = "168h";
      description = "Distribution proxy cache TTL for unused blobs and manifests.";
    };
    storagePath = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/docker-registry";
      description = "Host directory holding cached read-only mirror layers.";
    };
    socketDirectory = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      internal = true;
      description = "Root-owned directory holding the Unix socket exposed to the CI account.";
    };
    socketPath = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      internal = true;
      description = "Unix socket path relaying to the localhost pull-through mirror.";
    };
    bridge = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      readOnly = true;
      internal = true;
      description = "Static TCP-to-Unix bridge package mounted read-only into heavy DinD engines when enabled.";
    };
  };

  config = lib.mkMerge [
    {
      myparcelle.ciHost.registryMirror = {
        inherit socketDirectory socketPath;
        bridge = if cfg.enable then registryBridge else null;
      };
    }
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = config.services.dockerRegistry.listenAddress == "127.0.0.1";
          message = "myparcelle-ci-registry-mirror must bind dockerRegistry to 127.0.0.1 only";
        }
        {
          assertion = !config.services.dockerRegistry.openFirewall;
          message = "myparcelle-ci-registry-mirror must never open the host firewall";
        }
        {
          assertion = !(builtins.elem cfg.port config.networking.firewall.allowedTCPPorts);
          message = "myparcelle-ci-registry-mirror port ${toString cfg.port} must not appear in networking.firewall.allowedTCPPorts";
        }
      ];

      services.dockerRegistry = {
        enable = true;
        listenAddress = "127.0.0.1";
        inherit (cfg) port storagePath;
        openFirewall = false;
        # Proxy mode rejects HTTP PUT/POST/DELETE with 405 regardless of this
        # flag, while the internal TTL expiration scheduler requires
        # storage.delete.enabled = true to actually delete expired blobs.
        enableDelete = true;
        extraConfig = {
          log.level = "warn";
          proxy = {
            remoteurl = cfg.remoteUrl;
            inherit (cfg) ttl;
          };
        };
      };

      # Root-owned directory: myparcelle-ci can traverse and connect to the
      # socket, but cannot create, rename or unlink entries here.
      systemd.tmpfiles.rules = [ "d ${socketDirectory} 0750 root myparcelle-ci -" ];

      systemd.sockets.myparcelle-ci-registry-mirror = {
        description = "Unix socket relay for the myParcelle CI pull-through registry mirror";
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = socketPath;
          DirectoryMode = "0750";
          SocketUser = "root";
          SocketGroup = "myparcelle-ci";
          SocketMode = "0660";
          RemoveOnStop = true;
          Service = "myparcelle-ci-registry-mirror.service";
        };
      };

      systemd.services = {
        # CNCF distribution probes proxy.remoteurl/v2/ synchronously at startup,
        # so wait for network-online and retry on transient upstream outages.
        docker-registry = {
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            # distribution v3 enables OTLP trace export to localhost:4318 by
            # default, spamming connection-refused errors with no collector.
            Environment = [ "OTEL_TRACES_EXPORTER=none" ];
            Restart = "on-failure";
            RestartSec = 15;
            MemoryHigh = "512M";
            MemoryMax = "1G";
            CPUWeight = 50;
            TasksMax = 256;
            StateDirectory = "docker-registry";
            StateDirectoryMode = "0700";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "strict";
            ReadWritePaths = [ cfg.storagePath ];
            ProtectControlGroups = true;
            ProtectKernelModules = true;
            ProtectKernelTunables = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            CapabilityBoundingSet = "";
          };
        };

        # Narrow relay from the CI account's Unix socket to 127.0.0.1:<port>
        # only. Keeps host loopback hidden from containers; the TCP backend
        # cannot carry AF_UNIX SCM_RIGHTS ancillary descriptors. Logs to stderr
        # so connection errors while docker-registry is restarting stay visible.
        myparcelle-ci-registry-mirror = {
          description = "Relay myParcelle CI containers to the localhost Docker pull-through mirror";
          after = [ "docker-registry.service" ];
          wants = [ "docker-registry.service" ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString cfg.port}";
            DynamicUser = true;
            Environment = [ "SYSTEMD_LOG_TARGET=console" ];
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            NoNewPrivileges = true;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
            ];
            IPAddressDeny = "any";
            IPAddressAllow = "127.0.0.1/32";
            CapabilityBoundingSet = "";
            SystemCallFilter = [
              "@system-service"
              "~io_uring_setup"
            ];
          };
        };
      };
    })
  ];
}
