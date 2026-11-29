{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "myparcelle-ci-wsl";
  uid = 941;
  maxSlots = 4;
  prefix = "myparcelle-ci-wsl";
  tokenFile = "/run/secrets/vars/myparcelle-ci-github-token/token";
  reported = config.clan.core.vars.generators.myparcelle-ci-github-token.files.token.path;
  inherit (import ./myparcelle-ci-images.nix) runnerImage dindImage;
  inherit (import ../../fleet/machines/ci-01/address.nix) blockedJobIPv4;

  # This is an independent nft table, not a change to WSL's iptables firewall.
  # Cover even IPv4-mapped connections at the packet layer and reject all IPv6.
  # Only the NAT uplink is eligible, not the overlay or another host interface.
  rules = pkgs.writeText "myparcelle-ci-wsl-egress.nft" ''
    add table inet myparcelle_ci_wsl
    flush table inet myparcelle_ci_wsl
    add chain inet myparcelle_ci_wsl output { type filter hook output priority filter; policy accept; }
    add rule inet myparcelle_ci_wsl output meta skuid ${toString uid} meta nfproto ipv6 counter reject
    add rule inet myparcelle_ci_wsl output meta skuid ${toString uid} fib daddr type != unicast counter reject
    add rule inet myparcelle_ci_wsl output meta skuid ${toString uid} ip daddr { ${lib.concatStringsSep ", " (blockedJobIPv4 ++ [
      "0.0.0.0/8"
      "127.0.0.0/8"
      "192.0.0.0/24"
      "198.18.0.0/15"
      "224.0.0.0/4"
      "240.0.0.0/4"
    ])} } counter reject
    add rule inet myparcelle_ci_wsl output meta skuid ${toString uid} oifname != "eth0" counter reject
  '';

  # Only these files are visible to the outer rootless engine. In particular
  # there is no root mount, /run/WSL socket, or directory containing drvfs.
  engineRoot = pkgs.runCommand "myparcelle-ci-wsl-engine-root" { } ''
    mkdir -p "$out"/{bin,dev/net,etc,nix/store,proc,run/{host,wrappers},sys,tmp,var/lib}
    for slot in ${lib.concatStringsSep " " (map toString (lib.range 1 maxSlots))}; do
      mkdir -p "$out/run/${prefix}-engine-$slot" "$out/var/lib/${prefix}-engine-$slot"
    done
    ln -s ${pkgs.runtimeShell} "$out/bin/sh"
    printf 'root:x:0:0:root:/root:/bin/sh\n${user}:x:${toString uid}:${toString uid}::/var/lib/%s:/bin/sh\n' ${prefix} > "$out/etc/passwd"
    printf 'root:x:0:\n${user}:x:${toString uid}:\n' > "$out/etc/group"
    printf 'hosts: files dns\npasswd: files\ngroup: files\n' > "$out/etc/nsswitch.conf"
    printf '${user}:265536:65536\n' > "$out/etc/subuid"
    cp "$out/etc/subuid" "$out/etc/subgid"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$out/etc/resolv.conf"
  '';
  daemon = pkgs.writeShellApplication {
    name = "myparcelle-ci-wsl-engine";
    runtimeInputs = [ pkgs.coreutils pkgs.docker ];
    text = ''
      export HOME="$STATE_DIRECTORY"
      export XDG_RUNTIME_DIR="$RUNTIME_DIRECTORY"
      export DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns
      export PATH=/run/wrappers/bin:$PATH
      exec dockerd-rootless --host "unix://$RUNTIME_DIRECTORY/docker.sock" \
        --data-root "$STATE_DIRECTORY/docker" --exec-root "$RUNTIME_DIRECTORY/docker" \
        --pidfile "$RUNTIME_DIRECTORY/docker.pid" --ipv6=false --ip6tables=false --live-restore=false
    '';
  };
  purge = pkgs.writeShellApplication {
    name = "myparcelle-ci-wsl-purge";
    runtimeInputs = [ pkgs.findutils ];
    text = ''
      [[ "$1" =~ ^[1-${toString maxSlots}]$ ]]
      dir="/var/lib/${prefix}-engine-$1"
      find "$dir" -mindepth 1 -maxdepth 1 -xdev -exec rm -rf --one-file-system -- {} +
      [[ -z $(find "$dir" -mindepth 1 -maxdepth 1 -print -quit) ]]
    '';
  };
  manager = pkgs.writeShellApplication {
    name = "ci-burst";
    runtimeInputs = with pkgs; [ coreutils curl docker gawk gnugrep iproute2 jq nftables systemd util-linux ];
    text = ''
      prefix=${prefix}
      max_slots=${toString maxSlots}
      runner_image=${lib.escapeShellArg runnerImage}
      dind_image=${lib.escapeShellArg dindImage}
      token_file=${tokenFile}
      probe=${./myparcelle-ci-wsl-probe.sh}
      verification_id=${builtins.hashString "sha256" "${engineRoot}:${daemon}:${rules}:${runnerImage}:${dindImage}:${./myparcelle-ci-wsl-probe.sh}:${./myparcelle-ci-wsl-control.sh}"}
    '' + builtins.readFile ./myparcelle-ci-wsl-control.sh;
  };
in
{
  assertions = [
    {
      assertion = reported == "/no-such-path" || reported == tokenFile;
      message = "WSL CI expects the per-machine GitHub minting token at ${tokenFile}.";
    }
  ];

  clan.core.vars.generators.myparcelle-ci-github-token = {
    prompts.token = {
      description = "WSL's separate fine-grained tyrode-dev/myParcelle token (repository Administration: write)";
      type = "hidden";
    };
    files.token = {
      secret = true;
      owner = "root";
      group = "root";
      mode = "0400";
    };
    script = ''
      token=$(tr -d '\n' <"$prompts/token")
      [[ "$token" =~ ^[A-Za-z0-9_]{20,}$ ]] || { echo 'Invalid GitHub token' >&2; exit 1; }
      printf '%s\n' "$token" >"$out/token"
    '';
  };

  security.wrappers = {
    newuidmap = { source = "${pkgs.shadow}/bin/newuidmap"; owner = "root"; group = "root"; setuid = true; };
    newgidmap = { source = "${pkgs.shadow}/bin/newgidmap"; owner = "root"; group = "root"; setuid = true; };
  };
  users.groups.${user}.gid = uid;
  users.users.${user} = {
    inherit uid;
    group = user;
    isSystemUser = true;
    subUidRanges = [{ startUid = 265536; count = 65536; }];
    subGidRanges = [{ startGid = 265536; count = 65536; }];
  };

  environment.systemPackages = [ manager ];
  systemd.tmpfiles.rules = [ "d /run/${prefix} 0700 root root -" "d /var/lib/${prefix} 0700 root root -" ];
  systemd.services = {
    "${prefix}-egress" = {
      description = "Host-enforced public-internet-only egress for WSL CI";
      # A stop does not remove the filter, even during switch/shutdown.
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe pkgs.nftables} -f ${rules}";
        ExecReload = "${lib.getExe pkgs.nftables} -f ${rules}";
      };
    };
    "${prefix}-engine@" = {
      description = "Fresh chrooted rootless Docker engine for WSL CI slot %i";
      bindsTo = [ "${prefix}-egress.service" ];
      after = [ "${prefix}-egress.service" ];
      serviceConfig = {
        User = user;
        Group = user;
        RootDirectory = engineRoot;
        BindReadOnlyPaths = [ "/nix/store" "/run/wrappers" ];
        MountAPIVFS = true;
        PrivateDevices = true;
        BindPaths = [ "/dev/net/tun" ];
        DeviceAllow = [ "/dev/net/tun rw" ];
        TemporaryFileSystem = [ "/tmp:mode=1777" ];
        # The launcher needs setuid newuidmap/newgidmap. Do not let the
        # address-family restriction implicitly set NoNewPrivileges: install
        # the filter as root with the system unit, before dropping identity.
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET" ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "~io_uring_setup io_uring_enter io_uring_register" ];
        StateDirectory = "${prefix}-engine-%i";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "${prefix}-engine-%i";
        RuntimeDirectoryMode = "0700";
        ExecStartPre = "+${lib.getExe purge} %i";
        ExecStart = lib.getExe daemon;
        ExecStopPost = "+${lib.getExe purge} %i";
        Delegate = true;
        MemoryHigh = "5G";
        MemoryMax = "6G";
        CPUQuota = "300%";
        CPUWeight = 25;
        IOWeight = 25;
        TasksMax = 4096;
      };
    };
    "${prefix}-slot@" = {
      description = "Disposable myParcelle merge-queue runner (WSL slot %i)";
      serviceConfig = {
        Type = "exec";
        ExecStart = "${lib.getExe manager} run-slot %i";
        ExecStopPost = "${lib.getExe manager} clean-slot %i";
        Restart = "on-failure";
        RestartSec = "15s";
        TimeoutStopSec = "90s";
      };
      startLimitIntervalSec = 0;
      # Do not implicitly stop an active job on a routine generation switch.
      restartIfChanged = false;
      stopIfChanged = false;
    };
  };
}
