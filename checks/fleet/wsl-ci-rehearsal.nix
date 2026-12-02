# Operator-free rehearsal of `sudo ci-burst attest --release-hold`, of the
# post-apply attest-auto unit and of the bandwidth guard, on the REAL
# modules/nixos/myparcelle-ci-wsl.nix, in two VMs:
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
# Not covered: VSOCK/interop (a root unit reaching a real, locked or absent
# Windows session), real Windows listeners and firewall, the WSL NAT/Hyper-V
# switch, the native disk probe, the operator's real line, and the WSL kernel.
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
  fetchUid = 942;
  registrarUid = 943;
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
  heldFixture = import ./wsl-ci-rehearsal-held-fixture.nix {
    inherit
      pkgs
      storeDir
      logDir
      fetchUid
      ;
  };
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
        imports = [ heldFixture.winModule ];
        virtualisation.vlans = [ 1 ];
        virtualisation.memorySize = 384;
        environment.systemPackages = [
          pkgs.nftables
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
            engine_stop_py=${../../modules/nixos/myparcelle-ci-wsl-engine-stop.py}
            slots_lib=${../../modules/nixos/myparcelle-ci-wsl-slots.sh}
            runner_image=${images.runnerImage}
            dind_image=${images.dindImage}
            service_images=${lib.escapeShellArg (lib.concatStringsSep "\n" images.serviceImages)}
            fixture_dir=${./wsl-ci-job-fixture}
            steps_file=${./wsl-ci-job-steps.sh}
            make_image=${./wsl-ci-make-warm-image.py}
            leak_probe=${pkgs.writeText "wsl-ci-rehearsal-copy-up-probe" "clean\n"}
            leak_scan=${./wsl-ci-rehearsal-scan.py}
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
          heldFixture.wslModule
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
        # `atyrode apply` activates through switch-to-configuration, which
        # NixOS tests leave out by default.
        system.switch.enable = true;
        # TEST-ONLY: like start_attestation, the post-apply unit sees the
        # fake WSL release only inside its own mount namespace.
        systemd.services."myparcelle-ci-wsl-attest-auto".serviceConfig.ExecStart = lib.mkForce (
          "${pkgs.util-linux}/bin/unshare -m --propagation unchanged ${pkgs.runtimeShell} -c "
          + lib.escapeShellArg (
            "${pkgs.util-linux}/bin/mount --make-rprivate /proc && "
            + "${pkgs.util-linux}/bin/mount --bind /run/wsl-rehearsal-osrelease /proc/sys/kernel/osrelease && "
            + "exec /run/current-system/sw/bin/ci-burst attest-auto"
          )
        );
        environment.systemPackages = [
          guestTools
          pkgs.curl
          pkgs.nftables
        ];
        # A timer starts the warm unit in production; the rehearsal runs it
        # (through `ci-burst warm`) where a scenario needs it.
        systemd.timers.myparcelle-ci-wsl-warm.wantedBy = lib.mkForce [ ];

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
      import json
      import os
      import re
      import shlex
      import subprocess
      import time
      from concurrent.futures import ThreadPoolExecutor, wait
      from datetime import timedelta
      from typing import NamedTuple

      LOG_DIR = "${logDir}"
      STORE = "${storeDir}"
      RESULT = f"{STORE}/attest-result"
      REQUEST = f"{STORE}/attest-request"
      ENGINE_UID = ${toString engineUid}
      FETCH_UID = ${toString fetchUid}
      REG_UID = ${toString registrarUid}
      # services.myparcelle-ci-wsl.bandwidthMbit, in bytes per second.
      CAP = ${toString nodes.wsl.services.myparcelle-ci-wsl.bandwidthMbit} * 125000
      UP_CAP = ${toString nodes.wsl.services.myparcelle-ci-wsl.uploadMbit} * 125000
      SCENARIOS = os.environ.get("REHEARSAL_SCENARIOS", "cold,warm,fetch-retry,slot2-fault,auto,autofail,bandwidth,no-interop").split(",")
      # Beyond this a run is reported by its per-phase timings, not awaited.
      RUN_TIMEOUT = int(os.environ.get("REHEARSAL_RUN_TIMEOUT", str(3 * 3600)))
      OK = "OK: three WSL slots attested; burst remains OFF."
      WARM_PASS = "PASS: the warm set is present and verified"
      WAITING = "attest: WAITING: no Windows session/WSL interop; will retry at next Windows logon"
      OFF = "WSL burst off: 0 active slots; operator hold=no; configured slots=0"
      ON3 = "WSL burst on: 3 active slots; operator hold=no; configured slots=3"
      # ci-burst's awk stamp, then an optional stamp of the product's own.
      STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) (?:\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ )?(.*)$")

      observed = {}
      host: dict[str, int] = {"disk": 0, "available_min": 2**62, "qemu_rss": 0}
      results = {}


      disk_last = {}


      def sample_disk(name):
          """One line: guest disk throughput since the last sample, I/O pressure and load."""
          text = wsl.succeed("cat /proc/diskstats; echo ---; cat /proc/pressure/io /proc/loadavg 2>/dev/null")
          stats, _, rest = text.partition("---")
          read = write = 0
          for line in stats.splitlines():
              f = line.split()
              if len(f) > 9 and re.fullmatch(r"vd[a-z]|loop\d+", f[2]):
                  read += int(f[5])
                  write += int(f[9])
          now = time.monotonic()
          last = disk_last.get(name)
          disk_last[name] = (now, read, write)
          if last:
              span = max(now - last[0], 1)
              print(
                  f"DISK [{name}]: read {(read - last[1]) * 512 / 1e6 / span:.0f} MB/s, write {(write - last[2]) * 512 / 1e6 / span:.0f} MB/s; "
                  + " | ".join(l.strip() for l in rest.strip().splitlines()[:3])
              )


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


      def start_attestation(name, command="sudo ci-burst attest --release-hold"):
          """Launch the installed attestation as alex, on a pty, logging to LOG_DIR/<name>.log."""
          log = f"{LOG_DIR}/{name}.log"
          wsl.succeed(f"rm -f {log} {log}.status")
          inner = f"script -qec {shlex.quote(command)} /dev/null"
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


      def print_timings(log):
          for seconds, line in phase_timings(log)[0]:
              print(f"TIMING {seconds:7.0f}s  {line}")


      def follow(name, log_path, finished, timeout=RUN_TIMEOUT, release_slots=True, private_log=False):
          """Print the log as it grows and release each finished slot's host
          blocks until finished() returns a value; return (value, log)."""
          released = set()
          shown = 0
          deadline = time.monotonic() + timeout
          while True:
              sample_host()
              sample_disk(name)
              # Clean page cache only; with free page reporting the host gets it back.
              wsl.succeed("sync; echo 1 > /proc/sys/vm/drop_caches")
              # Finished first: a run that ends between the reads keeps its tail.
              done = finished()
              path = log_path()
              if private_log and path:
                  # Until the leak check passes, only these fixed slot receipts
                  # may leave the guest. They still drive sparse-disk relief.
                  text = wsl.succeed(f"grep -Eo 'PASS: slot [1-3] fresh restart|HOST: failed attestation slot [1-3] was cleaned up' {path} 2>/dev/null || true")
              else:
                  text = wsl.succeed(f"cat {path} 2>/dev/null || true") if path else ""
              lines = text.splitlines()
              for line in lines[shown:]:
                  print(f"[{name}] {line}")
              shown = len(lines)
              if release_slots:
                  done_slot = r"PASS: slot (\d) fresh restart|HOST: failed attestation slot (\d) was cleaned up"
                  for slot in {int(a or b) for a, b in re.findall(done_slot, text)}:
                      if slot not in released:
                          print(wsl.succeed(f"wsl-ci-rehearsal release-slot {slot}").strip())
                          released.add(slot)
              if done is not None:
                  return done, text
              if time.monotonic() > deadline:
                  print_timings(text)
                  if not private_log:
                      diagnose()
                  raise Exception(f"{name}: attestation still running after {timeout}s")
              time.sleep(20)


      def wait_attestation(name, timeout=RUN_TIMEOUT, release_slots=True):
          """Follow a console attestation; return (status, log)."""
          log = f"{LOG_DIR}/{name}.log"

          def finished():
              status = wsl.succeed(f"cat {log}.status 2>/dev/null || true").strip()
              return int(status) if status else None

          return follow(name, lambda: log, finished, timeout, release_slots)


      def attest(name, expect_ok=True):
          started = time.monotonic()
          start_attestation(name)
          status, log = wait_attestation(name)
          wall = time.monotonic() - started
          print_timings(log)
          print(f"{name}: exit {status}, wall {wall / 60:.1f} min")
          report_host()
          results[name] = {"status": status, "wall": wall, "log": log}
          if expect_ok:
              assert status == 0 and OK in log, f"{name}: attestation did not pass (exit {status})"
          return status, log


      def result_line():
          return wsl.succeed(f"cat {RESULT} 2>/dev/null || true").strip()


      def apply_wsl():
          """What `atyrode apply wsl` does to this machine: activate a generation
          with switch-to-configuration (here the running one, as `test`)."""
          wsl.succeed("/run/current-system/bin/switch-to-configuration test >&2")


      def auto(name, trigger, expect):
          """Trigger the attest-auto unit, follow its log to the final result line."""
          started = time.monotonic()
          before = result_line()
          trigger()
          seen = {}

          def log_path():
              match = re.search(r"; log: (\S+)$", result_line())
              if match:
                  seen["log"] = match.group(1)
              return seen.get("log")

          def finished():
              line = result_line()
              if line.startswith("attest: RUNNING") and "while-running" not in seen:
                  # What the operator sees while the unit works, hold taken.
                  out, err = status_lines("alex")
                  if "Pool: DRAINING" in err or "Pool: OFF and HELD" in err:
                      seen["while-running"] = (out, err)
              return line if line != before and not line.startswith("attest: RUNNING") else None

          line, log = follow(name, log_path, finished)
          observed[name] = seen
          wall = time.monotonic() - started
          print_timings(log)
          print(f"{name}: {line}; wall {wall / 60:.1f} min")
          report_host()
          results[name] = {"status": line.split(":")[1].split()[0], "wall": wall, "log": log}
          assert re.fullmatch(expect, line), f"{name}: unexpected result line {line!r}"
          if log:
              assert log.rstrip().splitlines()[-1] == line, f"{name}: the log does not end with the result line"
          return line, log


      def console_drain():
          """What `atyrode apply` runs first on the operator's terminal."""
          out = wsl.succeed("set -o pipefail; runuser -l alex -c \"script -qec 'ci-burst apply-drain' /dev/null\" 2>&1 | tee /dev/stderr")
          assert "WSL burst off: no listening runners" in out or "the pool is off; nothing to drain" in out or "no pool store" in out, out
          return out


      def status_lines(user="root"):
          """ci-burst status: (stdout, stderr); as alex it goes through pkexec."""
          run = "" if user == "root" else f"runuser -u {user} -- env -u SHELL "
          out = wsl.succeed(f"{run}ci-burst status 2>/tmp/status.err").strip()
          return out, wsl.succeed("cat /tmp/status.err").strip()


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


      def scenario_held_cold():
          hold_file = f"{STORE}/operator-hold"
          isolation = "PASS: all 3 WSL slots passed runner/DinD probes and teardown"
          held_command = "sudo ci-burst attest --prepare-warm"

          def count(kind="count"):
              return int(win.succeed(f"held-registry {kind}"))

          def assert_held():
              assert wsl.succeed(f"cat {hold_file}") == original_hold, "operator hold was replaced"
              held_status = shlex.quote(OFF.replace("hold=no", "hold=yes"))
              wsl.succeed(f"set -o pipefail; ci-burst status 2>>{LOG_DIR}/held-status.log | grep -Fxq -- {held_status}")
              wsl.succeed(f"test ! -e {STORE}/control/on")
              for n in (1, 2, 3):
                  wsl.succeed(f"test ! -e {STORE}/control/registration-{n}")

          def cut_rules(chain):
              table = json.loads(wsl.succeed(f"nft -j -n list chain inet myparcelle_ci_wsl {chain}"))
              return [row["rule"]["expr"] for row in table["nftables"] if "rule" in row]

          def assert_cut():
              # Inspect before `status`: an idle status call can repair a cut
              # forgotten by an interrupted verifier and mask that regression.
              wsl.succeed("test ! -e /run/myparcelle-ci-wsl/lifted")
              # Named counter "cut_dropped" is not a verdict. Each drop must
              # actually match the protected UIDs or this pool's conntrack bit.
              mark = 0x00100000
              def number(value):
                  return int(value, 0) if isinstance(value, str) else value

              def drops(expr, kind):
                  if {"drop": None} not in expr:
                      return False
                  matches = [item["match"] for item in expr if "match" in item]
                  if len(matches) != 1:
                      return False
                  match = matches[0]
                  left, right = match["left"], match["right"]
                  if kind == "uids":
                      return (left == {"meta": {"key": "skuid"}} and match["op"] in ("==", "in")
                              and isinstance(right, dict) and {number(uid) for uid in right.get("set", [])} == {ENGINE_UID, FETCH_UID, REG_UID})
                  operands = left.get("&", []) if isinstance(left, dict) else []
                  return (match["op"] == "==" and len(operands) == 2 and operands[0] == {"ct": {"key": "mark"}}
                          and number(operands[1]) == mark and number(right) == mark)

              out = cut_rules("cut_out")
              assert any(drops(rule, "uids") for rule in out), "cut_out did not drop pool-owned sockets"
              for rules in (out, cut_rules("cut_in")):
                  assert any(drops(rule, "mark") for rule in rules), "missing drop verdict on marked connections"
              assert_held()

          def log_has(path, marker, present=True):
              check = wsl.succeed if present else wsl.fail
              check(f"grep -Fq -- {shlex.quote(marker)} {path}")

          def assert_owned_lift():
              assert wsl.succeed("cat /run/myparcelle-ci-wsl/lifted").strip() == "attest:" + original_hold.strip()
              assert not cut_rules("cut_in") and not cut_rules("cut_out")
              assert_held()

          def run_held(name, at_fetch=None):
              started = time.monotonic()
              path = start_attestation(name, held_command)
              observed_fetch = False

              def finished():
                  nonlocal observed_fetch
                  if at_fetch and not observed_fetch and win.execute("held-registry waiting")[0] == 0:
                      # An authenticated private manifest request is held open
                      # at the registry, not inferred from a timer or CLI log.
                      log_has(path, isolation)
                      sockets = wsl.succeed("ss -H -4nte state established "
                                            "'dst ${heldFixture.address} dport = :${toString heldFixture.privatePort}'")
                      assert re.search(rf"\buid:{FETCH_UID}\b", sockets), "private registry socket is not owned by fetch UID"
                      assert_owned_lift()
                      at_fetch()
                      observed_fetch = True
                      win.succeed("held-registry resume")
                  status = wsl.succeed(f"cat {path}.status 2>/dev/null || true").strip()
                  return int(status) if status else None

              try:
                  status, _ = follow(name, lambda: path, finished, private_log=True)
              except Exception:
                  # Do not revert fixture pins or remove its auth while a
                  # failed observation has left the console process running.
                  wsl.execute("ci-burst off >/dev/null 2>&1")
                  wsl.execute(f"systemctl stop wsl-rehearsal-{name}.service")
                  raise
              results[name] = {"status": status, "wall": time.monotonic() - started}
              assert not at_fetch or observed_fetch, f"{name}: no authenticated in-flight fetch observed"
              assert_cut()
              log_has(path, isolation)
              log_has(path, "Operator hold released", False)
              return status, path

          def manual_warm(name, expect_ok):
              path = f"{LOG_DIR}/held-{name}.log"
              before = count()
              rc, _ = wsl.execute(f"ci-burst warm >{path} 2>&1")
              assert (rc == 0) == expect_ok, f"manual warm {name}: exit {rc}"
              log_has(path, WARM_PASS, expect_ok)
              for marker in ("FETCH:", "RETRY:"):
                  log_has(path, marker, False)
              assert count() == before, f"manual warm {name} contacted the registry"
              return path

          win.succeed("held-registry start")
          try:
              wsl.succeed("held-warm-fixture setup")
              wsl.succeed("""runuser -l alex -c "script -qec 'sudo ci-burst off --hold' /dev/null" """)
              original_hold = wsl.succeed(f"cat {hold_file}")
              assert original_hold.strip()
              assert_cut()

              # Model the authoritative lock held by a previous warm writer.
              # No listener needs to start: attest must refuse before lifting.
              lock = f"{STORE}/warm/.lock"
              lock_unit = "held-prior-warm.service"
              baseline = count()
              cut_seq = wsl.succeed("cat /run/myparcelle-ci-wsl/cut-seq")
              wsl.succeed(f"systemd-run --quiet --collect --unit={lock_unit} "
                          f"${pkgs.util-linux}/bin/flock {lock} ${pkgs.coreutils}/bin/sleep infinity")
              try:
                  wsl.wait_until_succeeds(f"flock -s -n -E 73 {lock} true; test $? -eq 73", timeout=15)
                  path = start_attestation("held-stale-writer", held_command)
                  wsl.wait_until_succeeds(f"test -s {path}.status", timeout=30)
                  assert int(wsl.succeed(f"cat {path}.status")) != 0
                  log_has(path, "a warm fetch is still active")
                  log_has(path, WARM_PASS, False)
                  assert count() == baseline
                  assert wsl.succeed("cat /run/myparcelle-ci-wsl/cut-seq") == cut_seq, "the fenced attestation lifted and re-cut"
                  assert_cut()
              except Exception:
                  wsl.execute("systemctl stop wsl-rehearsal-held-stale-writer.service")
                  raise
              finally:
                  wsl.succeed(f"systemctl stop {lock_unit}")

              # Fail the private pin, not isolation. Preserve the current
              # generation's isolation receipt, but never claim a warm PASS.
              wsl.succeed("held-warm-fixture remove-token")
              private_before = count("private")
              rc, path = run_held("held-missing-token")
              assert rc != 0 and count("private") == private_before
              log_has(path, "none is installed")
              log_has(path, "FAIL: warm preparation incomplete")
              log_has(path, WARM_PASS, False)
              wsl.succeed("ci-burst verification-status")
              wsl.fail("held-warm-fixture verify")
              manual_warm("incomplete", False)
              assert_cut()

              # Repeat from a completely empty warm archive, not from the
              # public fixture pins successfully fetched in the missing-token run.
              wsl.succeed("held-warm-fixture leaks")
              wsl.succeed("held-warm-fixture restore-token")
              wsl.succeed("held-warm-fixture cold")
              wsl.succeed(f"test -z \"$(find {STORE}/warm -mindepth 1 -maxdepth 1 -type d -print -quit)\"")
              win.succeed("held-registry pause")

              def contend():
                  log_has(manual_warm("contended", False), "warm lock")
                  # A separate PTY uses the real apply CLI. Even a regression
                  # in preflight cannot activate the intentionally absent candidate.
                  candidate = "/run/atyrode-wsl-ci-no-such-candidate"
                  wsl.succeed(f"test ! -e {candidate} && test ! -e {STORE}/apply-restore")
                  generation = wsl.succeed("readlink -f /run/current-system")
                  apply_log = f"{LOG_DIR}/held-apply-refusal.log"
                  rc, _ = wsl.execute("timeout 15s runuser -u alex -- script -qec "
                                      f"'/etc/profiles/per-user/alex/bin/atyrode apply wsl --candidate {candidate}' "
                                      f"/dev/null >{apply_log} 2>&1 </dev/null")
                  assert rc == 69, "a second terminal apply was not promptly refused"
                  log_has(apply_log, "ci-burst: another toggle/verification is running")
                  # Check for contention specifically, not a missing file or
                  # failed executable. A shared probe conflicts only with an exclusive lease.
                  rc, _ = wsl.execute("flock -s -n -E 73 /run/atyrode-wsl-ci-activation.lock true")
                  assert rc == 73, "the preparation gave up its exclusive activation lease"
                  assert wsl.succeed("readlink -f /run/current-system") == generation
                  wsl.succeed(f"test ! -e {STORE}/apply-restore && test ! -e {REQUEST}")
                  assert_owned_lift()

              rc, path = run_held("held-cold", contend)
              assert rc == 0, f"held-cold: exit {rc}"
              log_has(path, WARM_PASS)
              wsl.succeed("ci-burst verification-status")
              wsl.succeed("held-warm-fixture verify")
              wsl.succeed("held-warm-fixture remove-token")
              manual_warm("cached", True)
              assert_cut()

              # A plain off must preempt even a paused authenticated fetch,
              # without replacing the hold, readmitting traffic or claiming PASS.
              wsl.succeed("held-warm-fixture leaks")
              wsl.succeed("held-warm-fixture restore-token")
              wsl.succeed("held-warm-fixture cold")
              win.succeed("held-registry pause")
              stopped_at = None

              def stop():
                  nonlocal stopped_at
                  stopped_at = (count(), count("authenticated"))
                  wsl.succeed("ci-burst off", timeout=timedelta(seconds=30))
                  assert_cut()

              rc, path = run_held("held-stop", stop)
              assert rc != 0 and (count(), count("authenticated")) == stopped_at, "fetch survived the explicit stop"
              # Prove the cut still blocks this fetch identity on the wire;
              # a dead client alone would also leave the request count flat.
              def cut_packets():
                  table = json.loads(wsl.succeed("nft -j list counter inet myparcelle_ci_wsl cut_dropped"))
                  return next(row["counter"]["packets"] for row in table["nftables"] if "counter" in row)

              packets = cut_packets()
              wsl.fail(f"setpriv --reuid={FETCH_UID} --regid={FETCH_UID} --clear-groups "
                       "curl -qksS -4 --noproxy '*' --max-time 3 -o /dev/null https://${heldFixture.registry}/v2/")
              assert cut_packets() > packets and (count(), count("authenticated")) == stopped_at, "fetch UID was not cut at the guest firewall"
              log_has(path, WARM_PASS, False)
              wsl.fail("held-warm-fixture verify")
              wsl.succeed("held-warm-fixture leaks")
          finally:
              try:
                  wsl.succeed("held-warm-fixture cleanup")
              finally:
                  win.succeed("held-registry stop")


      def scenario_fetch_retry():
          # No archive and a stalled registry for the fetch UID: FETCH, RETRY, then success.
          wsl.succeed("rm -rf ${storeDir}/images")
          block_443(45, uids=(FETCH_UID,))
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
          print_timings(log)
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
          # Provision and admit through production control, outside the capture.
          # No actual GitHub listener or registration is needed for fixture jobs.
          if wsl.execute("ci-burst verification-status >/dev/null 2>&1")[0] != 0:
              attest("jobs-admission")
          admit_fixture_pool()
          print(wsl.succeed("wsl-ci-rehearsal prepare 2>&1", timeout=3600))
          assert status_lines()[0] == ON3, "the credential cleanup did not restore the admitted fixture pool"
          tables = {}
          for phase in ("before", "after"):
              tables[phase] = capture(phase, lambda phase=phase: print(wsl.succeed(f"wsl-ci-rehearsal job {phase} 2>&1", timeout=3600)))
          print(wsl.succeed("wsl-ci-rehearsal job clean 2>&1", timeout=3600))
          wsl.succeed("ci-burst off >&2")
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          assert status_lines()[0] == OFF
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


      def engine_receipt(n, expected):
          rc, evidence = wsl.execute(f"wsl-ci-rehearsal engine-receipt {n} 2>&1")
          print(f"ENGINE RECEIPT (exit {rc}): {evidence.strip()}")
          assert rc == expected, evidence
          return evidence

      def stop_tools_preflight():
          # Use the driver's real root shell and alex's login/PTTY before the
          # long attestation. Helpers own their private dependencies (Python,
          # Docker, jq); none needs to be added to the guest's global PATH.
          print(wsl.succeed("""set -e
              for tool in wsl-ci-rehearsal ci-burst systemctl systemd-run mkdir rmdir rm cat sleep kill sh mount unshare runuser awk date flock xargs nft setpriv ss grep curl; do
                  command -v "$tool"
              done
              runuser -l alex -c "script -qec 'sudo -n ci-burst status' /dev/null"
          """))
          assert "MainPID=0 ControlPID=0" in engine_receipt(1, 0)
          rc, text = wsl.execute("""unshare -m --propagation private sh -ec 'mount -t tmpfs none /sys/fs/cgroup; wsl-ci-rehearsal engine-receipt 1' 2>&1""")
          print(f"ENGINE RECEIPT (hidden hierarchy, exit {rc}): {text.strip()}")
          assert rc == 2 and "teardown observation unavailable" in text and "cgroup.controllers" in text
          rc, text = wsl.execute("wsl-ci-rehearsal stop-observe 1")
          assert rc == 1 and text.strip() == "container ID unavailable", (rc, text)
          unit = "myparcelle-ci-wsl-engine@3.service"
          group = wsl.succeed(f"systemctl show -p ControlGroup --value {unit}").strip()
          assert not group or group.endswith("/" + unit), group
          wsl.fail(f"systemctl is-active --quiet {unit}")
          wsl.fail("test -s /var/lib/myparcelle-ci-wsl/control/registration-1")
          wsl.succeed("ss -Hnte state established >/dev/null")
          assert status_lines()[0] == OFF

      def stop_classification():
          # Public off, in one isolated guest: slot 1 already stopped, 2 a real
          # idle daemon, 3 a service that deliberately consumes its stop timeout.
          admit_fixture_pool()
          assert "pool_down" in pool_counters()
          engine_receipt(1, 0)
          unit = "myparcelle-ci-wsl-engine@3.service"
          dropin = f"/run/systemd/system/{unit}.d/stop-test.conf"
          wsl.succeed(f"mkdir -p {shlex.quote(os.path.dirname(dropin))}")
          wsl.succeed(f"""cat > {dropin} <<'UNIT'
      [Service]
      ExecStart=
      ExecStart=${pkgs.runtimeShell} -c 'trap "" TERM; exec ${pkgs.coreutils}/bin/sleep infinity'
      TimeoutStopSec=1s
      UNIT""")
          wsl.succeed(f"systemctl daemon-reload && systemctl start myparcelle-ci-wsl-engine@2.service {unit}")
          engine_receipt(2, 1)
          engine_receipt(3, 1)
          group = wsl.succeed(f"systemctl show -p ControlGroup --value {unit}").strip()
          assert group.startswith("/system.slice/") and group.endswith("/" + unit), group
          held_off = """runuser -l alex -c "script -qec 'sudo ci-burst off --hold' /dev/null" """
          reply = wsl.succeed(held_off)
          print(f"OFF (already stopped, idle, forced timeout): {reply}")
          assert "Slots stopped." in reply
          engine_receipt(1, 0)
          engine_receipt(2, 0)
          assert "failed/failed result=timeout MainPID=0 ControlPID=0" in engine_receipt(3, 0)

          # The same failed unit and zero manager PIDs, but now a real orphan
          # in its delegated subtree. Only the cgroup census distinguishes it.
          nested = shlex.quote("/sys/fs/cgroup" + group + "/stop-survivor")
          wsl.succeed(f"mkdir -p {nested}")
          pid = wsl.succeed("(sleep 120 </dev/null >/dev/null 2>&1 & echo $!)").strip()
          assert pid.isdecimal(), pid
          try:
              wsl.succeed(f"echo {pid} > {nested}/cgroup.procs")
              assert f'"stop-survivor":{pid}' in engine_receipt(3, 1)
              rc, reply = wsl.execute("ci-burst off 2>&1")
              print(f"OFF (live descendant, exit {rc}): {reply}")
              assert rc != 0 and "live resources" in reply and f'"stop-survivor":{pid}' in reply
              assert "operator hold=yes" in status_lines()[0]
          finally:
              wsl.succeed(f"kill {pid}")
              wsl.wait_until_succeeds(f"rmdir {nested}", timeout=timedelta(seconds=5))

          # Hide cgroupfs only from this off caller, never from systemd. The
          # unit is dead but its population cannot be established: stay held.
          rc, reply = wsl.execute("""unshare -m --propagation private sh -ec 'mount -t tmpfs none /sys/fs/cgroup; ci-burst off' 2>&1""")
          print(f"OFF (unobservable hierarchy, exit {rc}): {reply}")
          assert rc != 0 and "teardown observation unavailable" in reply and "cannot verify teardown" in reply
          assert "operator hold=yes" in status_lines()[0]
          wsl.succeed(f"rm {dropin}; systemctl daemon-reload; ci-burst off")
          wsl.succeed("""runuser -l alex -c "script -qec 'sudo ci-burst release' /dev/null" """)
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          assert status_lines()[0] == OFF

      def scenario_auto():
          # First upgrade: an older launcher cannot leave a drain record.
          # Keep the exact console hold while the new generation attests.
          hold = f"{STORE}/operator-hold"
          wsl.succeed("script -qec 'ci-burst off --hold' /dev/null")
          before = wsl.succeed(f"cat {hold}").strip()
          wsl.fail(f"test -e {STORE}/apply-restore")
          line, log = auto("auto-first-held", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; operator hold from before the apply is kept; pool stays off")
          assert "Operator hold released" not in log
          wsl.fail(f"test -e {REQUEST}")
          out, err = status_lines("alex")
          assert out == OFF.replace("hold=no", "hold=yes") and err.splitlines()[0] == line, (out, err)
          assert "Pool: OFF and HELD: no job runs on this PC." in err and "Last attestation: PASSED " in err, err
          assert wsl.succeed(f"cat {hold}").strip() == before
          wsl.fail("runuser -u alex -- env -u SHELL ci-burst on")
          auto("auto-first-warm", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; receipt unchanged, nothing to re-run")
          assert status_lines()[0] == OFF.replace("hold=no", "hold=yes")
          assert wsl.succeed(f"cat {hold}").strip() == before
          wsl.fail("runuser -u alex -- env -u SHELL ci-burst on")
          wsl.succeed("script -qec 'ci-burst release' /dev/null")
          print(f"STATUS AFTER FIRST APPLY:\n{err}")
          assert "Traffic today" in err and "Ceilings: " in err, err
          stop_classification()
          scenario_stop()
          # The pool is on (with slots that never contact GitHub) when an
          # applied change invalidates the receipt; one more IPv4 rule that
          # applies to the engine UID stands in for that change.
          wsl.succeed("wsl-ci-rehearsal dummy-slots on")
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3
          wsl.succeed("ip -4 rule add priority 31000 fwmark 0x2a lookup main")
          wsl.fail("ci-burst verification-status")
          _, log = auto("auto-drain", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; pool restored on \(3 slots\)")
          assert "HOST: draining before attestation: WSL burst on: 3 active slots" in log
          assert "Operator hold released; automatic starts are allowed." in log
          out, err = status_lines("alex")
          assert out == ON3 and "; pool restored on (3 slots)" in err, (out, err)
          assert "Pool: ON: 3 of 3 slots running jobs for GitHub." in err, err
          running = observed["auto-drain"].get("while-running")
          assert running and ("the attestation after your last apply is draining" in running[1] or "an attestation is running now" in running[1]), running
          print(f"WHILE IT RUNS, ci-burst status says:\n{running[1]}")
          wsl.succeed("ci-burst verification-status >&2")
          # An apply that changes nothing re-runs nothing.
          auto("auto-unchanged", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; receipt unchanged, nothing to re-run")
          # The one-step apply: the console half (`ci-burst apply-drain`, run by
          # `atyrode apply` on the operator's terminal) drains the pool under its
          # own hold and records what it was; the unit then restores it.
          # (a) the pool on, the receipt unchanged.
          drained = console_drain()
          assert "Operator hold set for the apply" in drained, drained
          out, err = status_lines("alex")
          assert out == "WSL burst off: 0 active slots; operator hold=yes; configured slots=0", out
          wsl.fail("runuser -u alex -- env -u SHELL ci-burst on")
          auto("apply-unchanged", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; receipt unchanged, nothing to re-run; pool restored on \(3 slots\)")
          out, err = status_lines("alex")
          assert out == ON3, (out, err)
          # (b) the pool on, a changed receipt: drain, attest, hold released, pool restored.
          wsl.succeed("ip -4 rule add priority 31002 fwmark 0x2c lookup main")
          # Model the terminal wrapper's actual lock lifetime: take its
          # installed lock before draining, and hold it through the unit PASS.
          console_lock = "/run/atyrode-wsl-ci-console-apply.lock"
          lock_unit = "wsl-rehearsal-console-apply.service"
          flock = "${pkgs.util-linux}/bin/flock"
          systemctl = "${pkgs.systemd}/bin/systemctl"
          wsl.succeed(
              f"${pkgs.systemd}/bin/systemd-run --quiet --collect --unit={lock_unit} "
              f"{flock} {console_lock} ${pkgs.coreutils}/bin/sleep infinity"
          )
          try:
              # Only the conflict exit status counts; a missing lock file
              # or executable is not evidence that the unit acquired it.
              wsl.wait_until_succeeds(
                  f"if {flock} -n -E 73 {console_lock} ${pkgs.coreutils}/bin/true; then exit 1; "
                  f'else test "$?" -eq 73 && {systemctl} is-active --quiet {lock_unit}; fi',
                  timeout=15,
              )
              console_drain()
              _, log = auto("apply-changed", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; pool restored on \(3 slots\)")
              assert "PASS: terminal apply was refused by the active console apply lock" in log
              wsl.succeed(f"{systemctl} is-active --quiet {lock_unit}")
          finally:
              wsl.succeed(f"{systemctl} stop {lock_unit}")
          assert "Operator hold released; automatic starts are allowed." in log
          out, err = status_lines("alex")
          assert out == ON3, (out, err)
          wsl.succeed("ci-burst verification-status >&2")
          wsl.succeed("ci-burst off >&2")
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          assert status_lines()[0] == OFF
          # (c) a hold the operator set stays: the pool is off and held before
          # the apply, and after a passing attestation.
          wsl.succeed("ip -4 rule add priority 31003 fwmark 0x2d lookup main")
          wsl.succeed(
              "runuser -l alex -c \"script -qec 'sudo ci-burst off --hold' /dev/null\" | tee /dev/stderr"
              " | grep -F 'Operator hold set'"
          )
          drained = console_drain()
          assert "Operator hold already set; it stays as it is." in drained, drained
          auto("apply-held", apply_wsl, r"attest: PASS at \S+ for /nix/store/\S+; operator hold from before the apply is kept; pool stays off")
          out, err = status_lines("alex")
          assert out == "WSL burst off: 0 active slots; operator hold=yes; configured slots=0", out
          wsl.succeed(
              "runuser -l alex -c \"script -qec 'sudo ci-burst release' /dev/null\" | tee /dev/stderr"
              " | grep -F 'Operator hold released'"
          )
          assert status_lines()[0] == OFF
          # (d) an apply that activated nothing puts the pool back.
          wsl.succeed("wsl-ci-rehearsal dummy-slots on")
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3
          console_drain()
          aborted = wsl.succeed("set -o pipefail; runuser -l alex -c \"script -qec 'ci-burst apply-abort' /dev/null\" 2>&1 | tee /dev/stderr")
          assert "apply did not activate; restored; pool restored on (3 slots)" in aborted, aborted
          assert status_lines()[0] == ON3
          # (e) the operator releases the apply's hold, or switches the pool,
          # instead of finishing the apply: the record dies with it and can
          # never turn the pool on later.
          console_drain()
          wsl.succeed("test -e /var/lib/myparcelle-ci-wsl/apply-restore")
          wsl.succeed(
              "runuser -l alex -c \"script -qec 'sudo ci-burst release' /dev/null\" | tee /dev/stderr"
              " | grep -F 'Operator hold released'"
          )
          wsl.fail("test -e /var/lib/myparcelle-ci-wsl/apply-restore")
          # Plain off must cancel restoration even if verification owns the
          # controller lock and off cannot complete the rest of the toggle.
          console_drain()
          wsl.succeed(f"test -e {STORE}/apply-restore")
          wsl.fail("flock /run/myparcelle-ci-wsl/control ci-burst off")
          wsl.fail(f"test -e {STORE}/apply-restore")
          wsl.succeed("script -qec 'ci-burst release' /dev/null")
          assert status_lines()[0] == OFF
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3
          wsl.succeed("ci-burst off >&2")
          dropin = "/run/systemd/system/myparcelle-ci-wsl-slot@1.service.d"
          wsl.succeed(f"mkdir -p {dropin}; printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > {dropin}/rehearsal-start-fault.conf; systemctl daemon-reload")
          code, output = wsl.execute("ci-burst on 2>&1")
          assert code != 0 and "could not start slot 1" in output and "WSL burst on:" not in output, output
          wsl.succeed(f"rm {dropin}/rehearsal-start-fault.conf; systemctl daemon-reload; ci-burst off")
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          assert status_lines()[0] == OFF


      def scenario_autofail():
          # The failure path of an unattended apply, with the pool on: it
          # drains, holds, fails inside slot 1 (the engine UID cannot reach
          # github.com), and stays off and held with a message where the
          # operator will look: `ci-burst status` and the next terminal.
          if wsl.execute("ci-burst verification-status >/dev/null 2>&1")[0] != 0:
              attest("autofail-first")
          wsl.succeed("wsl-ci-rehearsal dummy-slots on")
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3
          wsl.succeed("ip -4 rule add priority 31001 fwmark 0x2b lookup main")
          block_443(0, uids=(ENGINE_UID,))
          line, log = auto("auto-fail", apply_wsl, r"attest: FAIL at \S+: .*; log: \S+")
          assert "HOST: draining before attestation: WSL burst on: 3 active slots" in log
          assert "DIAG slot 1" in log and "HOST: failed attestation slot 1 was cleaned up" in log
          out, err = status_lines("alex")
          assert out == "WSL burst off: 0 active slots; operator hold=yes; configured slots=0", out
          assert err.splitlines()[0] == line, err
          assert "Pool: OFF and HELD: no job runs on this PC." in err and "the last attestation FAILED" in err, err
          wsl.fail("systemctl is-active --quiet myparcelle-ci-wsl-slot@1.service")
          # No way back on until an attestation passes, for alex or anyone.
          wsl.fail("runuser -u alex -- env -u SHELL ci-burst on")
          # Where he will see it: the next terminal he opens.
          shown = wsl.succeed("runuser -l alex -c 'bash -ic true' 2>&1")
          print(f"NEXT TERMINAL SHOWS:\n{shown}")
          assert "the attestation after your last apply FAILED" in shown and "OFF and HELD" in shown
          # Fix the cause; the console attestation clears the hold the unit left.
          unblock_443()
          attest("autofail-recover")
          wsl.fail("test -e /var/lib/myparcelle-ci-wsl.notice")
          out, err = status_lines("alex")
          assert out == OFF and "PASSED" in err, (out, err)
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          wsl.succeed("ip -4 rule del priority 31001 fwmark 0x2b lookup main")


      def scenario_no_interop():
          # No Windows session: the unit fails closed and keeps the request.
          wsl.succeed("touch /run/wsl-rehearsal-no-interop")
          auto("no-interop", apply_wsl, re.escape(WAITING))
          wsl.succeed(f"test -s {REQUEST}")
          out, err = status_lines("alex")
          assert out == OFF and err.splitlines()[0] == WAITING, (out, err)
          assert "waiting for a Windows session" in wsl.succeed("cat /var/lib/myparcelle-ci-wsl.notice")
          # The next Windows logon runs the At-log-on task, as root without a
          # terminal: wsl.exe -d atyrode-nixos -u root --exec ci-burst resume.
          wsl.succeed("rm /run/wsl-rehearsal-no-interop")

          def logon():
              wsl.succeed("systemd-run --quiet --collect --unit=wsl-rehearsal-logon /run/current-system/sw/bin/ci-burst resume")

          auto("logon-retry", logon, r"attest: PASS at \S+ for /nix/store/\S+; pool off, as before")
          wsl.fail(f"test -e {REQUEST}")
          wsl.succeed("systemctl is-active wsl-rehearsal-logon.service")
          wsl.succeed("systemctl stop wsl-rehearsal-logon.service")
          assert status_lines("alex")[0] == OFF


      CURL = "curl -q -4 --fail --noproxy '*' -sS -o /dev/null --max-time 300 -w '%{size_download} %{size_upload} %{time_total}\\n'"
      DOWN = "https://speed.cloudflare.com/__down?bytes=50000000"
      UP = "https://speed.cloudflare.com/__up"


      def rate(output):
          down, up, seconds = output.split()[-3:]
          return (float(down) + float(up)) / float(seconds), float(down) + float(up)

      def slot_run(slot, command):
          """Run COMMAND in slot SLOT's engine; show its output and errors either way."""
          status, output = wsl.execute(f"wsl-ci-rehearsal slot-run {slot} {shlex.quote(command)} 2>&1")
          print(f"slot-run {slot} (exit {status}): {output.strip()}")
          assert status == 0, f"slot-run {slot} failed"
          return output

      def pool_counters():
          """The host guard's byte counters: arrived and dropped, each way."""
          listing = json.loads(wsl.succeed("nft -j list counters table inet myparcelle_ci_wsl"))
          return {
              item["counter"]["name"]: item["counter"]["bytes"]
              for item in listing["nftables"]
              if "counter" in item and item["counter"]["name"].startswith("pool_")
          }

      class GatewayWindow(NamedTuple):
          seconds: float
          down: int
          up: int
          peak_down: float  # bytes/s over a complete sampling interval
          peak_up: float

      def gateway_window(label, transfer):
          """Meter one blocking guest transfer on the simulated upstream gateway."""
          table = "ip wsl_rehearsal_meter"
          guest = "${nodes.wsl.networking.primaryIPAddress}"
          # The forward hook sees the guest address after DNAT / before SNAT.
          # Local Windows canaries use input/output, never this chain. These
          # rules count all forwarded IPv4 bytes (including retries), no verdict.
          rules = [
              f"add table {table}",
              f"add counter {table} guest_down",
              f"add counter {table} guest_up",
              f"add chain {table} guest_forward {{ type filter hook forward priority -1; }}",
              f'add rule {table} guest_forward iifname "eth0" oifname "eth1" ip daddr {guest} counter name guest_down',
              f'add rule {table} guest_forward iifname "eth1" oifname "eth0" ip saddr {guest} counter name guest_up',
          ]

          def snapshot():
              start = time.monotonic()
              listing = win.succeed(f"nft -j list counters table {table}", timeout=timedelta(seconds=5))
              end = time.monotonic()
              assert end - start < 1, "gateway snapshot too slow for a ten-second sample"
              counts = {c["name"]: c["bytes"] for row in json.loads(listing)["nftables"] if (c := row.get("counter"))}
              return (start + end) / 2, counts["guest_down"], counts["guest_up"]

          win.succeed("nft -f - <<'METER'\n" + "\n".join(rules) + "\nMETER")
          try:
              # Only the worker touches wsl during the transfer; the driver
              # samples win over its control channel, not the metered network.
              with ThreadPoolExecutor(max_workers=1) as worker:
                  samples = [snapshot()]
                  work = worker.submit(transfer)
                  while True:
                      done, _ = wait([work], timeout=10)
                      samples.append(snapshot())
                      if done:
                          break
                  work.result()
          finally:
              win.succeed(f"nft delete table {table}")

          start, first_down, first_up = samples[0]
          peak_down = peak_up = 0.0
          for (previous, d0, u0), (stamp, d1, u1) in zip(samples, samples[1:]):
              duration = stamp - previous
              assert 0 < duration <= 12, f"invalid gateway sample duration: {duration}s"
              down, up = d1 - d0, u1 - u0
              assert min(down, up) >= 0, "gateway counter went backwards"
              print(f"GATEWAY {label} +{previous-start:.2f}..{stamp-start:.2f}s: forwarded IPv4 "
                    f"down {down} B ({down / duration / 125000:.2f} Mbit/s), up {up} B ({up / duration / 125000:.2f} Mbit/s)")
              if duration >= 10:
                  peak_down = max(peak_down, down / duration)
                  peak_up = max(peak_up, up / duration)
          end, last_down, last_up = samples[-1]
          seconds, down, up = end - start, last_down - first_down, last_up - first_up
          print(f"GATEWAY {label} total {seconds:.2f}s: forwarded IPv4 down {down} B ({down / seconds / 125000:.2f} Mbit/s), "
                f"up {up} B ({up / seconds / 125000:.2f} Mbit/s); peak full interval down {peak_down / 125000:.2f}, up {peak_up / 125000:.2f} Mbit/s")
          return GatewayWindow(seconds, down, up, peak_down, peak_up)

      def concurrent(jobs):
          """Run shell JOBS (name -> command line) at once on the guest; return
          (gateway window, guest counter deltas, name -> output) with exit codes checked."""
          lines = ["#!/bin/sh", "cd /tmp"]
          for name, command in jobs.items():
              lines.append(f"( {command} >/tmp/bw.{name} 2>&1; echo $? >/tmp/bw.{name}.status ) &")
          lines.append("wait")
          # A script file, not an inline `&`: the driver's shell does not wait
          # for background jobs started on its own command line.
          wsl.succeed("rm -f /tmp/bw.*")
          wsl.succeed("cat >/tmp/bw-run.sh <<'WSL_CI_EOF'\n" + "\n".join(lines) + "\nWSL_CI_EOF")
          before = pool_counters()
          wire = gateway_window(",".join(jobs), lambda: wsl.succeed("sh /tmp/bw-run.sh", timeout=timedelta(minutes=6)))
          after = pool_counters()
          outputs = {}
          for name in jobs:
              status = wsl.succeed(f"cat /tmp/bw.{name}.status").strip()
              outputs[name] = wsl.succeed(f"cat /tmp/bw.{name}")
              print(f"BANDWIDTH job {name}: exit {status}: {outputs[name].strip()[-300:]}")
              assert status == "0", f"bandwidth job {name} failed"
          return wire, {k: after[k] - before[k] for k in after}, outputs

      def admit_fixture_pool():
          # Replace only the GitHub listener; the public on command must admit
          # the pool, lift its cut, and start the three real slot units.
          wsl.succeed("wsl-ci-rehearsal dummy-slots on")
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3

      def start_traffic_pool():
          admit_fixture_pool()
          wsl.succeed("printf '%s\\n' 1 2 3 | xargs -P 3 -n 1 wsl-ci-rehearsal slot-engine")
          # This banks traffic and re-cuts an idle pool. An admitted job must
          # still resolve a public name and receive bytes inside its own engine.
          wsl.succeed("ci-burst traffic-sample")
          for n in (1, 2, 3):
              probe = "curl -q --noproxy '*' -fsS --max-time 20 -o /dev/null -w '%{remote_ip} %{size_download}' https://speed.cloudflare.com/__down?bytes=65536"
              peer, received = slot_run(n, probe).split()
              assert peer and int(received) == 65536, (n, peer, received)

      def scenario_stop():
          # Stopping is a packet cutoff first, then teardown. Three real slot engines download
          # at the ceiling, a slot is stuck in its stop (the registration lock held for 90 s, a
          # registration on record); `ci-burst off --hold` must stop every packet of the pool
          # within 2 s of the command, and none may flow again until `on`.
          start_traffic_pool()
          wsl.succeed("wsl-ci-rehearsal plant-registration 1")
          wsl.succeed("wsl-ci-rehearsal hold-lock 90")
          wsl.wait_until_succeeds("! flock -n /run/myparcelle-ci-wsl/registrations true", timeout=10)
          # Keep each upstream transfer in the size range exercised by the
          # bandwidth scenario. A short HTTP error body is not download load.
          download = f"curl -q --noproxy '*' -fsS --max-time 300 -o /dev/null -w 'HTTP %{{http_code}}: %{{size_download}} bytes\\n' {DOWN}"
          stream = f"for part in 1 2 3 4 5 6 7 8; do {download} || exit $?; done"
          loads = "; ".join(
              f"( ( rc=0; wsl-ci-rehearsal stop-load {n} {shlex.quote(stream)} || rc=$?; echo exit=$rc ) >/tmp/stop.load.{n} 2>&1 & echo $! >/tmp/stop.load.{n}.pid )" for n in (1, 2, 3)
          )
          wsl.succeed(loads)

          def observe(n):
              code, sample = wsl.execute(f"wsl-ci-rehearsal stop-observe {n}")
              print(f"STOP: slot {n} observation (exit {code}): {sample.strip()}")
              match = re.fullmatch(r"([0-9a-f]{64}) (\d+) (\d+)", sample.strip())
              return (match[1], int(match[2]), int(match[3])) if code == 0 and match else None

          def report_senders():
              for n in (1, 2, 3):
                  path = f"/tmp/stop.load.{n}"
                  running = wsl.execute(f"kill -0 $(cat {path}.pid) 2>/dev/null")[0] == 0
                  log = wsl.succeed(f"cat {path}")
                  exit_code = re.search(r"^exit=(\d+)$", log, re.M)
                  state = f"exited {exit_code[1]}" if exit_code else "still running" if running else "exited without a status"
                  # Only numeric outcomes go in the receipt; no headers, body or unfiltered stderr.
                  responses = re.findall(r"^HTTP (\d{3}): (\d+) bytes$", log, re.M)
                  errors = re.findall(r"^curl: \((\d+)\)", log, re.M)
                  # Exit 125 is the Docker client/daemon, not curl. Emit only
                  # a bounded diagnostic class, never the command, env or raw stderr.
                  docker_error = next((label for phrase, label in (
                      ("connection refused", "connection refused"),
                      ("cannot connect", "daemon unreachable"),
                      ("no such file or directory", "file or socket missing"),
                      ("no such container", "container missing"),
                      ("failed to create task", "task creation failed"),
                      ("permission denied", "permission denied"),
                      ("context canceled", "operation canceled"),
                      ("connection reset", "connection reset"),
                      ("eof", "end of stream"),
                  ) if phrase in log.lower()), "unclassified") if exit_code and exit_code[1] == "125" else "none"
                  print(f"STOP: slot {n}: {state}; HTTP (status, payload bytes)={responses}; curl errors={errors}; Docker startup={docker_error}")
                  observe(n)

          wsl.succeed("systemd-run --quiet --collect --unit=wsl-stop-sampler /run/current-system/sw/bin/wsl-ci-rehearsal stop-sampler")
          wsl.wait_until_succeeds("test -s /tmp/stop-sampler.log", timeout=10)
          # Slot 1 is deliberately torn down. First prove it actually started,
          # with all three networks live, not merely three background shell PIDs.
          try:
              wsl.wait_until_succeeds("""set -o pipefail; for n in 1 2 3; do
                  wsl-ci-rehearsal stop-observe "$n" | awk 'NF == 3 && $3 ~ /^[1-9][0-9]*$/ {ok=1} END {exit !ok}' || exit 1
              done""", timeout=timedelta(seconds=30))
          except Exception:
              report_senders()
              raise
          original = {n: observe(n) for n in (1, 2, 3)}
          for n in (1, 2, 3):
              engine_receipt(n, 1)
          # A slot stuck in its stop: the unit's ExecStopPost must neither wait for the lock nor for the network.
          t0 = time.monotonic()
          wsl.succeed("systemctl stop myparcelle-ci-wsl-slot@1.service")
          assert time.monotonic() - t0 < 25, "stopping a slot unit waited on cleanup"
          engine_receipt(1, 0)
          first = {n: observe(n) for n in (2, 3)}
          before = pool_counters()
          started = time.monotonic()
          time.sleep(2)
          flowing = pool_counters()
          elapsed = time.monotonic() - started
          delta = flowing["pool_down"] - before["pool_down"]
          print(f"STOP: pre-stop pool_down {before['pool_down']} -> {flowing['pool_down']} bytes (+{delta} over {elapsed:.3f}s)")
          last = {n: observe(n) for n in (2, 3)}
          for n in (2, 3):
              launch, a, b = original[n], first[n], last[n]
              if launch is None or a is None or b is None or not (launch[0] == a[0] == b[0] and b[1] > a[1]):
                  report_senders()
                  raise AssertionError(f"slot {n}: missing same-container receive progress")
          if delta <= 500e3:
              report_senders()
              raise AssertionError("insufficient slot load before stop")
          # Only now add a registrar transfer: its bytes cannot satisfy the slot precondition.
          wsl.succeed(f"( setpriv --reuid={REG_UID} --regid={REG_UID} --clear-groups {download} >/tmp/stop.load.reg 2>&1 & echo $! >/tmp/stop.reg.pid )")
          wsl.wait_until_succeeds(f"ss -Hnte state established | grep -qw uid:{REG_UID}", timeout=10)
          wsl.fail("flock -n /run/myparcelle-ci-wsl/registrations true")
          # Shared counters cannot distinguish slots from the registrar. Confirm
          # an established HTTPS socket inside each remaining transfer container
          # in the same guest command that timestamps and requests the cutoff.
          request = """
              set -o pipefail
              for n in 2 3; do
                  if ! wsl-ci-rehearsal stop-observe "$n" | awk 'NF == 3 && $3 ~ /^[1-9][0-9]*$/ {print; live=1} END {exit !live}'; then
                      echo "STOP: slot $n was not transferring at cutoff"; exit 1
                  fi
              done
              date +%s.%N >/tmp/off-start
              runuser -l alex -c "script -qec 'sudo ci-burst off --hold' /dev/null" 2>&1
          """
          reply: list[tuple[int, str]] = []
          gateway_window("off-under-load", lambda: reply.append(wsl.execute(request, timeout=timedelta(seconds=90))))
          status, out = reply[0]
          print(f"OFF --HOLD UNDER LOAD (exit {status}):\n{out}")
          if status != 0:
              report_senders()
          time.sleep(6)
          wsl.succeed("systemctl stop wsl-stop-sampler.service")
          start = float(wsl.succeed("cat /tmp/off-start"))
          rows = [tuple(map(float, line.split())) for line in wsl.succeed("cat /tmp/stop-sampler.log").splitlines()]
          rows = [r for r in rows if r[0] >= start - 3]
          last_change = max((cur[0] for prev, cur in zip(rows, rows[1:]) if cur[1] > prev[1]), default=None)
          assert last_change is not None, "no pool traffic in the samples"
          lag = last_change - start
          dropped = rows[-1][2] - rows[0][2]
          print(f"STOP: last pool packet at {lag:+.2f}s after the command; cut dropped {dropped:.0f} new packets")
          assert lag <= 2.0, f"the last pool packet left {lag:.1f}s after the command"
          assert rows[-1][0] - start >= 5, "the samples do not cover the time after the stop"
          assert dropped > 0, "the cutoff dropped nothing: the engines were not sending"
          # Silence on the INTERFACE, not on the pool's own counters: everything the guest transmits
          # (the harness allows nothing else) in the window starting 2 s after the command.
          quiet = [r for r in rows if r[0] >= start + 2.0]
          sent = quiet[-1][3] - quiet[0][3]
          print(f"STOP: eth0 transmitted {sent / 1e3:.1f} kB in the {quiet[-1][0] - quiet[0][0]:.1f} s from +2 s (the loads sent {(quiet[0][3] - rows[0][3]) / 1e6:.1f} MB before)")
          assert quiet[-1][0] - quiet[0][0] >= 3, "too few samples after the stop"
          assert sent < 30e3, f"eth0 still transmitted {sent / 1e3:.0f} kB after the cutoff"
          assert status == 0, f"off --hold failed (exit {status})"
          assert "Operator hold set" in out and "Slots stopped." in out, out
          for slot in (1, 2, 3):
              wsl.fail(f"systemctl is-active --quiet myparcelle-ci-wsl-slot@{slot}.service")
              wsl.fail(f"systemctl is-active --quiet myparcelle-ci-wsl-engine@{slot}.service")
              code, sample = wsl.execute(f"wsl-ci-rehearsal stop-observe {slot}")
              launch = original[slot]
              print(f"STOP: slot {slot} after teardown (exit {code}): {sample.strip()}")
              assert launch and code != 0 and sample.strip() == f"{launch[0]} engine socket unavailable", (slot, sample)
          out, _ = status_lines()
          assert out == "WSL burst off: 0 active slots; operator hold=yes; configured slots=0", out
          # End the fixture's blocked registrar curl before any later on transition.
          wsl.succeed(f"setpriv --reuid={REG_UID} --regid={REG_UID} --clear-groups sh -c 'kill \"$1\" 2>/dev/null || ! kill -0 \"$1\" 2>/dev/null' sh $(cat /tmp/stop.reg.pid)")
          # The fetch UID is cut too, until `on`; nothing erased the registration on record.
          fetch = f"setpriv --reuid={FETCH_UID} --regid={FETCH_UID} --clear-groups {CURL} --fail --max-time 10 https://speed.cloudflare.com/__down?bytes=65536"
          wsl.fail(fetch)
          wsl.succeed("test -s /var/lib/myparcelle-ci-wsl/control/registration-1")
          wsl.succeed("systemctl stop wsl-rehearsal-lock.service")
          wsl.succeed("rm -f /var/lib/myparcelle-ci-wsl/control/registration-1")
          # The attested policy ignores the cutoff: releasing and starting is not stale.
          wsl.succeed("runuser -l alex -c \"script -qec 'sudo ci-burst release' /dev/null\"")
          wsl.succeed("ci-burst on >&2")
          assert status_lines()[0] == ON3
          wsl.succeed(fetch)
          wsl.succeed("ci-burst off >&2")
          wsl.fail(fetch)
          # The table missing altogether (the egress unit never ran, or was stopped): `off` still
          # stops everything and creates the cutoff itself.
          wsl.succeed("ci-burst on >&2")
          wsl.succeed("nft delete table inet myparcelle_ci_wsl")
          wsl.succeed("ci-burst off >&2")
          assert "drop" in wsl.succeed("nft list chain inet myparcelle_ci_wsl cut_out")
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          wsl.succeed("systemctl restart myparcelle-ci-wsl-egress.service")


      def scenario_bandwidth():
          if not any("FETCHED: " in r.get("log", "") for r in results.values()):
              attest("bandwidth-cold")
          limit = CAP * 1.1
          up_limit = UP_CAP * 1.1
          mbit = lambda value: f"{value * 8 / 1e6:.1f} Mbit/s"
          # Without the guard (root is not limited) the line is much faster,
          # so a rate at the cap below is the guard's doing.
          baseline, _ = rate(wsl.succeed(f"{CURL} {DOWN}"))
          print(f"BANDWIDTH: root (unlimited) {mbit(baseline)}; download ceiling {mbit(CAP)}, upload ceiling {mbit(UP_CAP)}")
          assert baseline > 2 * CAP, "the rehearsal network is too slow to show the cap"
          # The one-time image fetch, from its own FETCH/FETCHED lines.
          for r in results.values():
              rows = phase_timings(r.get("log", ""))[1]
              for i, (stamp, line) in enumerate(rows):
                  match = re.match(r"FETCHED: (\S+)@sha256:([0-9a-f]+) ", line)
                  if not match:
                      continue
                  begun = min(s for s, l in rows[:i] if l.startswith(f"FETCH: {match.group(1)}@"))
                  size = int(wsl.succeed(f"du -sb {STORE}/images/{match.group(2)} | cut -f1"))
                  fetched = size / max(stamp - begun, 1)
                  print(f"BANDWIDTH: skopeo fetch {match.group(1)}: {size / 1e6:.0f} MB at {mbit(fetched)}")
                  assert size < 20e6 or fetched <= limit, "the image fetch exceeded the bandwidth cap"
          start_traffic_pool()
          upload = "head -c 20000000 /dev/zero | " + f"{CURL} --data-binary @- {UP}"
          fetch_down = f"setpriv --reuid={FETCH_UID} --regid={FETCH_UID} --clear-groups {CURL} {DOWN}"
          # 1. Three slots downloading at once: one shared ceiling.
          wire, delta, out = concurrent({
              f"down{n}": f"wsl-ci-rehearsal slot-run {n} {shlex.quote(CURL + ' ' + DOWN)}" for n in (1, 2, 3)
          })
          wall = wire.seconds
          got = sum(rate(o)[1] for o in out.values())
          assert wire.down >= got and wire.down > wire.up, "gateway download direction or guest address is wrong"
          print(
              f"BANDWIDTH: three slots downloading: {got / 1e6:.0f} MB in {wall:.0f} s = {mbit(got / wall)} delivered; "
              f"{mbit(delta['pool_down'] / wall)} accepted by the guest ceiling, plus {mbit(delta['pool_down_dropped'] / wall)} dropped"
          )
          assert delta["pool_down"] / wall <= limit * 1.1, f"the status counter reports {mbit(delta['pool_down'] / wall)} against a {mbit(CAP)} ceiling"
          assert got / wall <= limit, "three slots together exceeded the download ceiling"
          assert got >= 100e6, "three slots did not download enough to show the ceiling"
          # 2. Three slots uploading at once.
          wire, delta, out = concurrent({
              f"up{n}": f"wsl-ci-rehearsal slot-run {n} {shlex.quote(upload)}" for n in (1, 2, 3)
          })
          wall = wire.seconds
          sent = sum(float(o.split()[-2]) for o in out.values())
          assert wire.up >= sent and wire.up > wire.down, "gateway upload direction or guest address is wrong"
          print(
              f"BANDWIDTH: three slots uploading: {sent / 1e6:.0f} MB in {wall:.0f} s = {mbit(sent / wall)} delivered; "
              f"{mbit(delta['pool_up'] / wall)} accepted by the guest ceiling, plus {mbit(delta['pool_up_dropped'] / wall)} dropped"
          )
          assert delta["pool_up"] / wall <= up_limit * 1.1, f"the status counter reports {mbit(delta['pool_up'] / wall)} against a {mbit(UP_CAP)} ceiling"
          assert sent / wall <= up_limit, "three slots together exceeded the upload ceiling"
          assert sent >= 50e6, "three slots did not upload enough to show the ceiling"
          # 3. Everything at once: three slots down and up, plus the fetch UID.
          mixed = f"{CURL} {DOWN} & download=$!; {upload} & uploading=$!; rc=0; wait $download || rc=$?; wait $uploading || rc=$?; exit $rc"
          jobs = {f"mixed{n}": f"wsl-ci-rehearsal slot-run {n} {shlex.quote(mixed)}" for n in (1, 2, 3)}
          jobs["fetch"] = fetch_down
          wire, delta, out = concurrent(jobs)
          wall = wire.seconds
          down_total = up_total = 0
          for name, output in out.items():
              transfers = [tuple(map(int, line.split()[:2])) for line in output.splitlines() if re.fullmatch(r"\d+ \d+ [\d.]+", line.strip())]
              assert any(d == 50_000_000 and u == 0 for d, u in transfers), f"{name}: missing complete download"
              if name != "fetch":
                  assert any(u == 20_000_000 for _, u in transfers), f"{name}: missing complete upload"
              down_total += sum(d for d, _ in transfers)
              up_total += sum(u for _, u in transfers)
          print(
              f"BANDWIDTH: everything at once: down {mbit(down_total / wall)}, up {mbit(up_total / wall)} delivered "
              f"in {wall:.0f} s; guest accepted down {mbit(delta['pool_down'] / wall)}, up {mbit(delta['pool_up'] / wall)}; "
              f"guest dropped down {mbit(delta['pool_down_dropped'] / wall)}, up {mbit(delta['pool_up_dropped'] / wall)}"
          )
          assert delta["pool_down"] / wall <= limit * 1.1 and delta["pool_up"] / wall <= up_limit * 1.1, "the guard's own counters exceed a ceiling"
          assert down_total / wall <= limit and up_total / wall <= up_limit, "slots and the fetch together exceeded a ceiling"
          assert wire.down >= down_total and wire.up >= up_total, "gateway meter missed transferred payload"
          assert wire.peak_down > 0 and wire.peak_up > 0, "missing sustained gateway samples"
          print(f"GATEWAY mixed acceptance (110% of configured ceilings): down {mbit(limit)}, up {mbit(up_limit)}")
          assert max(wire.down / wall, wire.peak_down) <= limit, "forwarded downloads exceeded the gateway allowance"
          assert max(wire.up / wall, wire.peak_up) <= up_limit, "forwarded uploads exceeded the gateway allowance"
          wsl.succeed("ci-burst off >&2")
          wsl.succeed("wsl-ci-rehearsal dummy-slots off")
          for n in (1, 2, 3):
              wsl.succeed(f"wsl-ci-rehearsal release-slot {n}")
          # The day's traffic is banked and reported in plain words.
          wsl.succeed("ci-burst traffic-sample")
          out, err = status_lines("alex")
          print(err)
          today = wsl.succeed(f"cat {STORE}/traffic/$(date +%F)").split()
          assert int(today[0]) >= down_total and int(today[2]) >= up_total, f"the ledger lost traffic: {today}"
          print(f"STATUS UNDER LOAD (after the three scenarios):\n{err}")
          assert "Traffic today" in err and "Ceilings: ${toString nodes.wsl.services.myparcelle-ci-wsl.bandwidthMbit} Mbit/s down, ${toString nodes.wsl.services.myparcelle-ci-wsl.uploadMbit} Mbit/s up" in err


      scenarios = {
          "cold": scenario_cold,
          "warm": scenario_warm,
          "held": scenario_held,
          "held-cold": scenario_held_cold,
          "fetch-retry": scenario_fetch_retry,
          "slot2-fault": scenario_slot2_fault,
          "jobs": scenario_jobs,
          "auto": scenario_auto,
          "autofail": scenario_autofail,
          "bandwidth": scenario_bandwidth,
          "no-interop": scenario_no_interop,
      }

      start_all()
      win.wait_for_unit("wsl-rehearsal-windows-canary.service")
      wsl.wait_for_unit("multi-user.target")
      wsl.wait_for_unit("wsl-rehearsal-osrelease.service")
      if "auto" in SCENARIOS:
          stop_tools_preflight()
      wsl.succeed("grep -q microsoft /run/wsl-rehearsal-osrelease")
      # The host /proc carries no file overmount (the engines must mount procfs).
      wsl.fail("findmnt -rn -o TARGET | grep -qx /proc/sys/kernel/osrelease")
      wsl.succeed("ip -4 route get ${builtins.head wslAddress.publicResolvers} | grep -q ' dev eth0 '")
      wsl.wait_until_succeeds("curl -sS --max-time 20 -o /dev/null https://ghcr.io/v2/ -w '%{http_code}' | grep -qx 401", timeout=600)
      wsl.wait_until_succeeds("curl -fsS --max-time 5 http://${nodes.win.networking.primaryIPAddress}:${toString port}/counts", timeout=300)
      wsl.succeed("curl -fsS --max-time 5 -g 'http://[${windows6}%eth0]:${toString port}/counts'")
      wsl.succeed("ci-burst status | grep -F 'WSL burst off: 0 active slots'")
      # Boot activation is not an apply: no request, nothing attested.
      wsl.fail(f"test -e {REQUEST}")
      assert result_line() == ""
      # The uplink facts attest.sh derives its native canary inputs from.
      print(wsl.succeed("ip -4 -j route get ${builtins.head wslAddress.publicResolvers}; ip -6 -j address show dev eth0 scope link; ip -br addr"))
      sample_host()
      for scenario in SCENARIOS:
          scenarios[scenario]()
      for name, result in results.items():
          print(f"RESULT {name}: {result['status']} in {result['wall'] / 60:.1f} min")
      report_host()
    '';
}
