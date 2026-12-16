# Runs the real WSL toggle endpoint (the sshd settings, the toggle account and
# the `ci-burst-remote` forced command from modules/nixos/myparcelle-ci-wsl.nix)
# on a VM and proves that a dev-01-style client gets an answer promptly.
# Only the listen address, the client key and the `ci-burst` verb itself are
# fixtures; the account is never linger-enabled, like on the guest.
{ pkgs, wslConfig }:
let
  inherit (pkgs) lib;
  toggle = wslConfig.users.users.wsl-ci-toggle;
  # The module pins the dev-01 key and source address; the test swaps in its own
  # key and keeps `restrict` and the command (the `from=` list is checked by the
  # windows check).
  # The key reads `restrict,from="<dev-01>",command="<command>" <key>`. Split, unlike
  # match, keeps the string context that puts the command in the VM's closure.
  toggleCommand = builtins.elemAt (lib.splitString "\"" (builtins.head toggle.openssh.authorizedKeys.keys)) 3;
  restrictions = ''restrict,command="${toggleCommand}"'';
  fixtureKeyFor =
    name:
    pkgs.runCommand "wsl-ci-${name}-fixture-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
      mkdir "$out"
      ssh-keygen -q -t ed25519 -N "" -C fixture -f "$out/id"
    '';
  fixtureKey = fixtureKeyFor "toggle";
  agentFixtureKey = fixtureKeyFor "agent";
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
      on|off|auto-on|idle-off) printf 'fixture ran %s as root\n' "$1" ;;
      # The button's request travels on standard input, through ssh and pkexec.
      button-on|button-off) IFS= read -r line; printf 'fixture ran %s as root with %s\n' "$1" "$line" ;;
      epoch) echo 'WSL burst epoch: 7' ;;
      status) echo 'WSL burst off: 0 active slots; operator hold=no; configured slots=3' ;;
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
      services.openssh = {
        enable = true;
        authorizedKeysFiles = lib.mkForce [ "/etc/ssh/authorized_keys.d/%u" ];
        settings = wslConfig.services.openssh.settings // {
          AllowUsers = [
            "wsl-ci-toggle"
            "alex"
          ];
        };
        # The windows check pins this block as the tail of the guest's sshd
        # configuration; the rest of its extraConfig is the guest's own addresses.
        extraConfig = ''
          Match User wsl-ci-toggle
            ForceCommand ${toggleCommand}
        '';
      };
      # The operator's account, admitted with the agent key. Its shell is dash
      # here only because the fixture's system shell init sleeps on purpose; the
      # test asks whether the toggle's forced command leaks onto this account.
      users.users.alex = {
        isNormalUser = true;
        inherit (toggle) shell;
        openssh.authorizedKeys.keys = [
          "restrict ${builtins.readFile "${agentFixtureKey}/id.pub"}"
        ];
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
    client.succeed("install -m 600 ${agentFixtureKey}/id /root/agent-id")
    wsl.succeed("test -x ${toggleCommand}")
    wsl.fail("test -L /run/current-system/sw/bin/ci-burst-remote")

    def toggle(verb, request=None):
        return client.execute(
            (f"printf '%s\\n' '{request}' | " if request else "")
            + "timeout ${toString seconds} ssh -F /dev/null -T -i /root/id -o IdentitiesOnly=yes -o BatchMode=yes "
            "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
            f"-o ServerAliveInterval=60 wsl-ci-toggle@wsl {verb} 2>&1"
        )

    status, out = toggle("status")
    print(wsl.execute("journalctl -b --no-pager -u sshd -t ci-burst-remote -t systemd-logind")[1])
    assert status == 0 and "WSL burst off" in out, (status, out)
    for verb in ("on", "off", "auto-on", "idle-off"):
        status, out = toggle(verb)
        assert status == 0 and f"fixture ran {verb} as root" in out, (status, out)
    status, out = toggle("epoch")
    assert status == 0 and "WSL burst epoch: 7" in out, (status, out)
    for verb in ("button-on", "button-off"):
        status, out = toggle(verb, "7 1796764710")
        assert status == 0 and f"fixture ran {verb} as root with 7 1796764710" in out, (status, out)
    # The cause: a logind session (and with it the user manager) for the
    # account. The 15 s bound alone could pass on a fast host.
    wsl.fail("grep -q pam_systemd /etc/pam.d/sshd")
    assert "wsl-ci-toggle" not in wsl.succeed("loginctl list-sessions --no-legend"), "toggle got a logind session"
    assert wsl.succeed("getent passwd wsl-ci-toggle").strip().endswith("/bin/dash")
    assert "request: status" in wsl.succeed("journalctl -b --no-pager -t ci-burst-remote")

    # Still a forced command: anything else is refused, with no shell.
    for verb in ("", "id", "status extra", "button-on 7 1796764710", "apply-drain"):
        status, out = toggle(verb)
        assert status == 64 and "Only on, off, status, auto-on, idle-off, epoch, button-on and button-off" in out, (status, out)
    # The agent key opens the operator's own account, with the command it asks
    # for and not the toggle's forced one; the toggle key still cannot do that.
    status, out = client.execute(
        "timeout ${toString seconds} ssh -F /dev/null -T -i /root/agent-id -o IdentitiesOnly=yes -o BatchMode=yes "
        "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null alex@wsl 'id -un' 2>&1"
    )
    assert status == 0 and out.strip().splitlines()[-1] == "alex", (status, out)
    status, out = client.execute(
        "timeout ${toString seconds} ssh -F /dev/null -T -i /root/id -o IdentitiesOnly=yes -o BatchMode=yes "
        "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null alex@wsl 'id -un' 2>&1"
    )
    assert status != 0 and "Permission denied" in out, (status, out)
  '';
}
