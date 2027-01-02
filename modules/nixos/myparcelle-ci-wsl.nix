{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "myparcelle-ci-wsl";
  uid = 941;
  subIdStart = 265536;
  subIdCount = 65536;
  subIdEnd = subIdStart + subIdCount - 1;
  maxSlots = config.services.myparcelle-ci-wsl.maxSlots;
  prefix = "myparcelle-ci-wsl";
  operator = "alex";
  remoteOperator = "wsl-ci-toggle";
  overlay = import ../../fleet/wsl-tern-host.nix;
  controllerPrefix = lib.removeSuffix "\n" (
    builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
  );
  controllerAddress = "${controllerPrefix}::1";
  remotePublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM9Pytwz9LinW9BH+T78GUFuQh+Ztx1mSOCu8aI3qvLj dev-01-wsl-ci-toggle";
  # dev-01's agent administration key (`~/.ssh/wsl-agent-admin`, generated there as `alex`; the private half never
  # leaves it). Unlike the toggle key it opens a normal login for the operator's own account, so what it may do is
  # everything that account may do, `sudo` included (see docs/hosts.md, "WSL agent access").
  agentPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOlYDUalnOspDlMYONkNUb5ah1LxPAGAeX7k/LaoPk5H dev-01-wsl-agent-admin";
  # Renewal is a reviewed change: after this date sshd refuses the key (`Permission denied (publickey)`) until a
  # PR moves it. Current value: 30 days from 2026-12-15.
  agentKeyExpiry = "20270114";
  remoteCommand = lib.getExe remoteToggle;
  remoteIngress = "wsl-ci-toggle-ingress";
  remoteRequires = [
    "wireguard-${overlay.interface}.service"
    "${remoteIngress}.service"
  ];
  remoteIngressRules = pkgs.writeText "${remoteIngress}.nft" ''
    add table inet wsl_ci_toggle
    flush table inet wsl_ci_toggle
    table inet wsl_ci_toggle {
      chain input {
        type filter hook input priority -150; policy accept;
        iifname "${overlay.interface}" ip6 saddr ${controllerAddress} ip6 daddr ${overlay.address} tcp dport 22 accept
        tcp dport 22 drop
      }
    }
  '';
  toggleOperations = [
    "on"
    "off"
    "status"
    # The dev-01 autoscaler's own start and idle stop: `idle-off` keeps a pool the
    # operator started (`on`), which `auto-on` never takes over.
    "auto-on"
    "idle-off"
    # The operator's Discord button, relayed by dev-01: `epoch` is read before
    # the pool state the button is offered for, and `button-on`/`button-off`
    # take `<epoch> <deadline>` on standard input and act only while both hold,
    # checked under the hold lock at the transition itself.
    "epoch"
    "button-on"
    "button-off"
    # The console half of `atyrode apply` (hosts.md, "WSL CI: apply"): only
    # the operator, never the remote toggle identity.
    "apply-drain"
    "apply-abort"
  ];
  consoleOperations = [
    "apply-drain"
    "apply-abort"
  ];
  toggleEnv = verb: lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] verb);
  toggleAction = verb: "org.atyrode.ci-burst.${verb}";
  remoteToggle = pkgs.writeShellApplication {
    name = "ci-burst-remote";
    runtimeInputs = [ pkgs.util-linux ];
    text = ''
      case "''${SSH_ORIGINAL_COMMAND:-}" in
        on|off|status|auto-on|idle-off|epoch|button-on|button-off)
          logger -t ci-burst-remote -- "request: $SSH_ORIGINAL_COMMAND"
          unset SHELL
          exec /run/current-system/sw/bin/ci-burst "$SSH_ORIGINAL_COMMAND"
          ;;
        *)
          logger -t ci-burst-remote -- 'refused: unsupported or missing command'
          echo 'Only on, off, status, auto-on, idle-off, epoch, button-on and button-off are available on this SSH endpoint.' >&2
          exit 64
          ;;
      esac
    '';
  };
  # The PC holds no GitHub credential: its runners are registered by dev-01 (the agents' App broker's `pc-pool` socket,
  # behind the forced command of dev-01's `wsl-pc-registrar` account, ./github-agent-broker.nix), which this key alone
  # reaches, from the registrar UID, over fleet WireGuard. dev-01's host key is pinned here.
  registrarKey = "/run/secrets/vars/myparcelle-ci-pc-registrar/private-key";
  registrarKnownHosts = pkgs.writeText "myparcelle-ci-wsl-registrar-known-hosts" "${controllerAddress} ${lib.removeSuffix "\n" (builtins.readFile ../../fleet/machines/dev-01/ssh-host-ed25519.pub)}\n";
  # Read-only credential for the private warm image: a classic GitHub token with
  # only read:packages, placed root-only.
  registryTokenFile = config.clan.core.vars.generators.myparcelle-ci-ghcr-read.files.token.path;
  reported = config.clan.core.vars.generators.myparcelle-ci-pc-registrar.files.private-key.path;
  images = import ./myparcelle-ci-images.nix;
  inherit (images)
    runnerImage
    dindImage
    serviceImages
    warmImage
    ;
  ciAddress = import ../../fleet/machines/ci-01/address.nix;
  # A PC job reaches no CI host, as a CI host's job reaches none either.
  ciHostIPv4 = map (host: (import (../../fleet/machines + "/${host}/address.nix")).ipv4) (
    import ../../fleet/ci-hosts.nix
  );
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  inherit (ciAddress) blockedJobIPv4;
  address = import ../../fleet/machines/wsl/address.nix;
  natProbe = builtins.head address.publicResolvers;
  networkingMode = config.services.myparcelle-ci-wsl.networkingMode;
  windowsOnLinkIPv4 = blockedJobIPv4 ++ address.windowsOnLinkAdditionalIPv4;
  storageBudget = import ./myparcelle-ci-wsl-storage-budget.nix;
  slotDiskGiB = storageBudget.slotGiB;
  previousSlotDiskGiB = 16;
  legacySingleSlotDiskGiB = 13;
  memoryHighGiB = config.services.myparcelle-ci-wsl.memoryGiB.high;
  memoryMaxGiB = config.services.myparcelle-ci-wsl.memoryGiB.max;
  memoryReserveGiB = config.services.myparcelle-ci-wsl.memoryGiB.reserve;
  # The one-time image fetch runs as this UID, never as root, so that the
  # bandwidth guard can tell its sockets from the rest of the guest's.
  fetchUser = "${prefix}-fetch";
  fetchUid = 942;
  # The GitHub registration/JIT helper (every runner API call) runs as this UID,
  # inside the same marks, ceilings, blocklists and cutoff as the slots.
  registrarUser = "${prefix}-registrar";
  registrarUid = 943;
  fetchRoot = "/var/lib/${prefix}-fetch";
  bandwidthBytes = config.services.myparcelle-ci-wsl.bandwidthMbit * 125000;
  uploadBytes = config.services.myparcelle-ci-wsl.uploadMbit * 125000;
  # Conntrack mark bit of every connection opened by a slot or the fetch.
  ciMark = "0x00100000";
  # The fleet tunnel's own (outer, encrypted) packets. WireGuard builds the outer UDP datagram on the skb of the inner
  # packet it encrypts, so the outer packet keeps the inner packet's socket: tunnelled traffic of a pool UID (the
  # registrar's SSH to dev-01) leaves as a datagram to dev-01's WireGuard endpoint owned by that UID. `meta skuid` then
  # denied it (dev-01's public address is on the pool's IPv4 deny list, and IPv6 is denied whole), and the `ct mark
  # set` rule gave the tunnel's conntrack flow the pool's mark, so the cutoff dropped the tunnel's replies for
  # everybody (15 December: the registrar unreachable, and the tunnel silent whenever an attestation retried).
  # WireGuard sets `fwMark` on every outer packet it sends (SO_MARK takes CAP_NET_ADMIN, or CAP_NET_RAW since Linux
  # 5.17, over the guest's network namespace, and no pool UID holds either; the mark changes no route, as the guest has
  # no `ip rule fwmark`). `tunnelRules` head `output` and `cut_out`:
  # the tunnel's own datagrams to dev-01's WireGuard port, then the registrar's SSH to dev-01 over the overlay, both
  # accepted before the pool's conntrack mark is set, so neither flow carries it and `cut_in` never drops their
  # replies. Every other packet of a pool UID, inside the tunnel or not, stays under the pool's rules.
  tunnelMark = "0xca6c";
  tunnelPort = lib.toInt (
    lib.last (
      lib.splitString ":"
        (builtins.head config.networking.wireguard.interfaces.${overlay.interface}.peers).endpoint
    )
  );
  tunnelRules = chain: ''
    add rule inet myparcelle_ci_wsl ${chain} meta mark ${tunnelMark} udp dport ${toString tunnelPort} accept
    add rule inet myparcelle_ci_wsl ${chain} meta skuid ${toString registrarUid} oifname "${overlay.interface}" ip6 daddr ${controllerAddress} tcp dport 22 accept
  '';

  # This is an independent nft table, not a change to WSL's iptables firewall.
  # Cover even IPv4-mapped connections at the packet layer and reject all IPv6
  # but one destination: the registrar UID's SSH to dev-01's PC registrar over
  # the fleet overlay. Otherwise only the uplink is eligible.
  # The table is replaced whole, so a changed limit or set takes effect.
  rules = pkgs.writeText "myparcelle-ci-wsl-egress.nft" ''
    add table inet myparcelle_ci_wsl
    delete table inet myparcelle_ci_wsl
    add table inet myparcelle_ci_wsl
    add chain inet myparcelle_ci_wsl output { type filter hook output priority filter; policy accept; }
    add chain inet myparcelle_ci_wsl input { type filter hook input priority filter; policy accept; }
    # The cutoff chains run before everything else and are empty while the pool
    # is on; `ci-burst off` fills them (cutRules) with one atomic nft
    # transaction (no lock, no network) and `on` / attestation empty them. Their
    # rules are runtime state: the attested policy fingerprint ignores them.
    add chain inet myparcelle_ci_wsl cut_out { type filter hook output priority filter - 10; policy accept; }
    add chain inet myparcelle_ci_wsl cut_in { type filter hook input priority filter - 10; policy accept; }
    add counter inet myparcelle_ci_wsl cut_dropped
    add counter inet myparcelle_ci_wsl deny_tcp
    add counter inet myparcelle_ci_wsl deny_udp
    # Per destination deny counters, so that the verifier can attribute each
    # denial to its canary while probing all of them at once. Diagnostic
    # only: a full set skips the update and the next rule still drops.
    add set inet myparcelle_ci_wsl denied4 { type ipv4_addr . inet_proto . inet_service; flags dynamic,timeout; timeout 1h; size 4096; }
    add set inet myparcelle_ci_wsl denied6 { type ipv6_addr . inet_proto . inet_service; flags dynamic,timeout; timeout 1h; size 4096; }
    add chain inet myparcelle_ci_wsl deny
    add rule inet myparcelle_ci_wsl deny meta l4proto tcp counter name deny_tcp
    add rule inet myparcelle_ci_wsl deny meta l4proto udp counter name deny_udp
    add rule inet myparcelle_ci_wsl deny meta nfproto ipv4 meta l4proto { tcp, udp } update @denied4 { ip daddr . meta l4proto . th dport counter }
    add rule inet myparcelle_ci_wsl deny meta nfproto ipv6 meta l4proto { tcp, udp } update @denied6 { ip6 daddr . meta l4proto . th dport counter }
    add rule inet myparcelle_ci_wsl deny drop
    # The pool's two ceilings, each one token bucket shared by every slot
    # (rootless Docker's network helper runs as the engine UID) and the image
    # fetch: downloads (packets arriving for a marked connection) are held to
    # bandwidthMbit, uploads (artifacts, logs, cache saves) to uploadMbit.
    # pool_up and pool_down count what the ceiling let through (what really
    # crossed the line); pool_*_dropped what it dropped instead; `ci-burst status` reports them as the day's traffic.
    add limit inet myparcelle_ci_wsl bandwidth_down { rate over ${toString bandwidthBytes} bytes/second burst ${toString (bandwidthBytes / 4)} bytes }
    add limit inet myparcelle_ci_wsl bandwidth_up { rate over ${toString uploadBytes} bytes/second burst ${toString (uploadBytes / 4)} bytes }
    add counter inet myparcelle_ci_wsl pool_down
    add counter inet myparcelle_ci_wsl pool_down_dropped
    add counter inet myparcelle_ci_wsl pool_up
    add counter inet myparcelle_ci_wsl pool_up_dropped
    # The tunnel's own datagrams and the registrar's SSH, first (see tunnelMark).
    ${tunnelRules "output"}
    add rule inet myparcelle_ci_wsl output meta skuid { ${toString uid}, ${toString fetchUid}, ${toString registrarUid} } ct mark set ct mark or ${ciMark}
    add rule inet myparcelle_ci_wsl output ct mark and ${ciMark} == ${ciMark} limit name "bandwidth_up" counter name pool_up_dropped drop
    add rule inet myparcelle_ci_wsl output ct mark and ${ciMark} == ${ciMark} counter name pool_up
    add rule inet myparcelle_ci_wsl input ct mark and ${ciMark} == ${ciMark} limit name "bandwidth_down" counter name pool_down_dropped drop
    add rule inet myparcelle_ci_wsl input ct mark and ${ciMark} == ${ciMark} counter name pool_down
    add rule inet myparcelle_ci_wsl output meta skuid { ${toString uid}, ${toString fetchUid}, ${toString registrarUid} } meta nfproto ipv6 goto deny
    add rule inet myparcelle_ci_wsl output meta skuid { ${toString uid}, ${toString fetchUid}, ${toString registrarUid} } ip daddr { ${
      lib.concatStringsSep ", " (
        blockedJobIPv4 ++ ciHostIPv4 ++ [ devAddress.ipv4 ] ++ address.blockedAdditionalIPv4
      )
    } } goto deny
    add rule inet myparcelle_ci_wsl output meta skuid ${toString uid} oifname != $uplink goto deny
  '';

  # Mirrored: the guest owns the host's LAN IPv4 and global IPv6 addresses, and WSL masks the
  # guest's own firewall, so this table is the guest's inbound default. It is its own table and
  # unit, loaded at boot whether or not the pool is on, held or disabled (the egress table is
  # replaced on demand). Nothing new may start a TCP or UDP flow towards the guest from the LAN
  # or any interface but loopback (`lo`, and `loopback0`, the device WSL routes the mirrored
  # IPv4 localhost through) and the fleet overlay (toggle sshd, Tern); dev-01's UDP is exempt
  # so a tunnel whose conntrack entry expired is never cut. Replies to the guest's own flows
  # are established, not new. The Hyper-V firewall that blocks inbound to the VM is the outer
  # barrier; the Windows phase reads it. No counters: the receipt fingerprints these rules.
  inboundRules = pkgs.writeText "myparcelle-ci-wsl-inbound.nft" ''
    add table inet myparcelle_ci_wsl_inbound
    delete table inet myparcelle_ci_wsl_inbound
    add table inet myparcelle_ci_wsl_inbound
    add chain inet myparcelle_ci_wsl_inbound input { type filter hook input priority filter; policy accept; }
    add rule inet myparcelle_ci_wsl_inbound input iifname != { "lo", "loopback0", "${overlay.interface}" } meta l4proto udp ct state new ip saddr ${devAddress.ipv4} accept
    add rule inet myparcelle_ci_wsl_inbound input iifname != { "lo", "loopback0", "${overlay.interface}" } meta l4proto udp ct state new ip6 saddr ${devAddress.ipv6} accept
    add rule inet myparcelle_ci_wsl_inbound input iifname != { "lo", "loopback0", "${overlay.interface}" } meta l4proto { tcp, udp } ct state new drop
  '';

  # Cut: every packet of the pool (engine, fetch and registrar UIDs, and any
  # connection one of them opened) is dropped in both directions at the first
  # hook, but for the tunnel's own datagrams and the registrar's SSH to dev-01
  # (tunnelRules, first). Every connection of the pool carries the mark from its
  # first packet (set at the output hook, kept by conntrack), so its inbound
  # packets are marked too; nothing else of the guest is touched.
  cutBodyText = ''
    ${tunnelRules "cut_out"}
    add rule inet myparcelle_ci_wsl cut_out meta skuid { ${toString uid}, ${toString fetchUid}, ${toString registrarUid} } counter name cut_dropped drop
    add rule inet myparcelle_ci_wsl cut_out ct mark and ${ciMark} == ${ciMark} counter name cut_dropped drop
    add rule inet myparcelle_ci_wsl cut_in ct mark and ${ciMark} == ${ciMark} counter name cut_dropped drop
  '';
  cutBody = pkgs.writeText "myparcelle-ci-wsl-cutoff-body.nft" cutBodyText;
  # It creates the table, chains and counter if absent (identical declarations
  # are accepted when present), so a stop never depends on the egress unit.
  cutRules = pkgs.writeText "myparcelle-ci-wsl-cutoff.nft" ''
    add table inet myparcelle_ci_wsl
    add chain inet myparcelle_ci_wsl cut_out { type filter hook output priority filter - 10; policy accept; }
    add chain inet myparcelle_ci_wsl cut_in { type filter hook input priority filter - 10; policy accept; }
    add counter inet myparcelle_ci_wsl cut_dropped
    flush chain inet myparcelle_ci_wsl cut_out
    flush chain inet myparcelle_ci_wsl cut_in
    ${cutBodyText}
  '';
  # The table's replacement carries its cut state in the same transaction.
  rulesCut = pkgs.concatText "myparcelle-ci-wsl-egress-cut.nft" [
    rules
    cutBody
  ];
  liftRules = pkgs.writeText "myparcelle-ci-wsl-lift.nft" ''
    flush chain inet myparcelle_ci_wsl cut_out
    flush chain inet myparcelle_ci_wsl cut_in
  '';

  egress = pkgs.writeShellApplication {
    name = "myparcelle-ci-wsl-egress";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.util-linux
      pkgs.jq
      pkgs.nftables
    ];
    text = ''
      # The one uplink of the engine UID. NAT mode always names it eth0; under
      # mirrored networking it is whatever interface carries the route to the
      # probe, which the guest takes from the host and which may not be eth0.
      read -r gateway uplink < <(ip -j -4 route get ${natProbe} | jq -er '.[0] | select(.gateway != null) | "\(.gateway) \(.dev)"')
      [[ $gateway =~ ^(10|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9.]+$ ]]
      [[ $uplink =~ ^[a-zA-Z0-9._-]{1,15}$ ]]
      # Only a VM that really runs NAT must have eth0 here: a rollback to NAT is activated
      # while the VM is still mirrored, and the controller refuses the pool until the restart.
      if [[ $(/bin/wslinfo --networking-mode 2>/dev/null) == nat ]]; then [[ $uplink == eth0 ]]; fi
      # The table is replaced whole, and the pool is CUT unless something lifted
      # the cut (on, an attestation): the replacement carries that state in the
      # SAME nft transaction, serialised with every cut transition by the hold lock.
      exec 5>/run/${prefix}/hold
      flock 5
      if [[ -e /run/${prefix}/lifted ]]; then nft -D "uplink=\"$uplink\"" -f ${rules}; else nft -D "uplink=\"$uplink\"" -f ${rulesCut}; fi
      exec 5>&-
      # Use one pinned next hop for this UID. A new connected route in the
      # guest's main routing table never becomes a path for a live worker.
      # If the pinned route disappears, fall through to unreachable, not main.
      table=${toString uid}
      existing=$(ip -4 -j route show table all | jq -ce --arg t "$table" '[.[] | select((.table | tostring) == $t)]')
      if [[ $existing == '[]' ]]; then
        ip -4 route add table "$table" default via "$gateway" dev "$uplink" onlink
      else
        jq -e --arg gateway "$gateway" --arg uplink "$uplink" 'length == 1 and .[0].dst == "default" and .[0].dev == $uplink and .[0].gateway == $gateway' <<<"$existing" >/dev/null
      fi
      for priority in 1942 1941; do
        if [[ $priority == 1942 ]]; then verdict=(unreachable); else verdict=(lookup "$table"); fi
        rule=$(ip -4 rule show priority "$priority")
        if [[ -z $rule ]]; then
          ip -4 rule add priority "$priority" uidrange "$table-$table" "''${verdict[@]}"
        else
          [[ $rule =~ ^$priority:[[:space:]]+from\ all\ uidrange\ $table-$table\ ''${verdict[*]}$ ]]
        fi
      done
    '';
  };

  # Linux ignores RLIMIT_CORE=0 when core_pattern pipes to a userspace
  # handler. The engine, fetcher and registrar must not pass memory to it:
  # the fetcher and registrar handle credentials.
  coreFilter = pkgs.writeShellApplication {
    name = "wsl-ci-core";
    text = ''
      crashing_uid=''${2:-}
      if [[ $crashing_uid =~ ^[0-9]+$ ]] &&
         (( crashing_uid == ${toString uid} || crashing_uid == ${toString fetchUid} ||
            crashing_uid == ${toString registrarUid} ||
            (crashing_uid >= ${toString subIdStart} && crashing_uid <= ${toString subIdEnd}) )); then
        exit 0
      fi
      exec ${config.systemd.package}/lib/systemd/systemd-coredump "$@"
    '';
  };
  corePattern = "|${lib.getExe coreFilter} %P %u %g %s %t %c %h %d %F %I";

  # Only these files are visible to the outer rootless engine. In particular
  # there is no root mount, /run/WSL socket, or directory containing drvfs.
  engineRoot = pkgs.runCommand "myparcelle-ci-wsl-engine-root" { } ''
    mkdir -p "$out"/{bin,dev/net,etc,nix/store,proc,run/{host,wrappers/bin,${prefix}-engine},sys,tmp,var/lib/${prefix}-engine}
    touch "$out"/run/wrappers/bin/{newuidmap,newgidmap}
    mkdir -p "$out/run/${prefix}/engine-template"
    for slot in ${lib.concatStringsSep " " (map toString (lib.range 1 maxSlots))}; do
      mkdir -p "$out/run/${prefix}-engine-$slot"
    done
    ln -s ${pkgs.runtimeShell} "$out/bin/sh"
    ln -s /run "$out/var/run"
    printf '127.0.0.1 localhost\n::1 localhost\n' > "$out/etc/hosts"
    printf 'root:x:0:0:root:/root:/bin/sh\n${user}:x:${toString uid}:${toString uid}::/var/lib/${prefix}-engine:/bin/sh\n' > "$out/etc/passwd"
    printf 'root:x:0:\n${user}:x:${toString uid}:\n' > "$out/etc/group"
    printf 'hosts: files dns\npasswd: files\ngroup: files\n' > "$out/etc/nsswitch.conf"
    printf '${user}:${toString subIdStart}:${toString subIdCount}\n' > "$out/etc/subuid"
    cp "$out/etc/subuid" "$out/etc/subgid"
    printf 'nameserver %s\n' ${lib.escapeShellArgs address.publicResolvers} > "$out/etc/resolv.conf"
  '';
  daemon = pkgs.writeShellApplication {
    name = "myparcelle-ci-wsl-engine";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.docker
    ];
    text = ''
      export HOME="$STATE_DIRECTORY"
      export TMPDIR="$STATE_DIRECTORY/tmp"
      export XDG_RUNTIME_DIR=/run/${prefix}-engine
      export DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export PATH=/run/wrappers/bin:$PATH
      mkdir -p "$TMPDIR"
      exec dockerd-rootless --host "unix://$XDG_RUNTIME_DIR/docker.sock" \
        --data-root "$STATE_DIRECTORY/docker" --exec-root "$XDG_RUNTIME_DIR/exec" \
        --pidfile "$XDG_RUNTIME_DIR/docker.pid" --ipv6=false --ip6tables=false --live-restore=false \
        >>"$STATE_DIRECTORY/daemon.log" 2>&1
    '';
  };
  engineService = directory: {
    description = "Fresh chrooted rootless Docker engine for WSL CI slot %i";
    bindsTo = [
      "${prefix}-egress.service"
      "${prefix}-slice@%i.service"
    ];
    after = [
      "${prefix}-egress.service"
      "${prefix}-slice@%i.service"
    ];
    serviceConfig = {
      User = user;
      Group = user;
      RootDirectory = engineRoot;
      BindReadOnlyPaths = [
        "/nix/store:/nix/store:norbind"
        "/run/wrappers/bin/newuidmap"
        "/run/wrappers/bin/newgidmap"
      ];
      MountAPIVFS = true;
      BindLogSockets = false;
      ProtectProc = "invisible";
      MountFlags = "private";
      PrivateDevices = true;
      DeviceAllow = [ "/dev/net/tun rw" ];
      TemporaryFileSystem = [ "/tmp:mode=1777" ];
      # NixOS supplies capability-bearing newuidmap/newgidmap. Do not let the
      # address-family restriction implicitly set NoNewPrivileges: install
      # the filter as root with the system unit, before dropping identity.
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
        "AF_PACKET"
      ];
      SystemCallArchitectures = "native";
      # Node 24 probes io_uring_setup before JavaScript runs. Report the
      # API unavailable rather than killing the process; still deny all
      # three syscalls, including to nested privileged containers.
      SystemCallFilter = [ "~io_uring_setup:ENOSYS io_uring_enter:ENOSYS io_uring_register:ENOSYS" ];
      BindPaths = [
        # Docker persists absolute paths (notably local volume mounts).
        # Every engine sees the same paths, backed by only its instance.
        "/var/lib/${directory}:/var/lib/${prefix}-engine"
        "/run/${directory}:/run/${prefix}-engine"
        "/dev/net/tun"
      ];
      Environment = [ "STATE_DIRECTORY=/var/lib/${prefix}-engine" ];
      RuntimeDirectory = directory;
      RuntimeDirectoryMode = "0700";
      ExecStart = lib.getExe daemon;
      TimeoutStopSec = "20s";
      Delegate = true;
      MemoryHigh = "${toString memoryHighGiB}G";
      MemoryMax = "${toString memoryMaxGiB}G";
      MemorySwapMax = 0;
      LimitCORE = 0;
      # Within the pool's shared budget (systemd.slices below).
      Slice = "${prefix}.slice";
      CPUQuota = "600%";
      CPUWeight = 25;
      IOWeight = 25;
      TasksMax = 4096;
    };
  };
  storage = pkgs.writeShellApplication {
    name = "myparcelle-ci-wsl-storage";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.e2fsprogs
      pkgs.lvm2
      pkgs.util-linux
    ];
    text = ''
      action=$1
      number=$2
      case "$action:$number" in
        start:template|stop:template|inspect:template|publish:template|start:[0-${toString maxSlots}]|stop:[0-${toString maxSlots}]|inspect:[1-${toString maxSlots}]) ;;
        prepare:[1-${toString maxSlots}]|resize:[1-${toString maxSlots}]|reconcile:0) ;;
        *) exit 64 ;;
      esac
      umask 077
      install -d -m 0700 /run/${prefix} /var/lib/${prefix}
      exec 9>/run/${prefix}/storage-lock
      flock 9
      image=/var/lib/${prefix}/jobs.img
      staging=/var/lib/${prefix}/template.next
      sealed=/var/lib/${prefix}/template.img
      control_bytes=$((64 * 1024 * 1024))
      slot_bytes=$((${toString slotDiskGiB} * 1024 * 1024 * 1024))

      if [[ $action == prepare ]]; then
        [[ ! -e $image && ! -L $image ]]
        next=$(mktemp /var/lib/${prefix}/.store.XXXXXX)
        loop=
        trap 'if [[ -n $loop ]]; then losetup --detach "$loop"; fi; rm -f -- "$next"' EXIT
        fallocate --length "$((control_bytes + number * slot_bytes))" -- "$next"
        loop=$(losetup --find --show --sizelimit "$control_bytes" "$next")
        mkfs.ext4 -E nodiscard,lazy_itable_init=0,lazy_journal_init=0 -q -F "$loop"
        losetup --detach "$loop"
        loop=
        sync "$next"
        mv -T -- "$next" "$image"
        sync /var/lib/${prefix}
        exit 0
      fi

      if [[ $action == resize || $action == reconcile ]]; then
        ${builtins.readFile ./myparcelle-ci-wsl-store-resize.sh}
        wsl_slot_store_resize "$action" "$image" "$control_bytes" "$slot_bytes" "$number"
        exit 0
      fi

      dir="/var/lib/${prefix}-engine-$number"
      if [[ $number == template ]]; then dir=/var/lib/${prefix}/engine-template; fi
      if [[ $action == publish ]]; then
        [[ -f $staging && ! -L $staging && $(stat -c %s "$staging") == "$slot_bytes" ]]
        if mountpoint --quiet "$dir"; then
          echo 'Refusing to publish a mounted template' >&2
          exit 1
        fi
        attached=$(losetup --list --noheadings --output NAME --associated "$staging")
        [[ -z $attached ]]
        chmod 0400 "$staging"
        sync "$staging"
        mv -T -- "$staging" "$sealed"
        sync /var/lib/${prefix}
        exit 0
      fi

      mapper="${prefix}-snapshot-$number"
      ref="${prefix}-$number"
      if [[ $number == 0 ]]; then
        dir=/var/lib/${prefix}/control
        offset=0
        extent=$control_bytes
      elif [[ $number != template ]]; then
        offset=$((control_bytes + (number - 1) * slot_bytes))
        extent=$slot_bytes
      fi

      # Default losetup references on the pre-snapshot backend are the
      # canonical backing path. A separately tagged loop on the same bytes
      # is not ours, even if its offset and length happen to match.
      legacy_loops() {
        if [[ $number == template || ! -f $image ]]; then return 0; fi
        losetup --list --raw --noheadings --output NAME,MAJ:MIN,OFFSET,SIZELIMIT,REF --associated "$image" |
          while read -r loop dev off limit label; do
            if [[ $off == "$offset" && $limit == "$extent" && $label == "$image" ]]; then printf '%s %s\n' "$loop" "$dev"; fi
          done
      }

      # An inactive slice may still be mounted after a busy umount. Never
      # unmount a foreign filesystem that appeared at the same pathname.
      mounted_source() {
        mounted=no
        [[ -d $dir ]] || return 0
        local rc=0 source dev fs root loops candidate tag
        mountpoint -q "$dir" || rc=$?
        if ((rc == 32)); then return 0; fi
        ((rc == 0)) || return "$rc"
        source=$(findmnt -rn -M "$dir" -o MAJ:MIN,FSTYPE,FSROOT)
        [[ $source != *$'\n'* ]] || return 1
        read -r dev fs root <<<"$source"
        [[ $dev =~ ^[0-9]+:[0-9]+$ && $fs == ext4 && $root == / ]] || return 1
        mounted=yes
        if [[ $number != template && $number != 0 && -f /sys/dev/block/$dev/dm/name &&
              $(<"/sys/dev/block/$dev/dm/name") == "$mapper" ]]; then return 0; fi
        if [[ $number == template ]]; then
          loops=$(losetup --list --raw --noheadings --output MAJ:MIN,REF)
          while read -r candidate tag; do
            if [[ $candidate == "$dev" && $tag == "$ref-stage" ]]; then return 0; fi
          done <<<"$loops"
        else
          loops=$(legacy_loops)
          while read -r _ candidate; do
            if [[ $candidate == "$dev" ]]; then return 0; fi
          done <<<"$loops"
        fi
        echo "Unrecognized mount source $dev for $dir; leaving it mounted" >&2
        return 1
      }

      # Use the same ownership census for teardown and its independent receipt.
      # A successful detach ioctl may only mark a busy loop for autoclear.
      devices() {
        local mode=$1 mappings name attached loop label
        resources=clean
        if [[ $number != 0 && $number != template ]]; then
          mappings=$(dmsetup info --columns --noheadings -o name)
          while read -r name; do
            if [[ $name == "$mapper" ]]; then
              resources=residue
              if [[ $mode == stop ]]; then dmsetup remove --noudevsync --noudevrules "$mapper"; fi
            fi
          done <<<"$mappings"
        fi
        # Also recognize loops created by the previous direct-ext4 backend
        # and the untagged control loop. Never detach another slot's extent.
        if [[ $number != template ]]; then
          attached=$(legacy_loops)
          while read -r loop _; do
            [[ -n $loop ]] || continue
            resources=residue
            if [[ $mode == stop ]]; then losetup --detach "$loop"; fi
          done <<<"$attached"
        fi
        if [[ $number == 0 ]]; then return; fi
        # Tags are assigned by the loop setup ioctl itself. Recover even if
        # setup was killed before recording a device number, or publication
        # unlinked this slot's origin. Never detach another generation's loop.
        attached=$(losetup --list --raw --noheadings --output NAME,REF)
        while read -r loop label; do
          case "$label" in
            "$ref-origin"|"$ref-cow"|"$ref-stage")
              resources=residue
              if [[ $mode == stop ]]; then losetup --detach "$loop"; fi
              ;;
          esac
        done <<<"$attached"
      }

      if [[ $action == inspect ]]; then
        mounted_source
        devices inspect
        if [[ $mounted == yes ]]; then resources=residue; fi
        printf '%s\n' "$resources"
        exit 0
      fi

      cleanup() {
        mounted_source
        if [[ $mounted == yes ]]; then umount -- "$dir"; fi
        devices stop
        if [[ $resources == residue ]]; then
          for _ in {1..20}; do
            devices inspect
            if [[ $resources == clean ]]; then return 0; fi
            sleep 0.1
          done
          echo "Storage devices still attached to $number after stop" >&2
          return 1
        fi
      }

      # Use 4 KiB logical sectors so direct I/O works on 4Kn backing devices.
      attach() { losetup --find --show --sector-size 4096 --direct-io=on "$@"; }

      cleanup
      [[ $action == start ]] || exit 0
      trap cleanup EXIT
      install -d -m 0700 "$dir"
      case "$number" in
        0)
          [[ -f $image && ! -L $image && $(stat -c %s "$image") -ge $control_bytes ]]
          device=$(losetup --find --show --sizelimit "$control_bytes" "$image")
          ;;
        template)
          # Never re-open a sealed generation for writing. Allocate only the
          # blocks populated by formatting and loading the bounded staging FS.
          [[ ! -e $staging && ! -L $staging ]]
          truncate --size "$slot_bytes" -- "$staging"
          device=$(attach --loop-ref "$ref-stage" "$staging")
          mkfs.ext4 -E nodiscard,lazy_itable_init=0,lazy_journal_init=0 -q -F "$device"
          ;;
        *)
          [[ -f $image && ! -L $image && $(stat -c %s "$image") -ge $((offset + slot_bytes)) ]]
          [[ -f $sealed && ! -L $sealed && $(stat -c '%a:%s' "$sealed") == "400:$slot_bytes" ]]
          origin=$(attach --loop-ref "$ref-origin" --read-only "$sealed")
          [[ $(blockdev --getro "$origin") == 1 ]]
          cow=$(attach --loop-ref "$ref-cow" --offset "$offset" --sizelimit "$slot_bytes" "$image")
          # No snapshot-origin target: the origin itself cannot change. N
          # keeps exceptions in memory; stale bytes from old jobs are never
          # read as metadata. Do not pass discards through to the fixed store.
          dmsetup create "$mapper" --noudevsync --noudevrules \
            --table "0 $((slot_bytes / 512)) snapshot $origin $cow N 128"
          # /dev/mapper aliases are udev policy. devtmpfs supplies the
          # kernel block node as soon as the mapping is active, also on WSL.
          read -r minor < <(dmsetup info --columns --noheadings -o minor "$mapper")
          [[ $minor =~ ^[0-9]+$ ]]
          device="/dev/dm-$minor"
          ;;
      esac
      mount -o nodev,nosuid,noatime -- "$device" "$dir"
      mount --make-private "$dir"
      if [[ $number != 0 ]]; then chown ${toString uid}:${toString uid} "$dir"; fi
      chmod 0700 "$dir"
      trap - EXIT
    '';
  };
  # Authorize three fixed, zero-argument executables, not a privileged
  # dispatcher or systemd's general manage-units API.
  toggles = lib.genAttrs toggleOperations (
    verb:
    pkgs.writeShellApplication {
      name = "ci-burst-${verb}";
      text = ''
        [[ $# == 0 ]] || exit 64
        exec /run/current-system/sw/bin/ci-burst ${verb}
      '';
    }
  );
  togglePolicy = pkgs.writeTextDir "share/polkit-1/actions/org.atyrode.ci-burst.policy" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <policyconfig>
      ${lib.concatMapStringsSep "\n" (verb: ''
        <action id="${toggleAction verb}">
          <description>Run ci-burst ${verb} for the myParcelle WSL backup runners</description>
          <message>Authorization is required to run ci-burst ${verb}</message>
          <defaults>
            <allow_any>no</allow_any>
            <allow_inactive>no</allow_inactive>
            <allow_active>no</allow_active>
          </defaults>
          <annotate key="org.freedesktop.policykit.exec.path">${lib.getExe toggles.${verb}}</annotate>
        </action>
      '') toggleOperations}
    </policyconfig>
  '';
  budget = import ./myparcelle-ci-wsl-budget.nix config.services.myparcelle-ci-wsl.attestBudget;
  autoUnit = "${prefix}-attest-auto.service";
  # The legacy persistent request was itself the PathChanged trigger. An
  # already loaded old .path could launch the previous manager while the
  # switch still held the lease. Do not write to that trigger on upgrade.
  attestRequest = "/var/lib/${prefix}/attest-pending";
  attestWake = "/run/${prefix}/attest-wake";
  attest = import ./myparcelle-ci-wsl-attest.nix {
    inherit
      pkgs
      networkingMode
      operator
      autoUnit
      budget
      ;
  };
  # Pinned references are verified by digest; signatures are not used.
  skopeoPolicy = pkgs.writeText "myparcelle-ci-wsl-skopeo-policy.json" (
    builtins.toJSON {
      default = [ { type = "reject"; } ];
      # The repositories of every pinned image, as normalized by
      # myparcelle-ci-wsl-images.py reference (a check compares them).
      transports.docker = lib.genAttrs (lib.unique (
        map (images.repositoryOf lib) (
          [
            runnerImage
            dindImage
          ]
          ++ serviceImages
          ++ lib.optional (warmImage != null) warmImage
        )
      )) (_: [ { type = "insecureAcceptAnything"; } ]);
    }
  );
  manager = pkgs.writeShellApplication {
    name = "ci-burst";
    runtimeInputs = with pkgs; [
      bash
      coreutils
      curl
      diffutils
      docker
      findutils
      gawk
      gnugrep
      iproute2
      jq
      lvm2
      nftables
      openssh
      python3
      skopeo
      systemd
      util-linux
    ];
    text = ''
      export WSL_CI_OPERATOR=${lib.escapeShellArg operator}
      export WSL_CI_REMOTE_OPERATOR=${lib.escapeShellArg remoteOperator}
      export WSL_CI_CLI=${lib.escapeShellArg "/run/current-system/sw/bin/ci-burst"}
      if [[ ''${1:-} == attest-auto ]]; then
        export WSL_CI_AUTO_MANAGER
        WSL_CI_AUTO_MANAGER=$(readlink -f "$0")
      fi
      ${lib.concatMapStringsSep "\n" (
        verb: "export WSL_CI_TOGGLE_${toggleEnv verb}=${lib.getExe toggles.${verb}}"
      ) toggleOperations}
      if (( EUID != 0 )); then
        if [[ $# == 1 ]]; then
          case "$1" in
            ${lib.concatMapStringsSep "\n" (verb: ''
              ${verb}) exec /run/wrappers/bin/pkexec --disable-internal-agent "$WSL_CI_TOGGLE_${toggleEnv verb}" ;;
            '') toggleOperations}
          esac
        fi
        echo 'ci-burst: unprivileged usage: ci-burst on | off | status | auto-on | idle-off | epoch | button-on | button-off' >&2
        echo 'At the console, off holds the pool and on releases it.' >&2
        exit 64
      fi
      export WSL_CI_ATTEST=${lib.getExe attest}
      if [[ ''${1:-} == attest ]]; then
        shift
        [[ -t 1 ]] || { echo 'FAIL: use the managed WSL console'; exit 1; }
        "$WSL_CI_ATTEST" "$@" 2>&1 | TZ=UTC awk '{ print strftime("%Y-%m-%dT%H:%M:%SZ"), $0; fflush() }'
        exit
      fi
      export WSL_CI_NAT_PROBE=${lib.escapeShellArg natProbe}
      export WSL_CI_NETWORKING_MODE=${lib.escapeShellArg networkingMode}
      export WSL_CI_METADATA_IPV4=${lib.escapeShellArg address.metadataIPv4}
      export WSL_CI_WINDOWS_ONLINK_IPV4=${lib.escapeShellArg (builtins.toJSON windowsOnLinkIPv4)}
      export WSL_CI_MEMORY_HIGH_GIB=${toString memoryHighGiB}
      export WSL_CI_MEMORY_MAX_GIB=${toString memoryMaxGiB}
      export WSL_CI_MEMORY_RESERVE_GIB=${toString memoryReserveGiB}
      export WSL_CI_PREVIOUS_DISK_GIB=${toString previousSlotDiskGiB}
      export WSL_CI_LEGACY_SINGLE_DISK_GIB=${toString legacySingleSlotDiskGiB}
      export WSL_CI_SEED_HEADROOM_GIB=${toString storageBudget.seedHeadroomGiB}
      export WSL_CI_HOLD_LIB=${./myparcelle-ci-wsl-hold.sh}
      # This generation's binfmt.d file, holding the WSLInterop line the probes re-register if it goes missing.
      export WSL_CI_BINFMT_CONF=${config.environment.etc."binfmt.d/nixos.conf".source}
      export WSL_CI_PROCESSES=${./myparcelle-ci-wsl-processes.py}
      export WSL_CI_ENGINE_STOP=${./myparcelle-ci-wsl-engine-stop.py}
      export WSL_CI_SLOT_REPORT=${./myparcelle-ci-wsl-slot-report.sh}
      export WSL_CI_COUNTS=${./myparcelle-ci-wsl-counts.sh}
      export WSL_CI_SLOTS=${./myparcelle-ci-wsl-slots.sh}
      export WSL_CI_AUTO=${./myparcelle-ci-wsl-auto.sh}
      export WSL_CI_REPORT=${./myparcelle-ci-wsl-report.sh}
      export WSL_CI_CUT_RULES=${cutRules}
      export WSL_CI_LIFT_RULES=${liftRules}
      export WSL_CI_DOWN_MBIT=${toString config.services.myparcelle-ci-wsl.bandwidthMbit}
      export WSL_CI_UP_MBIT=${toString config.services.myparcelle-ci-wsl.uploadMbit}
      export WSL_CI_IMAGES=${./myparcelle-ci-wsl-images.py}
      export WSL_CI_FETCH_RESOLV_CONF=${engineRoot}/etc/resolv.conf
      export WSL_CI_SKOPEO_POLICY=${skopeoPolicy}
      export WSL_CI_SERVICE_IMAGES=${lib.escapeShellArg (lib.concatStringsSep "\n" serviceImages)}
      export WSL_CI_WARM_IMAGE=${lib.escapeShellArg (if warmImage == null then "" else warmImage)}
      export WSL_CI_REGISTRY_TOKEN_FILE=${lib.escapeShellArg registryTokenFile}
      export WSL_CI_AUTH_REPOSITORY=${
        lib.escapeShellArg (if warmImage == null then "" else images.repositoryOf lib warmImage)
      }
      export WSL_CI_FETCH_UID=${toString fetchUid}
      export WSL_CI_REG_UID=${toString registrarUid}
      export WSL_CI_REGISTRAR_HOST=${controllerAddress}
      export WSL_CI_REGISTRAR_KNOWN_HOSTS=${registrarKnownHosts}
      export WSL_CI_FETCH_USER=${fetchUser}
      export WSL_CI_FETCH_ROOT=${fetchRoot}
      export WSL_CI_ATTEST_HOST_SECONDS=${toString budget.hostSeconds}
      export WSL_CI_ATTEST_SLOT_SECONDS=${toString budget.slotSeconds}
      export WSL_CI_ATTEST_PROBE_SECONDS=${toString budget.probeSeconds}
      export WSL_CI_ATTEST_LISTENER_SECONDS=${toString budget.listenerSeconds}
      exec ${lib.getExe pkgs.bash} -e -u -o pipefail ${./myparcelle-ci-wsl-control.sh} \
        ${prefix} ${toString maxSlots} ${toString slotDiskGiB} \
        ${
          lib.escapeShellArgs [
            runnerImage
            dindImage
            registrarKey
          ]
        } ${./myparcelle-ci-wsl-probe.sh} \
        ${./myparcelle-ci-wsl-canary.py} ${
          lib.escapeShellArgs [
            ciAddress.ipv4
            devAddress.ipv4
          ]
        } \
        ${lib.getExe storage} ${
          lib.escapeShellArgs [
            (toString uid)
            (toString subIdStart)
            (toString subIdEnd)
            corePattern
          ]
        } "$@"
    '';
  };
in
{
  imports = [
    {
      options.services.myparcelle-ci-wsl = {
        networkingMode = lib.mkOption {
          type = lib.types.enum [
            "nat"
            "mirrored"
          ];
          default = address.networkingMode;
          description = ''
            How WSL networks the VM. The Windows side is set to the same value by
            `atyrode apply` (the [wsl2] section of .wslconfig) and takes effect
            at the next WSL restart; the pool runs and is attested only while the
            running mode is this one. Declared once, in fleet/machines/wsl/address.nix.
          '';
        };
        maxSlots = lib.mkOption {
          type = lib.types.ints.between 1 3;
          default = 3;
          description = "Maximum concurrent WSL CI jobs, additionally limited by measured CPU, RAM and disk.";
        };
        bandwidthMbit = lib.mkOption {
          type = lib.types.ints.between 1 10000;
          default = 30;
          description = ''
            Download ceiling, in Mbit/s, of the whole pool: everything the
            three slots receive (their jobs' own pulls, package installs and
            checkouts) together with the one-time image fetch. Excess is
            dropped in the guest, so TCP senders slow down to this rate.
          '';
        };
        uploadMbit = lib.mkOption {
          type = lib.types.ints.between 1 10000;
          default = 3;
          description = ''
            Upload ceiling, in Mbit/s, of the whole pool: artifacts, logs and
            cache saves of all slots together. A job sends about 20 MB at
            most (the largest artifact and cache seen are 23 MB and 20 MB).
          '';
        };
        # Production values; only the offline VM rehearsal lowers them so
        # that three slots fit a small VM. Each one is part of the attestation.
        # Deadlines of `sudo ci-burst attest`; see myparcelle-ci-wsl-budget.nix.
        attestBudget = {
          hostSeconds = lib.mkOption {
            type = lib.types.ints.positive;
            default = 240;
          };
          slotSeconds = lib.mkOption {
            type = lib.types.ints.positive;
            default = 420;
          };
        };
        memoryGiB = {
          high = lib.mkOption {
            type = lib.types.ints.positive;
            default = 8;
          };
          max = lib.mkOption {
            type = lib.types.ints.positive;
            default = 10;
          };
          reserve = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 5;
          };
        };
        # The egress table's rule files as the guest loads them, for the checks that run them on a VM.
        egressRules = lib.mkOption {
          internal = true;
          readOnly = true;
          type = lib.types.attrsOf lib.types.package;
        };
      };
    }
  ];

  assertions = [
    {
      assertion = reported == "/no-such-path" || reported == registrarKey;
      message = "WSL CI expects the PC registrar's SSH key at ${registrarKey}.";
    }
    {
      # The Windows probes re-register this one line if another distribution removes it (WSL_CI_BINFMT_CONF).
      assertion = config.boot.binfmt.registrations ? WSLInterop;
      message = "WSL CI needs the WSLInterop binfmt registration (wsl.interop.register).";
    }
  ];

  services.myparcelle-ci-wsl.egressRules = { inherit rules cutRules liftRules; };

  # WireGuard marks the tunnel's outer packets with it, so the pool's egress table can tell them from the inner
  # packets whose socket they keep (see tunnelMark).
  networking.wireguard.interfaces.${overlay.interface}.fwMark = tunnelMark;

  # The registrar's SSH identity for dev-01's PC registrar (no GitHub credential): generated, never prompted. Its
  # public half is published with the vars and read by dev-01 (./github-agent-broker.nix).
  clan.core.vars.generators.myparcelle-ci-pc-registrar = {
    files.private-key = {
      secret = true;
      owner = registrarUser;
      group = registrarUser;
      mode = "0400";
    };
    files.public-key.secret = false;
    runtimeInputs = [ pkgs.openssh ];
    script = ''
      ssh-keygen -q -t ed25519 -N "" -C wsl-pc-registrar -f "$out/private-key"
      mv "$out/private-key.pub" "$out/public-key"
    '';
  };

  clan.core.vars.generators.myparcelle-ci-ghcr-read = {
    prompts.token = {
      description = "Classic GitHub token with ONLY read:packages, to pull the private ghcr.io/tyrode-dev/myparcelle-ci-warm image";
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
      [[ "$token" =~ ^[A-Za-z0-9_]{20,255}$ ]] || { echo 'Invalid GitHub token' >&2; exit 1; }
      printf '%s\n' "$token" >"$out/token"
    '';
  };

  boot.kernel.sysctl."kernel.core_pattern" = lib.mkForce corePattern;

  users.groups.${user}.gid = uid;
  users.users.${user} = {
    inherit uid;
    group = user;
    isSystemUser = true;
    subUidRanges = [
      {
        startUid = subIdStart;
        count = subIdCount;
      }
    ];
    subGidRanges = [
      {
        startGid = subIdStart;
        count = subIdCount;
      }
    ];
  };
  users.groups.${registrarUser}.gid = registrarUid;
  users.users.${registrarUser} = {
    uid = registrarUid;
    group = registrarUser;
    isSystemUser = true;
  };
  users.groups.${fetchUser}.gid = fetchUid;
  users.users.${fetchUser} = {
    uid = fetchUid;
    group = fetchUser;
    isSystemUser = true;
  };
  users.users.${operator}.openssh.authorizedKeys.keys = [
    # `restrict` closes forwarding, agent, X11 and the PTY; the key is honoured only from dev-01's overlay address,
    # which the ingress guard below also enforces before sshd sees the connection.
    ''restrict,from="${controllerAddress}/128",expiry-time="${agentKeyExpiry}" ${agentPublicKey}''
  ];
  users.groups.${remoteOperator} = { };
  users.users.${remoteOperator} = {
    isSystemUser = true;
    group = remoteOperator;
    # sshd runs the forced command as `$SHELL -c`. Bash would read the system
    # shell init (NixOS' /etc/bashrc), which calls Windows interop and can block
    # the request; dash reads no rc file for `-c`.
    shell = pkgs.dash;
    openssh.authorizedKeys.keys = [
      ''restrict,from="${controllerAddress}/128",command="${remoteCommand}" ${remotePublicKey}''
    ];
  };

  services.openssh = {
    enable = true;
    openFirewall = false;
    listenAddresses = [
      {
        addr = "[${overlay.address}]";
        port = 22;
      }
    ];
    authorizedKeysFiles = lib.mkForce [ "/etc/ssh/authorized_keys.d/%u" ];
    settings = {
      AllowUsers = [
        "${remoteOperator}@${controllerAddress}/128"
        "${operator}@${controllerAddress}/128"
      ];
      AuthenticationMethods = "publickey";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      PermitTTY = false;
      PermitUserRC = false;
      PermitUserEnvironment = false;
      DisableForwarding = true;
    };
    # The forced command belongs to the toggle account alone; the operator's
    # account, admitted from the same address, keeps its shell.
    extraConfig = ''
      Match User ${remoteOperator}
        ForceCommand ${remoteCommand}
    '';
  };
  # Neither account needs a logind session: the toggle runs one forced command
  # with no TTY, and the agent's commands need no user manager. With pam_systemd,
  # every request first waits for logind to start the account's user manager
  # (user@UID.service); for the non-lingering toggle account the answer arrives
  # only after the client gives up. sshd admits only dev-01's two accounts
  # (AllowUsers), so no other login loses a session.
  security.pam.services.sshd.startSession = lib.mkForce false;
  # WSL disables the standard firewall and udev-backed device units. Bind
  # sshd to the WireGuard service and a standalone ingress rule instead.
  systemd.services.sshd = {
    bindsTo = remoteRequires;
    after = remoteRequires;
    wantedBy = remoteRequires;
  };
  # The mirrored inbound default (see inboundRules): at boot, independent of the pool. A switch
  # reloads it in one nft transaction, never leaving a gap; stopping it leaves the table in place.
  systemd.services."${prefix}-inbound-guard" = lib.mkIf (networkingMode == "mirrored") {
    description = "Drop new inbound flows to the WSL guest that mirrored networking would expose";
    wantedBy = [ "multi-user.target" ];
    before = [ "network-pre.target" ];
    wants = [ "network-pre.target" ];
    reloadIfChanged = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe pkgs.nftables} -f ${inboundRules}";
      ExecReload = "${lib.getExe pkgs.nftables} -f ${inboundRules}";
    };
  };
  systemd.services.${remoteIngress} = {
    description = "Admit the WSL CI toggle only from dev-01 over fleet WireGuard";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe pkgs.nftables} -f ${remoteIngressRules}";
      ExecReload = "${lib.getExe pkgs.nftables} -f ${remoteIngressRules}";
    };
  };

  security.polkit = {
    enable = true;
    enablePkexecWrapper = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        ${lib.concatMapStringsSep "\n" (verb: ''
          if (action.id === "${toggleAction verb}") {
            return (subject.user === "${operator}"${
              lib.optionalString (
                !(builtins.elem verb consoleOperations)
              ) " || subject.user === \"${remoteOperator}\""
            }) && action.lookup("program") === "${lib.getExe toggles.${verb}}"
              ? polkit.Result.YES : polkit.Result.NO;
          }
        '') toggleOperations}
      });
    '';
  };

  environment.systemPackages = [
    manager
    togglePolicy
  ];
  # The target CLI may run before this controller has been activated.
  environment.etc."atyrode/wsl-ci-apply-drain-v1".text = "1\n";
  systemd.tmpfiles.rules = [
    "d /run/${prefix} 0700 root root -"
    "d /var/lib/${prefix} 0700 root root -"
    "f /run/atyrode-wsl-ci-activation.lock 0644 root root -"
    "f /run/atyrode-wsl-ci-console-apply.lock 0644 root root -"
    "d ${fetchRoot} 0700 ${fetchUser} ${fetchUser} -"
  ];
  # Every engine (the slots and the template builder) shares one CPU budget:
  # 10 of the PC's 12 logical CPUs, the two that admission keeps for the
  # guest (cpu_memory_slots in myparcelle-ci-wsl-control.sh). Inside it a slot
  # may use up to 6, so a lone job runs about twice as fast as under the
  # former 3-CPU cap, and three busy slots share 10 instead of 9. The low
  # weight yields to anything else the guest runs; Windows keeps the threads
  # the pool leaves idle and the two above its cap.
  systemd.slices.${prefix} = {
    description = "WSL CI engines' shared CPU budget";
    sliceConfig = {
      CPUQuota = "1000%";
      CPUWeight = 25;
    };
  };
  systemd.services = {
    "${prefix}-store" = {
      description = "Mount control state in the fixed-size WSL CI store";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/var/lib/${prefix}/jobs.img";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "${prefix}/control";
        StateDirectoryMode = "0700";
        ExecStart = "${lib.getExe storage} start 0";
        ExecStopPost = "${lib.getExe storage} stop 0";
      };
    };
    # Fetches the warm set (service images and the project's warm image) into
    # the root-only archive, once per pin, only while the pool is on and not
    # held (`ci-burst warm --auto` skips otherwise); the owner's `sudo ci-burst
    # warm` fetches regardless. A timer retries a failed fetch every hour
    # (four attempts each), and `ci-burst status` shows the result. No slot and
    # no job starts it. Failure leaves jobs to download what is missing.
    "${prefix}-warm" = {
      description = "Fetch the verified warm set of fresh WSL CI engines";
      restartTriggers = [
        (pkgs.writeText "${prefix}-warm-pins" (builtins.toJSON { inherit serviceImages warmImage; }))
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe manager} warm --auto";
        TimeoutStartSec = "1h";
        Nice = 15;
      };
    };
    "${prefix}-space-guard" = {
      description = "Drain WSL CI if Windows native disk headroom falls below reserve";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe manager} check-disk";
        # Covers the 15s Windows interop probe, locks, and a 90s parallel slot teardown.
        TimeoutStartSec = "5min";
      };
    };
    "${prefix}-egress" = {
      description = "Host-enforced public-internet-only egress for WSL CI";
      # A stop does not remove the filter, even during switch/shutdown.
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The table, and with it the traffic counters, is replaced whole:
        # bank what they counted first.
        ExecStartPre = "-${lib.getExe manager} traffic-sample";
        ExecStart = lib.getExe egress;
        ExecReload = lib.getExe egress;
      };
    };
    "${prefix}-traffic" = {
      description = "Bank the WSL CI pool's traffic counters in the daily ledger";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe manager} traffic-sample";
      };
    };
    # Host mounts must be made before the private engine mount namespace
    # exists, and torn down only once its processes have exited.
    "${prefix}-slice@" = {
      description = "Mount bounded WSL CI template or snapshot %i";
      bindsTo = [ "${prefix}-store.service" ];
      after = [ "${prefix}-store.service" ];
      unitConfig.StopWhenUnneeded = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${lib.getExe storage} start %i";
        ExecStopPost = "${lib.getExe storage} stop %i";
      };
    };
    "${prefix}-engine@" = engineService "${prefix}-engine-%i";
    # Only the builder can enter its staging directory and reach its socket.
    # Bind them into the same chroot paths, from root-only host parents.
    "${prefix}-engine@template" = engineService "${prefix}/engine-template";
    "${prefix}-slot@" = {
      description = "Disposable myParcelle merge-queue runner (WSL slot %i)";
      serviceConfig = {
        Type = "exec";
        ExecStart = "${lib.getExe manager} run-slot %i";
        ExecStopPost = "${lib.getExe manager} clean-slot %i";
        Restart = "on-failure";
        RestartSec = "15s";
        # myparcelle-ci-wsl-slots.sh: the image archive is missing or fails
        # verification. Stay stopped until the next attestation; never loop.
        RestartPreventExitStatus = "78";
        TimeoutStopSec = "90s";
      };
      startLimitIntervalSec = 0;
      # Do not implicitly stop an active job on a routine generation switch.
      restartIfChanged = false;
      stopIfChanged = false;
    };
    # Post-apply attestation. Only activation of a switch writes its
    # root-only request (below); it waits for the apply to finish, then
    # attests if the installed receipt no longer matches. Type=exec: the
    # switch that starts it never waits for the attestation itself.
    "${prefix}-attest-auto" = {
      description = "Attest WSL CI isolation after an apply changed its policy";
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = [
        "|${attestRequest}"
        "|${attestWake}"
      ];
      serviceConfig = {
        Type = "exec";
        # Claim the path event before the manager can fail its unit or lease
        # checks. Failure leaves the durable request for boot/logon.
        ExecStartPre = "${lib.getExe' pkgs.coreutils "rm"} -f -- ${attestWake}";
        ExecStart = "${lib.getExe manager} attest-auto";
      };
    };
  };
  systemd.timers."${prefix}-warm" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitInactiveSec = "1h";
    };
  };
  systemd.paths."${prefix}-attest-auto" = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      # Start even when activation created the wake before daemon-reload.
      # The service consumes it; a WAITING request alone must not spin.
      PathExists = attestWake;
      # Bound retries even if systemd cannot execute the claim helper.
      TriggerLimitIntervalSec = "1s";
      TriggerLimitBurst = 3;
      Unit = autoUnit;
    };
  };
  # Applying a reviewed, merged revision on the local console is the
  # operator's authorisation to run the attestation (docs/hosts.md). Boot
  # activation (no NIXOS_ACTION) and dry activation never request one.
  system.activationScripts."${prefix}-attest-request".text = ''
    case "''${NIXOS_ACTION:-}" in
      switch | test)
        (
          set -e
          umask 077
          install -d -m 0700 /var/lib/${prefix}
          install -d -m 0700 /run/${prefix}
          exec 5>/run/${prefix}/hold
          ${lib.getExe' pkgs.util-linux "flock"} 5
          record=
          if [[ -f /var/lib/${prefix}/apply-restore ]]; then
            record=$(${lib.getExe pkgs.gawk} -F= '$1 == "recordid" { print $2; exit }' /var/lib/${prefix}/apply-restore)
          fi
          printf '%s\n%s\n%s\n' "$systemConfig" "$(< /proc/sys/kernel/random/uuid)" "''${record:--}" >${attestRequest}.next
          mv -fT ${attestRequest}.next ${attestRequest}
          sync /var/lib/${prefix}
          touch ${attestWake}
        )
        ;;
    esac
  '';
  systemd.timers."${prefix}-traffic" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
    };
  };
  # A failed or stuck post-apply attestation is shown in the next terminal.
  environment.interactiveShellInit = lib.mkAfter ''
    if [ -r /var/lib/${prefix}.notice ]; then
      printf '\n' >&2
      cat /var/lib/${prefix}.notice >&2
      printf '\n' >&2
    fi
  '';
  systemd.timers."${prefix}-space-guard" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = "30s";
      OnUnitInactiveSec = "30s";
    };
  };
}
