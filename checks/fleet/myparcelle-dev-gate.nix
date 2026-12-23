# The sign-in in front of development, with the deployed Caddy sites, units,
# switches and preview network. Only what is outside the machine is a stand-in:
# Google, and the four upstreams.
{ pkgs }:
let
  address = import ./myparcelle-preview-address/address.nix;
  ca = "/etc/fixture-ca.pem";
in
pkgs.testers.runNixOSTest {
  name = "myparcelle-dev-gate";
  requiredFeatures.kvm = false;
  nodes.machine = { lib, ... }: {
    imports = [
      ../../modules/nixos/public-web-edge.nix
      ../../modules/nixos/caddy-on-demand-ask.nix
      ../../modules/nixos/myparcelle-dev.nix
      ../../modules/nixos/myparcelle-dev-gate.nix
      ../../modules/nixos/myparcelle-preview.nix
    ];
    _module.args = {
      machineDirectory = ./myparcelle-preview-address;
      host.username = "receiver";
    };
    atyrode.myparcellePreview.owner = "receiver";
    users.users.receiver.isNormalUser = true;
    services.resolved.enable = true;
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = address.ipv4;
        prefixLength = 32;
      }
    ];
    networking.hosts.${address.ipv4} = [
      "accounts.google.com"
      "oauth2.googleapis.com"
      "www.googleapis.com"
    ];
    services.caddy = {
      globalConfig = ''
        local_certs
        skip_install_trust
      '';
      virtualHosts =
        lib.genAttrs [ "accounts.google.com" "oauth2.googleapis.com" "www.googleapis.com" ]
          (_: {
            extraConfig = "reverse_proxy 127.0.0.1:5000";
          });
    };
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      pkgs.python3
    ];
    systemd.services = {
      fixture = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${./myparcelle-dev-gate-fixture.py}";
      };
      dev-gate.environment.SSL_CERT_FILE = ca;
      dev-gate-on.environment.CURL_CA_BUNDLE = ca;
      dev-gate-off.environment.CURL_CA_BUNDLE = ca;
    };
  };
  testScript = ''
    import json
    import re

    DEV, AUTH, PREVIEW = "https://myparcelle.tyrode.dev", "https://auth.myparcelle.tyrode.dev", "https://pr-7.preview.myparcelle.tyrode.dev"
    PAGE = "-H 'Accept: text/html'"
    PASS = "k" * 43


    def curl(arguments, source="stranger"):
        inside = "ip netns exec myparcelle-preview " if source == "stranger" else ""
        out = machine.succeed(f"{inside}curl -q -sk -m 20 --resolve '*:443:${address.ipv4}' -o /tmp/body -w '%{{http_code}} %{{redirect_url}}' {arguments}")
        status, _, location = out.partition(" ")
        return int(status), location.strip()


    def sign_in(person, url):
        """Follows the redirects as that person's browser would; its cookies stay in /tmp/PERSON."""
        for _ in range(8):
            who = f"-H 'X-Test-Person: {person}'" if url.startswith("https://accounts.google.com/") else ""
            status, location = curl(f"{PAGE} {who} -b /tmp/{person} -c /tmp/{person} '{url}'")
            if status != 302:
                return status, url
            url = location
        raise AssertionError(f"{person} is sent round in circles")


    def seen():
        return [json.loads(line) for line in machine.succeed("cat /tmp/seen").splitlines()]


    def people(*names, group="dev-gate"):
        lines = "".join(f"{name}\\n" for name in names)
        machine.succeed(f"printf '{lines}' >/var/lib/dev-gate/people.new && chown root:{group} /var/lib/dev-gate/people.new && chmod 640 /var/lib/dev-gate/people.new && mv -f /var/lib/dev-gate/people.new /var/lib/dev-gate/people")


    def settings(client="321535103600-fixture.apps.googleusercontent.com", password="GOCSPX-" + "fixture_" * 4):
        pre = "OAUTH2_PROXY_"
        machine.succeed(f"umask 077; printf '{pre}CLIENT_ID={client}\\n{pre}CLIENT_SECRET={password}\\n{pre}COOKIE_SECRET={'c' * 43}\\n' >/var/lib/dev-gate/client.env")


    def refused(reason, still="OFF"):
        since = machine.succeed("date +%s").strip()
        machine.fail("systemctl start dev-gate-on")
        journal = machine.succeed(f"journalctl -u dev-gate-on -o cat --since @{since}")
        assert reason in journal and f"Nothing was changed: the gate is still {still}" in journal, journal
        if still == "ON":
            machine.succeed("test -e /var/lib/dev-gate/on; systemctl is-active dev-gate")
            assert curl(f"{DEV}/")[0] == 401
            return
        machine.succeed("test ! -e /var/lib/dev-gate/on -a ! -e /run/dev-gate.starting")
        machine.fail("systemctl is-active dev-gate")
        assert curl(f"{PAGE} {DEV}/")[0] == 200


    machine.start()
    root = "/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt"
    machine.wait_for_unit("caddy.service")
    machine.wait_for_open_port(5000)
    machine.wait_until_succeeds(f"install -m 644 {root} ${ca}")
    machine.succeed("systemctl start myparcelle-preview-fence")

    with subtest("installed, it is off and changes nothing"):
        machine.fail("systemctl is-active dev-gate")
        machine.fail("systemctl is-failed dev-gate")
        for site in (DEV, AUTH + "/realms/myparcelle/account/", PREVIEW):
            assert curl(f"{PAGE} {site}")[0] == 200, site
        assert curl(f"{AUTH}/admin/")[0] == 404
        assert curl(f"{DEV}/oauth2/start")[0] == 200 and seen()[-1]["port"] == 4173

    with subtest("it refuses to switch on without working settings"):
        refused("client.env is missing")
        settings(password="GOCSPX-" + "wrong" * 5)
        refused("people is missing")
        # As the setup command leaves it when it runs before this module is installed.
        people("ana@example.test", "bo@example.test", group="root")
        refused("Google does not accept")
        settings()

    with subtest("one failing line switches it back off"):
        machine.succeed("touch /tmp/keycloak-down")
        machine.fail("systemctl start dev-gate-on")
        machine.succeed("test ! -e /var/lib/dev-gate/on; journalctl -u dev-gate-on -o cat | grep -c '^FAIL  previews, sign-in keys'")
        assert curl(f"{PAGE} {DEV}/")[0] == 200
        machine.succeed("rm /tmp/keycloak-down")

    with subtest("on"):
        machine.succeed("systemctl start dev-gate-on")
        print(machine.succeed("journalctl -u dev-gate-on -o cat | tail -30"))
        machine.succeed("test -e /var/lib/dev-gate/on; systemctl is-active dev-gate")

    with subtest("a refused second run leaves it on"):
        settings(password="GOCSPX-" + "wrong" * 5)
        refused("Google does not accept", still="ON")
        settings()

    with subtest("a stranger never reaches a site"):
        before = len(seen())
        for site in (DEV, AUTH + "/realms/myparcelle/account/", PREVIEW):
            status, location = curl(f"{PAGE} {site}")
            assert status == 302 and location.startswith(f"{DEV}/oauth2/start?rd="), (site, status, location)
        forged = "-H 'X-Forwarded-For: 127.0.0.1' -H 'X-Real-IP: 127.0.0.1' -H 'X-Forwarded-Email: ana@example.test'"
        for request in ("", "-d x", "-X OPTIONS", forged, "-b __Secure-dev_gate=x", "-b __Secure-dev_gate_pass=", "-b '__Secure-dev_gate_pass=*'", f"-b __Secure-dev_gate_pass={'x' * 43}",
                        "-H 'Connection: Upgrade' -H 'Upgrade: websocket' --http1.1"):
            assert curl(f"{request} {DEV}/api")[0] == 401, request
        assert curl(f"{DEV}/_hooks/github")[0] == 401
        assert curl(f"-d x {DEV}/_hooks/github/")[0] == 401
        assert curl(f"-d x {AUTH}/realms/myparcelle/login-actions/authenticate")[0] == 401
        assert len(seen()) == before, seen()[before:]

    with subtest("an admitted person signs in once, everywhere, and lands where they were going"):
        wanted = f"{PREVIEW}/plan?a=1&b=2"
        assert sign_in("ana@example.test", wanted) == (200, wanted)
        for site in (DEV + "/", AUTH + "/realms/myparcelle/account/"):
            assert curl(f"-b /tmp/ana@example.test {site}")[0] == 200, site
        assert sign_in("bo@example.test", DEV + "/") == (200, DEV + "/")
        # Google's own token lasts a second here: the gate's session does not depend on it.
        machine.succeed("sleep 2")
        assert curl(f"-b /tmp/ana@example.test {DEV}/")[0] == 200

    with subtest("a pass opens the gate until it is withdrawn, and others cannot list it"):
        machine.succeed(f"su - receiver -c 'touch /run/dev-gate-passes/{PASS}'")
        assert curl(f"-b __Secure-dev_gate_pass={PASS} {DEV}/")[0] == 200
        machine.fail("su -s /bin/sh nobody -c 'ls /run/dev-gate-passes'")

    with subtest("the application learns nothing"):
        session = "; ".join(f"{line.split()[5]}={line.split()[6]}" for line in machine.succeed("cat /tmp/ana@example.test").splitlines() if "dev_gate" in line)
        assert "__Secure-dev_gate=" in session, session
        for cookies, kept in ((f"{session}; __Host-app=keep; a=1", "__Host-app=keep; a=1"), (f"a=1; {session}; __Host-app=keep", "a=1; __Host-app=keep"),
                              (f"a=1; {session}", "a=1"), (session, ""), (f"__Secure-dev_gate_pass={PASS}; a=1", "a=1"), (f"a=1; __SECURE-DEV_GATE_PASS={PASS}", "a=1")):
            assert curl(f"-H 'Cookie: {cookies}' {DEV}/")[0] == 200, cookies
            got = {name.lower(): value for name, value in seen()[-1]["headers"]}
            assert got.get("cookie", "") == kept, (got["cookie"], kept)
            assert not [name for name in got if re.search("auth|email|user$|token|groups", name)], got
        everything = machine.succeed("cat /tmp/seen")
        for private in ("google-token-fixture", PASS, "__Secure-dev_gate"):
            assert private not in everything, private
        assert "example.test" not in everything
        # The sites' own logs: the stand-in for Google is behind this Caddy too, and is sent its token back.
        # Searched here, not with `| grep -q`: under pipefail its early exit fails the pipe, and hides a find.
        logs = machine.succeed("cat /var/log/caddy/*myparcelle*")
        assert '"REDACTED"' in logs
        journal = machine.succeed("journalctl --no-pager | grep -v printf")
        for private in (PASS, "google-token-fixture"):
            assert private not in logs and private not in journal, private

        machine.succeed(f"touch -d '116 minutes ago' /run/dev-gate-passes/{PASS}; systemctl start dev-gate-passes")
        assert curl(f"-b __Secure-dev_gate_pass={PASS} {DEV}/")[0] == 401

    with subtest("someone Google knows but nobody admitted"):
        assert sign_in("eve@example.test", DEV + "/")[0] == 403
        machine.succeed("grep -q 'demandez l’accès à Alex' /tmp/body; grep -q 'ask Alex for access' /tmp/body")
        assert curl(f"-b /tmp/eve@example.test {DEV}/")[0] == 401

    with subtest("a removed person is refused, the others stay"):
        people("bo@example.test")
        machine.wait_until_succeeds("ip netns exec myparcelle-preview curl -q -sk --resolve '*:443:${address.ipv4}' -b /tmp/ana@example.test -o /dev/null -w '%{http_code}' https://myparcelle.tyrode.dev/ | grep -x 401", timeout=10)
        assert curl(f"-b /tmp/bo@example.test {DEV}/")[0] == 200
        assert sign_in("ana@example.test", DEV + "/")[0] == 403

    with subtest("it survives restarts, and fails closed"):
        machine.succeed("systemctl restart caddy")
        machine.wait_until_succeeds("curl -sk -o /dev/null --resolve '*:443:${address.ipv4}' https://myparcelle.tyrode.dev/")
        assert curl(f"{DEV}/")[0] == 401
        machine.succeed("systemctl stop dev-gate")
        assert curl(f"-b /tmp/bo@example.test {DEV}/")[0] == 502
        assert curl(f"{DEV}/", "itself")[0] == 200
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("dev-gate.service")
        machine.wait_for_unit("caddy.service")
        machine.wait_for_open_port(4173)
        machine.succeed("systemctl start myparcelle-preview-fence")
        assert curl(f"{DEV}/")[0] == 401

    with subtest("off, in one command, even while it is being switched on"):
        machine.succeed("systemctl start dev-gate-off")
        assert curl(f"{PAGE} {DEV}/")[0] == 200
        machine.succeed("systemctl start --no-block dev-gate-on")
        machine.succeed("timeout 60 sh -c 'until test -e /run/dev-gate.starting; do sleep 0.05; done'")
        machine.succeed("systemctl start dev-gate-off")
        machine.succeed("test ! -e /var/lib/dev-gate/on -a ! -e /run/dev-gate.starting")
        machine.fail("systemctl is-active dev-gate")
        assert curl(f"{PAGE} {DEV}/")[0] == 200

    with subtest("the operator's settings command"):
        machine.succeed("rm -r /var/lib/dev-gate")
        print(machine.succeed("python3 ${./myparcelle-dev-gate-setup.py} ${address.ipv4} 2>&1"))
  '';
}
