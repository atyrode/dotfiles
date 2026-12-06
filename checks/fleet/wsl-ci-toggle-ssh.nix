# Runs the real WSL toggle endpoint (the sshd settings, the toggle account and
# the `ci-burst-remote` forced command from modules/nixos/myparcelle-ci-wsl.nix)
# on a VM and proves that a dev-01-style client gets an answer promptly.
# Only the listen address, the client key and the `ci-burst` verb itself are
# fixtures; the account is never linger-enabled, like on the guest.
{
  pkgs,
  wslConfig,
  wslGpuConfig,
}:
let
  inherit (pkgs) lib;
  addresses = import ./myparcelle-preview-address/address.nix;
  toggle = wslConfig.users.users.wsl-ci-toggle;
  manager = lib.findFirst (
    p: lib.getName p == "ci-burst"
  ) (throw "missing enabled GPU controller") wslGpuConfig.environment.systemPackages;
  gpuEngine = wslGpuConfig.systemd.services."myparcelle-ci-wsl-engine-gpu@".serviceConfig;
  gpuLibraries = ../../modules/nixos/myparcelle-ci-wsl-required-gpu-libs;
  seedGpuLibraries = pkgs.writeShellScript "wsl-gpu-seed-libraries" ''
    set -euo pipefail
    umask 077
    runtime=/run/myparcelle-ci-wsl
    wsl=/run/fixture-wsl
    WSL_CI_GPU_LIBRARIES=${gpuLibraries}
    source <(sed -n '/^stamp() /p; /^prepare_gpu_libraries() (/,/^)/p' ${../../modules/nixos/myparcelle-ci-wsl-slots.sh})
    install -d -m 0700 "$runtime" "$wsl/lib"
    while IFS= read -r name; do printf 'fixture %s\n' "$name" >"$wsl/lib/$name"; done <"$WSL_CI_GPU_LIBRARIES"
    printf 'fixture NVIDIA\n' >"$wsl/lib/libnvwgf2umx.so"
    prepare_gpu_libraries 3 "$wsl"
    # A nested mount must not come along for the ride into the real chroot.
    install -d -m 0755 "$runtime/gpu-libs/excluded"
    mount -t tmpfs -o size=1m,mode=0755 none "$runtime/gpu-libs/excluded"
    touch "$runtime/gpu-libs/excluded/mounted"
  '';
  readGpuLibraries = pkgs.writeShellScript "wsl-gpu-read-libraries" ''
    set -euo pipefail
    [[ $EUID == 1001 ]]
    read -r target type opts < <(${lib.getExe' pkgs.util-linux "findmnt"} -n -o TARGET,FSTYPE,OPTIONS --target /usr/lib/wsl)
    [[ $target == /usr/lib/wsl && $type == tmpfs && ,$opts, == *,ro,* ]]
    while IFS= read -r name; do
      IFS= read -r payload <"/usr/lib/wsl/lib/$name"
      [[ $payload == "fixture $name" ]]
    done <${gpuLibraries}
    [[ ! -e /usr/lib/wsl/excluded/mounted ]]
  '';
  verifyApply = pkgs.writeShellScript "wsl-gpu-apply-interlock-test" ''
    set -euo pipefail
    activation_inhibit=/run/atyrode-wsl-ci-enabled
    store_dir=/var/lib/myparcelle-ci-wsl
    hold=$store_dir/operator-hold
    apply_marker=$store_dir/apply-restore
    WSL_CI_OPERATOR=alex
    WSL_CI_CLI=/run/current-system/sw/bin/ci-burst
    fail() { echo "$*" >&2; exit 1; }
    source ${../../modules/nixos/myparcelle-ci-wsl-hold.sh}
    source <(sed -n '/^verify_apply_interlock() (/,/^)/p' ${../../modules/nixos/myparcelle-ci-wsl-control.sh})
    mkdir -p /run/myparcelle-ci-wsl
    exec 9>/run/myparcelle-ci-wsl/control
    flock -x 9
    exec 7</run/atyrode-wsl-ci-activation.lock
    flock -x 7
    verify_apply_interlock "$(readlink -f /run/current-system)"
    exec 7<&-
    status=0
    result=$(runuser -u alex -- env PATH=/nonexistent /etc/profiles/per-user/alex/bin/atyrode \
      apply wsl --candidate /run/atyrode-wsl-ci-no-such-candidate 2>&1 </dev/null) || status=$?
    if [[ $status != 69 || $result != *'apply from the managed WSL console'* ]]; then
      fail "uncontended preflight with restricted PATH: exit $status: $result"
    fi
  '';
  retirement = pkgs.writeShellScript "wsl-gpu-retirement-test" ''
    set -euo pipefail
    runtime=/tmp/wsl-retirement
    mkdir -p "$runtime"
    WSL_CI_CUT_RULES=${manager.cutRules}
    WSL_CI_RETIRE_UID=944
    org_actions=https://api.github.com/orgs/fixture/actions
    repository=$org_actions/runners
    token_file=$runtime/fixture
    printf 'synthetic fixture\n' >"$token_file"
    retire_api_ipv4=${addresses.publicPeer}
    source <(sed -n '/^request() {/,/^}/p;/^grant_gpu_retirement() {/,/^}/p;/^hold_lock() {/,/^}/p;/^hold_unlock() {/,/^}/p;/^cut_seq() {/,/^}/p;/^cut_locked() {/,/^}/p;/^cut_pool() {/,/^}/p' ${../../modules/nixos/myparcelle-ci-wsl-control.sh})
    # Do not call GitHub. The genuine nft grant must cover both returned
    # requests and transport failures even though the HTTP response is local.
    setpriv() { shift 4; "$@"; }
    curl() {
      cat >/dev/null
      nft get element inet myparcelle_ci_wsl retire_ipv4 "{ $retire_api_ipv4 }" >/dev/null || return 99
      return "$transport_result"
    }
    case "$1" in
      request)
        retire_epoch=$(cut_seq)
        transport_result=$2
        status=0
        request GET '?name=wsl-render-fixture' || status=$?
        [[ $status == "$transport_result" ]]
        ;;
      grant) grant_gpu_retirement "$2" "$retire_api_ipv4" ;;
      cut) cut_pool ;;
    esac
  '';
  # The module pins the dev-01 key and source address; the test swaps in its own
  # key and keeps `restrict` and the command (the `from=` list is checked by the
  # windows check).
  restrictions = ''restrict,command="${wslConfig.services.openssh.settings.ForceCommand}"'';
  fixtureKey =
    pkgs.runCommand "wsl-ci-toggle-fixture-key" { nativeBuildInputs = [ pkgs.openssh ]; }
      ''
        mkdir "$out"
        ssh-keygen -q -t ed25519 -N "" -C fixture -f "$out/id"
      '';
  # The real unprivileged `ci-burst` hands its verb to pkexec, under the real
  # polkit rule and action policy. Only the privileged half is a fixture.
  policy =
    lib.findFirst (p: (p.name or "") == "org.atyrode.ci-burst.policy")
      (throw "the ci-burst polkit policy is missing from the WSL system packages")
      wslConfig.environment.systemPackages;
  ciBurst = pkgs.writeShellScriptBin "ci-burst" ''
    if (( EUID != 0 )); then
      program=$(${pkgs.gnused}/bin/sed -n 's|.*exec.path">\(/nix/store/[^<]*/ci-burst-'"$1"'\)<.*|\1|p' ${policy}/share/polkit-1/actions/org.atyrode.ci-burst.policy)
      exec /run/wrappers/bin/pkexec --disable-internal-agent "$program"
    fi
    case "$1" in
      on|off) printf 'fixture ran %s as root\n' "$1" ;;
      status) echo 'WSL burst off: 0 active slots; operator hold=no; configured slots=3' ;;
      apply-drain) exec ${lib.getExe manager} "$@" ;;
      *) exit 64 ;;
    esac
  '';
  seconds = 15;
