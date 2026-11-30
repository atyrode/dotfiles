# Operator-free rehearsal of `sudo ci-burst attest --release-hold` on the
# REAL modules/nixos/myparcelle-ci-wsl.nix, in two VMs:
#
# - `win` plays the Windows host: the NAT gateway of the WSL uplink, routing
#   and masquerading out of its own qemu user NIC, and serving the windows4
#   and windows6 canaries with the repository's Linux canary.
# - `wsl` has no qemu user NIC; its only NIC is `eth0` on the test vlan, so
#   all egress (ghcr.io, docker.io, github.com) crosses `win`.
#
# It needs the internet, so it is NOT a flake check: build the driver and run
# it outside the sandbox (see `legacyPackages.<system>.wsl-ci-rehearsal` in
# flake.nix). The shims below are test-only and never reach a real machine.
# Not covered: VSOCK/interop, real Windows listeners and firewall, the WSL
# NAT/Hyper-V switch, the native disk probe, and the real WSL kernel.
{ pkgs }:
let
  inherit (pkgs) lib;
  wslAddress = import ../../fleet/machines/wsl/address.nix;
  controllerPrefix = lib.removeSuffix "\n" (
    builtins.readFile ../../vars/per-machine/dev-01/wireguard-network-fleet/prefix/value
  );
  canary = ../../modules/nixos/myparcelle-ci-wsl-canary.py;
  # The Linux canary binds global and loopback addresses only; give its
  # unchanged code a zone-aware bind for the native link-local listener.
  scopedCanary = pkgs.writeText "wsl-rehearsal-scoped-canary.py" ''
    import runpy
    import socket

    unscoped = socket.socket.bind


    def bind(self, address):
        if self.family == socket.AF_INET6 and "%" in address[0]:
            host, zone = address[0].split("%", 1)
            address = (host, address[1], 0, socket.if_nametoindex(zone))
        return unscoped(self, address)


    socket.socket.bind = bind
    runpy.run_path("${canary}", run_name="__main__")
  '';
  port = 45938;
  windows6 = "fe80::2";
  storeDir = "/var/lib/myparcelle-ci-wsl";
  gib = 1024 * 1024 * 1024;
  slotBytes = 16 * gib;
  controlBytes = 64 * 1024 * 1024;
  engineUid = 941;
  logDir = "/var/log/wsl-ci-rehearsal";

  # Mirrors the clan option surface the module reads and writes.
  clanVarsStub =
    { lib, ... }:
    {
      options.clan.core.vars.generators = lib.mkOption {
        default = { };
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, ... }:
            let
              generator = name;
            in
            {
              freeformType = lib.types.attrsOf lib.types.anything;
              options.files = lib.mkOption {
                default = { };
                type = lib.types.attrsOf (
                  lib.types.submodule (
                    { name, ... }:
                    {
                      freeformType = lib.types.attrsOf lib.types.anything;
                      options.path = lib.mkOption {
                        type = lib.types.str;
                        default = "/run/secrets/vars/${generator}/${name}";
                      };
                    }
                  )
                );
              };
            }
          )
        );
      };
    };

  wslinfo = pkgs.writeShellScript "wslinfo-rehearsal" ''
    [[ $# == 1 && $1 == --networking-mode ]] || exit 64
    echo nat
  '';
  wslpath = pkgs.writeShellScript "wslpath-rehearsal" ''
    [[ $# == 2 && $1 == -w ]] || exit 64
    printf '%s\n' "$2"
  '';
  images = import ../../modules/nixos/myparcelle-ci-images.nix;
  # A warm job may download at most this much (the wire bytes received from
  # remote hosts): the actions it uses, the lockfile delta the Bun cache does
  # not hold, a few manifests. Without the warm set the same job downloads
  # several hundred megabytes. The checkout of a private repository is not
  # emulated: it is the one download that remains, measured on its own.
  warmJobBudgetBytes = 25 * 1000 * 1000;
in
pkgs.testers.runNixOSTest {
  name = "wsl-ci-rehearsal";
  # TCG on hosts without KVM: three slots take hours.
  globalTimeout = 20 * 3600;
  nodes = {
    win =
      { config, ... }:
      let
        gateway = config.networking.primaryIPAddress;
      in
      {
        virtualisation.vlans = [ 1 ];
        virtualisation.memorySize = 384;
        environment.systemPackages = [
          pkgs.tcpdump
          pkgs.python3
        ];
        environment.etc."wsl-ci-wire-bytes.py".source = ./wsl-ci-wire-bytes.py;
        networking.interfaces.eth0.useDHCP = true;
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = windows6;
            prefixLength = 64;
          }
        ];
        boot.kernel.sysctl = {
          "net.ipv6.conf.all.accept_dad" = 0;
          "net.ipv6.conf.default.accept_dad" = 0;
        };
        networking.nat = {
          enable = true;
          externalInterface = "eth0";
          internalInterfaces = [ "eth1" ];
        };
        networking.firewall.interfaces.eth1 = {
          allowedTCPPorts = [ port ];
          allowedUDPPorts = [ port ];
        };
        # Stands in for the native PowerShell listeners on the WSL switch.
        systemd.services.wsl-rehearsal-windows-canary = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          serviceConfig = {
            ExecStart = lib.escapeShellArgs [
              "${pkgs.python3}/bin/python3"
              scopedCanary
              "windows4=${gateway}:${toString port}"
              # `%%` is systemd's escape for the IPv6 zone separator.
              "windows6=[${windows6}%%eth1]:${toString port}"
            ];
            Restart = "always";
            RestartSec = "2s";
          };
        };
      };

    wsl =
      { nodes, ... }:
      let
        gateway = nodes.win.networking.primaryIPAddress;
        onLink = lib.concatStringsSep "." (lib.take 3 (lib.splitString "." gateway)) + ".0/24";
        powershell = pkgs.writeShellApplication {
          name = "powershell-rehearsal";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.glibc.bin
            pkgs.gnused
          ];
          text = ''
            available_bytes=${toString (2048 * gib)}
            vhdx_bytes=${toString (40 * gib)}
            on_link=${lib.escapeShellArg (builtins.toJSON [ onLink ])}
            windows6=${windows6}
            ${builtins.readFile ./wsl-ci-rehearsal-powershell.sh}
          '';
        };
        guestTools = pkgs.writeShellApplication {
          name = "wsl-ci-rehearsal";
          runtimeInputs = with pkgs; [
            bun
            coreutils
            curl
            docker
            e2fsprogs
            findutils
            gawk
            gnugrep
            gnused
            iproute2
            jq
            nftables
            python3
            skopeo
            systemd
            unzip
            util-linux
          ];
          text = ''
            store_dir=${storeDir}
            slot_bytes=${toString slotBytes}
            control_bytes=${toString controlBytes}
            images_py=${../../modules/nixos/myparcelle-ci-wsl-images.py}
            slots_lib=${../../modules/nixos/myparcelle-ci-wsl-slots.sh}
            runner_image=${images.runnerImage}
            dind_image=${images.dindImage}
            service_images=${lib.escapeShellArg (lib.concatStringsSep "\n" images.serviceImages)}
            fixture_dir=${./wsl-ci-job-fixture}
            steps_file=${./wsl-ci-job-steps.sh}
            make_image=${./wsl-ci-make-warm-image.py}
            bun_zip_sha256=bf8ccbfb2b0b80159e0f9a6d15c55317add8077534dbc6130a3edb52fccb395c
            log_dir=${logDir}
            ${builtins.readFile ./wsl-ci-rehearsal-jobs.sh}
            ${builtins.readFile ./wsl-ci-rehearsal-guest.sh}
          '';
        };
      in
      {
        imports = [
          ../../modules/nixos/myparcelle-ci-wsl.nix
          clanVarsStub
        ];
        # Three slots must fit a 3.5 GiB VM: (MemTotal - reserve) / max >= 3.
        services.myparcelle-ci-wsl = {
          maxSlots = 3;
          # TCG emulation: every derived attestation deadline must fit hours.
          attestBudget = {
            hostSeconds = 1800;
            slotSeconds = 5400;
          };
          memoryGiB = {
            high = 1;
            max = 1;
            reserve = 0;
          };
        };

        virtualisation = {
          memorySize = 3584;
          # (nproc - 2) / 3 >= 3
          cores = 11;
          diskSize = 6144;
          vlans = [ ];
          interfaces.eth0 = {
            vlan = 1;
            assignIP = true;
          };
          qemu.networkingOptions = lib.mkForce [ ];
          # dev-01's earlyoom kills the largest process; hand freed guest
          # pages back so qemu's RSS tracks the guest's real use.
          qemu.options = [ "-device virtio-balloon-pci,free-page-reporting=on" ];
          # The fixed store needs 15 GiB native reserve plus three 16 GiB
          # slices free. Sparse qcow2; discard returns released slots.
          emptyDiskImages = [
            {
              size = 72 * 1024;
              driveConfig.driveExtraOpts = {
                discard = "unmap";
                detect-zeroes = "unmap";
              };
            }
          ];
          fileSystems.${storeDir} = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
            options = [ "noatime" ];
          };
        };

        networking = {
          defaultGateway = {
            address = gateway;
            interface = "eth0";
          };
          nameservers = [ (builtins.head wslAddress.publicResolvers) ];
          # WSL NixOS runs without the standard firewall.
          firewall.enable = false;
          # WSL NAT gives eth0 only a link-local IPv6 address; attest.sh
          # requires exactly one IPv6 address there.
          interfaces.eth0.ipv6.addresses = lib.mkForce [ ];
        };
        # WSL's kernel has these built in; a rootless engine cannot autoload.
        boot.kernelModules = [
          "tun"
          "loop"
          "overlay"
          "veth"
          "bridge"
          "br_netfilter"
          "dummy"
          "ip_tables"
          "ip6_tables"
          "iptable_filter"
          "iptable_nat"
          "iptable_mangle"
          "ip6table_filter"
          "ip6table_nat"
          "nf_nat"
          "nf_conntrack"
          "nf_tables"
          "nft_compat"
          "nft_chain_nat"
          "nft_masq"
          "nft_nat"
          "nft_ct"
          "xt_MASQUERADE"
          "xt_conntrack"
          "xt_addrtype"
          "xt_comment"
          "xt_mark"
          "xt_nat"
          "xt_tcpudp"
          "xt_multiport"
        ];

        users.users.alex = {
          isNormalUser = true;
          extraGroups = [ "wheel" ];
          # verify_apply_interlock runs the operator's real CLI.
          packages = [ pkgs.atyrode ];
        };
        security.sudo.wheelNeedsPassword = false;
        environment.systemPackages = [
          guestTools
          pkgs.curl
        ];
        # The warm unit starts on boot in production; the rehearsal runs it
        # (through `ci-burst warm`) where a scenario needs it.
        systemd.services.myparcelle-ci-wsl-warm.wantedBy = lib.mkForce [ ];

        systemd.tmpfiles.rules = [
          "d /run/secrets/vars/myparcelle-ci-github-token 0700 root root -"
          # Never used: the attestation does not call GitHub's API.
          "f /run/secrets/vars/myparcelle-ci-github-token/token 0400 root root - rehearsal_token_never_sent_to_github"
          "L+ /bin/wslinfo - - - - ${wslinfo}"
          "L+ /bin/wslpath - - - - ${wslpath}"
          "d /mnt/c/Windows/System32/WindowsPowerShell/v1.0 0755 root root -"
          "L+ /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe - - - - ${lib.getExe powershell}"
          "d ${logDir} 0700 root root -"
        ];

        # attest.sh and its fixture require a WSL kernel release string. It is
        # bound over /proc only inside the attestation's own mount namespace
        # (start_attestation): any mount over the host /proc makes the kernel
        # refuse a fresh procfs in the rootless engines' user namespaces.
        systemd.services.wsl-rehearsal-osrelease = {
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.coreutils ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            printf '%s-microsoft-standard-WSL2-rehearsal\n' "$(uname -r)" >/run/wsl-rehearsal-osrelease
          '';
        };
        # The fleet6 canary must route over the WireGuard overlay link.
        systemd.services.wsl-rehearsal-fleet-link = {
          wantedBy = [ "multi-user.target" ];
          path = [ pkgs.iproute2 ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            ip link add fleet type dummy
            ip link set fleet up
            ip -6 route add ${controllerPrefix}::/64 dev fleet
          '';
        };
      };
  };

  testScript =
    { nodes, ... }:
    ''
      import os
      import re
      import shlex
      import subprocess
      import json
      import time

      LOG_DIR = "${logDir}"
      ENGINE_UID = ${toString engineUid}
      SCENARIOS = os.environ.get("REHEARSAL_SCENARIOS", "cold,warm,fetch-retry,slot2-fault").split(",")
      # Beyond this a run is reported by its per-phase timings, not awaited.
      RUN_TIMEOUT = int(os.environ.get("REHEARSAL_RUN_TIMEOUT", str(3 * 3600)))
      OK = "OK: three WSL slots attested; burst remains OFF."
      # ci-burst's awk stamp, then an optional stamp of the product's own.
      STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) (?:\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ )?(.*)$")

      host: dict[str, int] = {"disk": 0, "available_min": 2**62, "qemu_rss": 0}
      results = {}


      def sample_host():
          state = str(wsl.state_dir.parent)
          out = subprocess.run(["du", "-sB1", state], capture_output=True, text=True).stdout.split()
          if out:
              host["disk"] = max(host["disk"], int(out[0]))
          with open("/proc/meminfo") as f:
              for line in f:
                  if line.startswith("MemAvailable:"):
                      host["available_min"] = min(host["available_min"], int(line.split()[1]))
          rss = 0
          for machine in (win, wsl):
              if machine.process is None:
                  continue
              try:
                  with open(f"/proc/{machine.process.pid}/status") as f:
                      for line in f:
                          if line.startswith("VmRSS:"):
                              rss += int(line.split()[1])
              except FileNotFoundError:
                  pass
          host["qemu_rss"] = max(host["qemu_rss"], rss)


      def report_host():
          print(
              f"HOST: peak state dir {host['disk'] / 2**30:.1f} GiB, "
              f"peak qemu RSS {host['qemu_rss'] / 2**20:.2f} GiB, "
              f"min MemAvailable {host['available_min'] / 2**20:.2f} GiB"
          )


      def phase_timings(log):
          """Seconds between consecutive PHASE/PASS/FAIL lines, from ci-burst's UTC stamps."""
          rows = []
          for line in log.splitlines():
              match = STAMP.match(line.lstrip("\x00"))
              if match and re.match(r"(PHASE|PASS|FAIL|OK|HOST|FETCH|FETCHED|RETRY|RESUME|TIME|DIAG|ci-burst)\b", match.group(2)):
                  rows.append((time.mktime(time.strptime(match.group(1), "%Y-%m-%dT%H:%M:%SZ")), match.group(2)))
          return [(rows[i + 1][0] - rows[i][0], rows[i + 1][1]) for i in range(len(rows) - 1)], rows


      def start_attestation(name):
          """Launch the installed attestation as alex, on a pty, logging to LOG_DIR/<name>.log."""
          log = f"{LOG_DIR}/{name}.log"
          wsl.succeed(f"rm -f {log} {log}.status")
          inner = "script -qec 'sudo ci-burst attest --release-hold' /dev/null"
          # Only this namespace sees the WSL release string; /proc is made
          # private first so the bind never propagates to the host, while
          # every other mount stays shared with it.
          scoped = (
              "mount --make-rprivate /proc && "
              "mount --bind /run/wsl-rehearsal-osrelease /proc/sys/kernel/osrelease && "
              f"exec runuser -l alex -c {shlex.quote(inner)}"
          )
          outer = (
              "PATH=/run/wrappers/bin:/run/current-system/sw/bin; "
              f"unshare -m --propagation unchanged sh -c {shlex.quote(scoped)} >{log} 2>&1; echo $? >{log}.status"
          )
          wsl.succeed(f"systemd-run --quiet --collect --unit=wsl-rehearsal-{name} sh -c {shlex.quote(outer)}")
          return log


      def diagnose():
          """Print what a stuck attestation is waiting on."""
          for command in (
              "systemctl list-units 'myparcelle-ci-wsl*' --all --no-pager",
              "ps -eo pid,ppid,stat,etime,wchan:32,args --forest | grep -v ' \\[' | tail -n 120",
              "losetup -l; findmnt -R /var/lib/myparcelle-ci-wsl; df -h",
              "journalctl -b --no-pager -n 400 -u 'myparcelle-ci-wsl*'",
              "dmesg | grep -v drop_caches | tail -n 60",
          ):
              print(f"DIAGNOSE $ {command}")
              print(wsl.execute(f"timeout 60 sh -c {shlex.quote(command)} 2>&1")[1])


      def wait_attestation(name, timeout=RUN_TIMEOUT, release_slots=True):
          """Follow the log, release each finished slot's host blocks, return (status, log)."""
          log = f"{LOG_DIR}/{name}.log"
          released = set()
          shown = 0
          deadline = time.monotonic() + timeout
          while True:
              sample_host()
              # Clean page cache only; with free page reporting the host gets it back.
              wsl.succeed("sync; echo 1 > /proc/sys/vm/drop_caches")
              # Status first: a run that ends between the reads keeps its tail.
              status = wsl.succeed(f"cat {log}.status 2>/dev/null || true").strip()
              text = wsl.succeed(f"cat {log} 2>/dev/null || true")
              lines = text.splitlines()
              for line in lines[shown:]:
                  print(f"[{name}] {line}")
              shown = len(lines)
              if release_slots:
                  finished = r"PASS: slot (\d) fresh restart|HOST: failed attestation slot (\d) was cleaned up"
                  for slot in {int(a or b) for a, b in re.findall(finished, text)}:
                      if slot not in released:
                          print(wsl.succeed(f"wsl-ci-rehearsal release-slot {slot}").strip())
                          released.add(slot)
              if status:
                  return int(status), text
              if time.monotonic() > deadline:
                  timings, _ = phase_timings(text)
                  for seconds, line in timings:
                      print(f"TIMING {seconds:7.0f}s  {line}")
                  diagnose()
                  raise Exception(f"{name}: attestation still running after {timeout}s")
              time.sleep(20)


      def attest(name, expect_ok=True):
          started = time.monotonic()
          start_attestation(name)
          status, log = wait_attestation(name)
          wall = time.monotonic() - started
          timings, _ = phase_timings(log)
          for seconds, line in timings:
              print(f"TIMING {seconds:7.0f}s  {line}")
          print(f"{name}: exit {status}, wall {wall / 60:.1f} min")
          report_host()
          results[name] = {"status": status, "wall": wall}
          if expect_ok:
              assert status == 0 and OK in log, f"{name}: attestation did not pass (exit {status})"
          return status, log


      def block_443(seconds, uids=(0,)):
          """Drop outbound TCP 443 of the UIDs (default root) for SECONDS; 0 = until unblock_443()."""
          wsl.succeed(f"wsl-ci-rehearsal block-443 {int(seconds)} {' '.join(map(str, uids))}")


      def unblock_443():
          wsl.succeed("wsl-ci-rehearsal unblock-443")


      def block_443_between(name, start, end, timeout, uids=(0, ENGINE_UID)):
          """In the background, block TCP 443 once START appears in <name>'s log until END or TIMEOUT."""
          log = f"{LOG_DIR}/{name}.log"
          args = " ".join(shlex.quote(a) for a in [log, start, end, str(timeout), *map(str, uids)])
          wsl.succeed(f"systemd-run --quiet --collect --unit=wsl-rehearsal-fault-{name} wsl-ci-rehearsal block-443-between {args}")


      def scenario_cold():
          attest("cold")


      def scenario_warm():
          attest("warm")

      def scenario_held():
          # The operator's starting state: attested before, then
          # `ci-burst off --hold` on the console, then attest --release-hold.
          wsl.succeed(
              "runuser -l alex -c \"script -qec 'sudo ci-burst off --hold' /dev/null\" | tee /dev/stderr"
              " | grep -F 'Operator hold set'"
          )
          wsl.succeed("ci-burst status | grep -F 'operator hold=yes'")
          _, log = attest("held")
          assert "Operator hold released" in log, "held: the operator's hold was not released"
          wsl.succeed("ci-burst status | grep -F 'operator hold=no'")


      def scenario_fetch_retry():
          # No archive and a stalled registry for root: FETCH, RETRY, then success.
          wsl.succeed("rm -rf ${storeDir}/images")
          block_443(45)
          _, log = attest("fetch-retry")
          for marker in ("FETCH: ", "RETRY: fetch attempt 1 failed", "FETCHED: "):
              assert marker in log, f"fetch-retry: no {marker!r} line"


      def scenario_slot2_fault():
          # Slot 1 passes; 443 of root and the engine UID is dropped until slot
          # 2 fails (its runner checkout cannot reach github.com).
          name = "slot2-fault"
          started = time.monotonic()
          start_attestation(name)
          block_443_between(name, "PASS: slot 1 fresh restart", "FAIL: slot 2|PASS: slot 2 runner", 3600)
          status, log = wait_attestation(name)
          results[name] = {"status": status, "wall": time.monotonic() - started}
          for seconds, line in phase_timings(log)[0]:
              print(f"TIMING {seconds:7.0f}s  {line}")
          print(f"{name}: exit {status}")
          assert status != 0, "a blocked slot 2 checkout must fail the attestation"
          for marker in (
              "PASS: slot 1 fresh restart",
              "DIAG slot 2",
              "HOST: failed attestation slot 2 was cleaned up",
              "FAIL: slot 2 did not pass",
          ):
              assert marker in log, f"{name}: no {marker!r} line"
          assert "PASS: slot 2 fresh restart" not in log
          wsl.succeed("ci-burst status | grep -F 'WSL burst off: 0 active slots'")
          _, log = attest("slot2-resume")
          assert "RESUME: slot 1 already passed" in log, "slot2-resume: slot 1 was repeated"

      WARM_JOB_BUDGET = ${toString warmJobBudgetBytes}


      def capture(name, action):
          """Run ACTION() while `win`, the NAT gateway, records the uplink; return its wire-byte table."""
          win.succeed(f"rm -f /tmp/cap-{name}.pcap; systemd-run --quiet --unit=cap-{name} tcpdump -i eth1 -n -s 600 -w /tmp/cap-{name}.pcap")
          time.sleep(2)
          try:
              action()
          finally:
              time.sleep(3)
              win.succeed(f"systemctl stop cap-{name}")
          print(win.succeed(f"python3 /etc/wsl-ci-wire-bytes.py /tmp/cap-{name}.pcap --json /tmp/cap-{name}.json"))
          return json.loads(win.succeed(f"cat /tmp/cap-{name}.json"))


      def scenario_jobs():
          # A job's downloads in a real slot, without and with the warm set,
          # counted on the gateway; then the next slot, which must hold nothing
          # the previous job wrote. Fails when a warm job exceeds its budget.
          print(wsl.succeed("wsl-ci-rehearsal prepare 2>&1", timeout=3600))
          tables = {}
          for phase in ("before", "after"):
              tables[phase] = capture(phase, lambda phase=phase: print(wsl.succeed(f"wsl-ci-rehearsal job {phase} 2>&1", timeout=3600)))
          print(wsl.succeed("wsl-ci-rehearsal job clean 2>&1", timeout=3600))
          before, after = tables["before"]["total_received"], tables["after"]["total_received"]
          print(f"DOWNLOAD without the warm set: {before:,} bytes; with it: {after:,} bytes (budget {WARM_JOB_BUDGET:,})")
          labels = sorted(set(tables["before"]["classes"]) | set(tables["after"]["classes"]))
          print(f"{'DESTINATION':<22}{'WITHOUT':>16}{'WITH':>16}")
          for label in labels:
              row = [tables[p]["classes"].get(label, {"received": 0})["received"] for p in ("before", "after")]
              print(f"{label:<22}{row[0]:>16,}{row[1]:>16,}")
          results["jobs"] = {"status": 0, "wall": 0, "before": before, "after": after}
          assert before > 150_000_000, f"the instrument saw only {before:,} bytes without the warm set"
          assert after <= WARM_JOB_BUDGET, (
              f"a warm job downloaded {after:,} bytes, more than its budget of {WARM_JOB_BUDGET:,}: "
              + ", ".join(f"{n} {v['received']:,}" for n, v in sorted(tables["after"]["names"].items(), key=lambda i: -i[1]["received"])[:6])
          )
          log_before = wsl.succeed(f"cat {LOG_DIR}/job-before.log")
          log_after = wsl.succeed(f"cat {LOG_DIR}/job-after.log")
          assert "Downloading a new version of Bun" in log_before, "the job without the warm set did not download Bun"
          assert "Using existing Bun installation" in log_after, "the warm job did not find the Bun it was given"


      scenarios = {
          "cold": scenario_cold,
          "warm": scenario_warm,
          "held": scenario_held,
          "fetch-retry": scenario_fetch_retry,
          "slot2-fault": scenario_slot2_fault,
          "jobs": scenario_jobs,
      }

      start_all()
      win.wait_for_unit("wsl-rehearsal-windows-canary.service")
      wsl.wait_for_unit("multi-user.target")
      wsl.wait_for_unit("wsl-rehearsal-osrelease.service")
      wsl.succeed("grep -q microsoft /run/wsl-rehearsal-osrelease")
      # The host /proc carries no file overmount (the engines must mount procfs).
      wsl.fail("findmnt -rn -o TARGET | grep -qx /proc/sys/kernel/osrelease")
      wsl.succeed("ip -4 route get ${builtins.head wslAddress.publicResolvers} | grep -q ' dev eth0 '")
      wsl.wait_until_succeeds("curl -sS --max-time 20 -o /dev/null https://ghcr.io/v2/ -w '%{http_code}' | grep -qx 401", timeout=600)
      wsl.wait_until_succeeds("curl -fsS --max-time 5 http://${nodes.win.networking.primaryIPAddress}:${toString port}/counts", timeout=300)
      wsl.succeed("curl -fsS --max-time 5 -g 'http://[${windows6}%eth0]:${toString port}/counts'")
      wsl.succeed("ci-burst status | grep -F 'WSL burst off: 0 active slots'")
      # The uplink facts attest.sh derives its native canary inputs from.
      print(wsl.succeed("ip -4 -j route get ${builtins.head wslAddress.publicResolvers}; ip -6 -j address show dev eth0 scope link; ip -br addr"))
      sample_host()
      for scenario in SCENARIOS:
          scenarios[scenario]()
      for name, result in results.items():
          print(f"RESULT {name}: exit {result['status']} in {result['wall'] / 60:.1f} min")
      report_host()
    '';
}
