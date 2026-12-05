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
  toggle = wslConfig.users.users.wsl-ci-toggle;
  manager = lib.findFirst (
    p: lib.getName p == "ci-burst"
  ) (throw "missing enabled GPU controller") wslGpuConfig.environment.systemPackages;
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
    start_all()
    wsl.wait_for_unit("sshd.service")
    # polkitd is bus-activated; start it so the bound below measures the toggle path.
    wsl.succeed("systemctl start polkit.service")
    client.succeed("install -m 600 ${fixtureKey}/id /root/id")
    wsl.succeed("test -x ${wslConfig.services.openssh.settings.ForceCommand}")
    wsl.fail("test -L /run/current-system/sw/bin/ci-burst-remote")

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
          ip -n ci-cut addr add 198.51.100.1/24 dev eth0
          ip -n ci-api addr add 198.51.100.2/24 dev api0
          ip -n ci-api addr add 198.51.100.3/24 dev api0
          ip netns exec ci-cut nft -f ${manager.rulesCut}
          ip netns exec ci-api python3 -m http.server 443 --bind 0.0.0.0 </dev/null >/tmp/retire-api 2>&1 &
          ip netns exec ci-api python3 -m http.server 444 --bind 0.0.0.0 </dev/null >/tmp/retire-other 2>&1 &
        """)
        curl = "curl --noproxy '*' -fs --max-time 1 -o /dev/null"
        for port in (443, 444):
            wsl.wait_until_succeeds(f"ip netns exec ci-cut {curl} http://198.51.100.2:{port}", timeout=10)

        def as_uid(uid, host="198.51.100.2", port=443):
            return f"ip netns exec ci-cut setpriv --reuid={uid} --regid={uid} --clear-groups {curl} http://{host}:{port}"

        wsl.fail(as_uid(944))
        wsl.succeed("ip netns exec ci-cut nft 'add element inet myparcelle_ci_wsl retire_ipv4 { 198.51.100.2 }'")
        wsl.succeed(as_uid(944))
        wsl.fail(as_uid(944, port=444))
        wsl.fail(as_uid(944, host="198.51.100.3"))
        for uid in (941, 942, 943):
            wsl.fail(as_uid(uid))
        wsl.wait_until_succeeds("! ip netns exec ci-cut nft list set inet myparcelle_ci_wsl retire_ipv4 | grep -q 198.51.100.2", timeout=15)
        wsl.fail(as_uid(944))
  '';
}
