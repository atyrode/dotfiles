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
    from urllib.parse import quote, urlsplit

    DEV, AUTH, PREVIEW = "https://myparcelle.tyrode.dev", "https://auth.myparcelle.tyrode.dev", "https://pr-7.preview.myparcelle.tyrode.dev"
    PAGE = "-H 'Accept: text/html'"
    PASS = "k" * 43


    def curl(arguments, source="stranger"):
        inside = "ip netns exec myparcelle-preview " if source == "stranger" else ""
        out = machine.succeed(f"{inside}curl -q -sk -m 20 --resolve '*:443:${address.ipv4}' -o /tmp/body -w '%{{http_code}} %{{redirect_url}}' {arguments}")
        status, _, location = out.partition(" ")
        return int(status), location.strip()


    GOOGLE = "https://accounts.google.com/o/oauth2/"


    def walk(jar, url, person=None):
        """Follows redirects as the browser holding `jar` would. At Google, `person` picks an account; without
        one the browser stays there. Returns the last status, where it ended, and every address on the way."""
        trail = []
        while len(trail) < 14:
            trail.append(url)
            if url.startswith(GOOGLE) and not person:
                return 302, url, trail
            who = f"-H 'X-Test-Person: {person}'" if url.startswith(GOOGLE) else ""
            status, location = curl(f"{PAGE} {who} -b {jar} -c {jar} '{url}'")
            if status != 302:
                return status, url, trail
            url = location
        raise AssertionError(f"sent round in circles: {trail}")


    def found(pattern, text):
        match = re.search(pattern, text)
        assert match, (pattern, text)
        return match[1]


    def visits(trail):
        return len([url for url in trail if url.startswith(GOOGLE)])


    def sign_in(person, url):
        return walk(f"/tmp/{person}", url, person)[:2]


    # What a stranger must never read, in any form.
    TELLING = r"parcelle|équipe|equipe|team|\bdev(?!ice)|développ|alex|réserv|reserv|proxy|caddy|keycloak|preview|aperçu|gate|signature"


    def heard(address, arguments=""):
        """All a stranger receives, headers included, without the address asked for and what changes each time."""
        # The preview network, the stranger here, reaches port 443 only; on port 80 everyone gets the same answer.
        stranger = "ip netns exec myparcelle-preview " if address.startswith("https:") else ""
        said = machine.succeed(f"{stranger}curl -q -sk -m 20 --connect-to '::${address.ipv4}:' -D - {arguments} '{address}'")
        said = said.replace("\r", "")
        said = re.sub(r"(?im)^(date|content-length):.*$", "", said)
        said = re.sub(r"[a-z0-9.-]*myparcelle\.tyrode\.dev", "ADDRESS", said).replace("ADDRESS" + quote(urlsplit(address).path, safe=""), "ADDRESS")
        said = re.sub(rf"ADDRESS{re.escape(urlsplit(address).path)}(?=\n)", "ADDRESS", said)
        said = re.sub(r"(state|code_challenge)=[^&\"\s]*|_[\w-]+_csrf=[^;]*", "", said)
        assert not re.search(TELLING, said, re.I), said
        return said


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
    # The previews' certificate: here the self-signed one NixOS puts in place until the real one arrives.
    machine.succeed("cat /var/lib/acme/preview.myparcelle.tyrode.dev/{chain,fullchain}.pem >>${ca}")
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
        assert curl(f"{PAGE} {AUTH}/admin/")[0] == 302 and curl(f"{AUTH}/admin/")[0] == 401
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

    tabs = [DEV + "/admin/users?filter=a%20b&c=%26", DEV + "/", PREVIEW + "/plan?a=1&b=2", AUTH + "/realms/myparcelle/account/"]

    with subtest("tabs reopened together, each left at Google for the night"):
        waiting = [walk("/tmp/tabs", tab)[1] for tab in tabs]
        kept = machine.succeed("cat /tmp/tabs")
        assert kept.count("_csrf") == len(tabs)
        assert min(int(line.split()[4]) for line in kept.splitlines() if "_csrf" in line) > int(machine.succeed("date +%s")) + 20 * 3600
        for tab, google in zip(tabs, waiting):
            status, end, trail = walk("/tmp/tabs", google, "ana@example.test")
            assert (status, end, visits(trail)) == (200, tab, 1), trail

    with subtest("tabs left at Google for days: one starts again, the others are signed in by then"):
        machine.succeed("rm /tmp/tabs")
        waiting = [walk("/tmp/tabs", tab)[1] for tab in tabs]
        machine.succeed("sed -i /_csrf/d /tmp/tabs")
        for number, (tab, google) in enumerate(zip(tabs, waiting)):
            status, end, trail = walk("/tmp/tabs", google, "ana@example.test")
            assert (status, end, visits(trail)) == (200, tab, 2 if number == 0 else 1), trail

    with subtest("an address of the sign-in itself, refreshed or opened again"):
        google = walk("/tmp/again", tabs[0])[1]
        status, end, trail = walk("/tmp/again", google, "ana@example.test")
        callback = next(url for url in trail if "/oauth2/callback" in url)
        assert walk("/tmp/again", callback)[:2] == (200, tabs[0])
        machine.succeed("rm /tmp/again")
        status, end, trail = walk("/tmp/again", callback, "ana@example.test")
        assert (status, end, visits(trail)) == (200, tabs[0], 1), trail
        assert walk("/tmp/none", DEV + "/oauth2/callback")[1].startswith(GOOGLE)

    with subtest("a browser that keeps no cookie is stopped, not sent round"):
        status, end, trail = walk("/dev/null", tabs[0], "ana@example.test")
        body = machine.succeed("cat /tmp/body")
        assert status == 403 and visits(trail) == 2 and "Connexion interrompue" in body and "Accès refusé" not in body, (trail, body)
        assert not re.search(TELLING, body.replace("myparcelle.tyrode.dev", ""), re.I), body

    with subtest("someone who gives up at Google is not sent back there"):
        state = found(r"state=([^&]+)", walk("/tmp/none", tabs[0])[1])
        status, end, trail = walk("/tmp/none", f"{DEV}/oauth2/callback?error=access_denied&state={state}")
        assert status == 403 and len(trail) == 1 and "Connexion interrompue" in machine.succeed("cat /tmp/body")

    with subtest("nobody is sent anywhere else"):
        for elsewhere in ("https://evil.example/", "https://myparcelle.tyrode.dev.evil.example/", "https://evil.example/myparcelle.tyrode.dev/", "//evil.example",
                          "https://myparcelle.tyrode.dev@evil.example/", "https://x.preview.myparcelle.tyrode.dev/", "javascript:alert(1)"):
            escaped = quote(elsewhere, safe="")
            for jar in ("/tmp/tabs", "/tmp/none"):
                for start in (f"again?to={escaped}", f"again?{elsewhere}", f"callback?state=x%3A{quote(escaped, safe="")}&rd={escaped}", f"start?rd={escaped}"):
                    end = walk(jar, f"{DEV}/oauth2/{start}")[2]
                    assert all(url.startswith((DEV + "/", GOOGLE)) for url in end), (jar, start, end)

    with subtest("a stranger reads nothing, and the same everywhere"):
        absent = "https://pr-99999.preview.myparcelle.tyrode.dev"
        everywhere = [DEV + "/", AUTH + "/", PREVIEW + "/", absent + "/", DEV + "/storybook/", AUTH + "/admin/", AUTH + "/realms/myparcelle/account/", DEV + "/robots.txt",
                      DEV + "/favicon.ico", DEV + "/_hooks/github", DEV + "/oauth2/sign_in", DEV + "/oauth2/userinfo", DEV + "/oauth2/static/css/bulma.min.css"]
        machine.succeed("head -c 1500000 /dev/zero >/tmp/large")
        for request in (PAGE, "", "-d x", "-d x -H 'X-Test-Down: 1'", "-H 'Expect:' --data-binary @/tmp/large", "-I", "-X OPTIONS -H 'Origin: https://a.example'"):
            answers = {heard(address, request) for address in everywhere}
            assert len(answers) == 1, (request, answers)
        plain = {heard(address.replace("https://", "http://"), PAGE) for address in everywhere}
        assert len(plain) == 1 and "308" in next(iter(plain)), plain
        for address in ("start", "start?rd=%2F%2Fevil.example", "callback", "callback?state=x&code=y", "again"):
            heard(f"{DEV}/oauth2/{address}", PAGE)
        assert "bad signature" in machine.succeed("curl -sk --resolve '*:443:${address.ipv4}' -d x https://myparcelle.tyrode.dev/_hooks/github")

    with subtest("a pass opens the gate until it is withdrawn, and others cannot list it"):
        machine.succeed(f"su - receiver -c 'touch /run/dev-gate-passes/{PASS}'")
        assert curl(f"-b __Secure-dev_gate_pass={PASS} {DEV}/")[0] == 200
        machine.fail("su -s /bin/sh nobody -c 'ls /run/dev-gate-passes'")

    with subtest("the application learns nothing"):
        session = "; ".join(f"{line.split()[5]}={line.split()[6]}" for line in machine.succeed("cat /tmp/ana@example.test").splitlines() if "__Secure-" in line)
        assert "__Secure-id=" in session, session
        for cookies, kept in ((f"{session}; __Host-app=keep; a=1", "__Host-app=keep; a=1"), (f"a=1; {session}; __Host-app=keep", "a=1; __Host-app=keep"),
                              (f"a=1; {session}", "a=1"), (session, ""), (f"__Secure-dev_gate_pass={PASS}; a=1", "a=1"), (f"a=1; __SECURE-DEV_GATE_PASS={PASS}", "a=1"),
                              (f"__Secure-dev_gate=former; {session}; a=1", "a=1")):
            assert curl(f"-H 'Cookie: {cookies}' {DEV}/")[0] == 200, cookies
            got = {name.lower(): value for name, value in seen()[-1]["headers"]}
            assert got.get("cookie", "") == kept, (got["cookie"], kept)
            assert not [name for name in got if re.search("auth|email|user$|token|groups", name)], got
        everything = machine.succeed("cat /tmp/seen")
        for private in ("google-token-fixture", PASS, "__Secure-"):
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

    with subtest("dev's mailbox opens for an administrator past the gate, and for nobody else"):
        addresses = ["/admin/courrier", "/admin/courrier/", "/admin/courrier/api/v1/messages", "/%61dmin/courrier/", "/admin/%63ourrier/view/latest.html", "/admin//courrier/",
                     "/x/../admin/courrier/", "/ADMIN/courrier/", "/admin/courrier/%2e%2e/courrier/", "/admin/courrier/?returnTo=/"]
        requests = [PAGE, "", "-X DELETE", "-d x", "-H 'X-Forwarded-Uri: /'", "-H 'Authorization: Bearer role=admin'",
                    "--http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket'"]


        def mailbox(who):
            before = len(seen())
            answers = {}
            for address in addresses:
                for request in requests:
                    answers[address, request] = curl(f"--path-as-is {request} {who} '{DEV}{address}'")[0]
            return answers, [entry for entry in seen()[before:] if entry["port"] == 8026]


        past = "-b '" + "; ".join(f"{line.split()[5]}={line.split()[6]}" for line in machine.succeed("cat /tmp/bo@example.test").splitlines() if "__Secure-" in line)
        # Addresses that only look like it are the application's, never the mailbox's.
        for address in ("/admin/courriers", "/admin", "/admin/courrier.html"):
            before = len(seen())
            curl(f"--path-as-is {past}; role=admin' '{DEV}{address}'")
            assert all(entry["port"] != 8026 for entry in seen()[before:]), address
        for who in ("", "-b role=admin", f"{past}'", f"{past}; role=user'"):
            answers, reached = mailbox(who)
            assert reached == [] and 200 not in answers.values(), (who[-12:], reached, answers)
        answers, reached = mailbox(f"{past}; role=admin'")
        assert len(reached) == len(answers) and set(answers.values()) == {200}, {key: value for key, value in answers.items() if value != 200}
        for entry in reached:
            names = {name.lower() for name, _ in entry["headers"]}
            assert not names & {"cookie", "authorization"}, entry
        assert "no-store" in machine.succeed(f"ip netns exec myparcelle-preview curl -q -sk --resolve '*:443:${address.ipv4}' -D - -o /dev/null {past}; role=admin' {DEV}/admin/courrier/")
        # Another site, a preview included, has its own address: nothing there leads to the mailbox.
        for site in (AUTH, PREVIEW):
            before = len(seen())
            curl(f"{past}; role=admin' {site}/admin/courrier/")
            assert all(entry["port"] != 8026 for entry in seen()[before:])
        guard = [entry for entry in seen() if entry["path"] == "/api/v1/auth/guard"]
        assert guard and not [entry for entry in guard if "upgrade" in {name.lower() for name, _ in entry["headers"]}]

    with subtest("someone Google knows but nobody admitted"):
        assert sign_in("eve@example.test", DEV + "/")[0] == 403
        body = machine.succeed("cat /tmp/body")
        assert body.count("Accès refusé") == 2 and "Utiliser un autre compte" in body and "eve" not in body, body
        assert not re.search(TELLING, body.replace("myparcelle.tyrode.dev", ""), re.I), body
        # Another account, from that very page, and on to the page first asked for.
        assert sign_in("eve@example.test", PREVIEW + "/plan?a=1&b=2")[0] == 403
        link = found(r'<a href="([^"]+)"', machine.succeed("cat /tmp/body"))
        status, end, trail = walk("/tmp/eve@example.test", DEV + link, "bo@example.test")
        assert (status, end, visits(trail)) == (200, PREVIEW + "/plan?a=1&b=2", 1), trail
        machine.succeed("rm /tmp/eve@example.test")
        assert sign_in("eve@example.test", DEV + "/")[0] == 403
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
        assert " 502" in heard(f"{DEV}/", PAGE)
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