in
pkgs.testers.runNixOSTest {
  name = "wsl-ci-toggle-ssh";
  requiredFeatures.kvm = false;
  nodes = {
    wsl = _: {
      users.users.alex = {
        isNormalUser = true;
        packages = [ pkgs.atyrode ];
      };
      environment.etc."atyrode/wsl-ci-render-v1".text = "1\n";
      environment.etc."atyrode/wsl-ci-apply-drain-v1".text = "1\n";
      systemd.tmpfiles.rules = [
        "f /run/atyrode-wsl-ci-activation.lock 0644 root root -"
        "f /run/atyrode-wsl-ci-console-apply.lock 0644 root root -"
      ];
      systemd.services.wsl-gpu-library-reader.serviceConfig = {
        inherit (gpuEngine) RootDirectory MountAPIVFS;
        BindReadOnlyPaths = lib.filter (
          path: lib.hasPrefix "/nix/store:" path || lib.hasPrefix "/run/myparcelle-ci-wsl/gpu-libs:" path
        ) gpuEngine.BindReadOnlyPaths;
        Type = "oneshot";
        ExecStart = "${lib.getExe' pkgs.util-linux "setpriv"} --reuid=1001 --regid=1001 --clear-groups ${readGpuLibraries}";
      };
      services.openssh = {
        enable = true;
        authorizedKeysFiles = lib.mkForce [ "/etc/ssh/authorized_keys.d/%u" ];
        settings = wslConfig.services.openssh.settings // {
          AllowUsers = [ "wsl-ci-toggle" ];
        };
      };
      users.groups.wsl-ci-toggle = { };
      users.users.wsl-ci-toggle = {
        inherit (toggle) isSystemUser shell;
        group = "wsl-ci-toggle";
        openssh.authorizedKeys.keys = [
          "${restrictions} ${builtins.readFile "${fixtureKey}/id.pub"}"
        ];
      };
      security.pam.services.sshd.startSession =
        lib.mkForce wslConfig.security.pam.services.sshd.startSession;
      security.polkit = {
        enable = true;
        enablePkexecWrapper = true;
        inherit (wslConfig.security.polkit) extraConfig;
      };
      # The guest's system shell init can block (it calls Windows interop); a
      # shell that read it would hold every toggle request.
      environment.extraInit = "sleep 120";
      environment.systemPackages = [
        ciBurst
        pkgs.curl
        pkgs.nftables
        pkgs.python3
        policy
      ];
    };
    client = _: {
      environment.systemPackages = [ pkgs.openssh ];
    };
  };
  testScript = ''
    from datetime import timedelta

    start_all()
    wsl.wait_for_unit("sshd.service")
    # polkitd is bus-activated; start it so the bound below measures the toggle path.
    wsl.succeed("systemctl start polkit.service")
    client.succeed("install -m 600 ${fixtureKey}/id /root/id")
    wsl.succeed("test -x ${wslConfig.services.openssh.settings.ForceCommand}")
    wsl.fail("test -L /run/current-system/sw/bin/ci-burst-remote")
    with subtest("UID 1001 can read the staged libraries through the non-recursive read-only GPU chroot bind"):
        wsl.succeed("${seedGpuLibraries}")
        wsl.succeed("systemctl start wsl-gpu-library-reader.service")
        wsl.succeed("umount /run/myparcelle-ci-wsl/gpu-libs/excluded && rm -rf /run/myparcelle-ci-wsl/gpu-libs")

    def toggle(verb):
        return client.execute(
            "timeout ${toString seconds} ssh -F /dev/null -T -i /root/id -o IdentitiesOnly=yes -o BatchMode=yes "
            "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
            f"-o ServerAliveInterval=60 wsl-ci-toggle@wsl {verb} 2>&1"
        )

    status, out = toggle("status")
    print(wsl.execute("journalctl -b --no-pager -u sshd -t ci-burst-remote -t systemd-logind")[1])
    assert status == 0 and "WSL burst off" in out, (status, out)
    for verb in ("on", "off"):
        status, out = toggle(verb)
        assert status == 0 and f"fixture ran {verb} as root" in out, (status, out)
    # The cause: a logind session (and with it the user manager) for the
    # account. The 15 s bound alone could pass on a fast host.
    wsl.fail("grep -q pam_systemd /etc/pam.d/sshd")
    assert "wsl-ci-toggle" not in wsl.succeed("loginctl list-sessions --no-legend"), "toggle got a logind session"
    assert wsl.succeed("getent passwd wsl-ci-toggle").strip().endswith("/bin/dash")
    assert "request: status" in wsl.succeed("journalctl -b --no-pager -t ci-burst-remote")

    # Still a forced command: anything else is refused, with no shell.
    for verb in ("", "id", "status extra", "apply-drain"):
        status, out = toggle(verb)
        assert status == 64 and "Only on, off, and status" in out, (status, out)

    with subtest("real verifier sees lease and active-pool refusals with the enabled marker"):
        wsl.succeed("${verifyApply}")

    with subtest("real cut allows only the bounded retirement connection"):
        wsl.succeed("""
          set -e
          ip netns add ci-cut
          ip netns add ci-api
          ip link add cut0 netns ci-cut type veth peer name api0 netns ci-api
          ip -n ci-cut link set cut0 name eth0
          ip -n ci-cut link set eth0 up
          ip -n ci-api link set api0 up
          ip -n ci-cut addr add ${addresses.publicGateway}/24 dev eth0
          ip -n ci-api addr add ${addresses.publicPeer}/24 dev api0
          ip -n ci-api addr add ${addresses.ipv4}/32 dev api0
          ip -n ci-cut route add ${addresses.ipv4}/32 dev eth0
          ip netns exec ci-cut nft -f ${manager.rulesCut}
          systemd-run --unit=retire-api -p NetworkNamespacePath=/run/netns/ci-api \
            ${lib.getExe pkgs.python3} -m http.server 443 --bind 0.0.0.0
          systemd-run --unit=retire-other -p NetworkNamespacePath=/run/netns/ci-api \
            ${lib.getExe pkgs.python3} -m http.server 444 --bind 0.0.0.0
        """)
        curl = "curl --noproxy '*' -fs --max-time 1 -o /dev/null"
        for host, port in (("${addresses.publicPeer}", 443), ("${addresses.publicPeer}", 444), ("${addresses.ipv4}", 443)):
            wsl.wait_until_succeeds(f"ip netns exec ci-cut {curl} http://{host}:{port}", timeout=timedelta(seconds=30))

        def as_uid(uid, host="${addresses.publicPeer}", port=443):
            return f"ip netns exec ci-cut setpriv --reuid={uid} --regid={uid} --clear-groups {curl} http://{host}:{port}"

        wsl.fail(as_uid(944))
        wsl.succeed("ip netns exec ci-cut nft 'add element inet myparcelle_ci_wsl retire_ipv4 { ${addresses.publicPeer} }'")
        wsl.succeed(as_uid(944))
        wsl.fail(as_uid(944, port=444))
        wsl.fail(as_uid(944, host="${addresses.ipv4}"))
        for uid in (941, 942, 943):
            wsl.fail(as_uid(uid))
        wsl.wait_until_succeeds("! ip netns exec ci-cut nft list set inet myparcelle_ci_wsl retire_ipv4 | grep -qF '${addresses.publicPeer}'", timeout=timedelta(seconds=20))
        wsl.fail(as_uid(944))

        retire = "ip netns exec ci-cut ${retirement}"
        allowed = "ip netns exec ci-cut nft get element inet myparcelle_ci_wsl retire_ipv4 '{ ${addresses.publicPeer} }'"
        for transport_result in (0, 28):
            wsl.succeed(f"{retire} request {transport_result} && ! {allowed}")
        wsl.succeed(f"{retire} grant 0 && {allowed} && {retire} cut && ! {allowed}")
        wsl.fail(f"{retire} grant 0")
        wsl.fail(as_uid(944))
        wsl.succeed(f"{retire} grant 1 && {allowed}")
  '';
}
