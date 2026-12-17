# Two fake CI hosts (one VM holding two addresses, each key used from its own) reach
# dev-01's real registrar (modules/nixos/github-registrar-broker.nix: its service,
# sockets, accounts, forced commands and sshd rules) on a VM, against a fake GitHub
# (./github-registrar-broker-fake.py), and cannot touch each other's runners: each
# lists, finds, deletes and drains its own names only, the other's runner IDs are
# answered 404 and left in place, a foreign name is refused by the forced command, each
# key works from its own address alone, and neither account reaches the other's socket
# (nor does root, whom the broker refuses by UID). Only the addresses, the keys, the
# App key and GitHub's URL are fixtures.
{ lib, pkgs }:
let
  fixtureKeyFor =
    name:
    pkgs.runCommand "github-registrar-${name}-fixture-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
      mkdir "$out"
      ssh-keygen -q -t ed25519 -N "" -C fixture -f "$out/id"
    '';
  keys = lib.genAttrs [ "ci-01" "ci-02" ] fixtureKeyFor;
  publicKeyOf = name: lib.removeSuffix "\n" (builtins.readFile "${keys.${name}}/id.pub");
  appKey =
    pkgs.runCommand "github-registrar-fixture-app-key" { nativeBuildInputs = [ pkgs.openssl ]; }
      ''
        mkdir "$out"
        openssl genrsa -out "$out/key.pem" 2048
        openssl rsa -in "$out/key.pem" -pubout -out "$out/public.pem"
      '';
  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
  # The test network gives the `ci` VM its first address; its second is ten above it, and both are the
  # fake CI hosts' (a key is tried from its own address and from the other's).
  addressesOf =
    nodes:
    let
      parts = lib.splitString "." nodes.ci.networking.primaryIPAddress;
      second = lib.concatStringsSep "." (
        lib.init parts ++ [ (toString (lib.toInt (lib.last parts) + 10)) ]
      );
    in
    {
      ci-01 = {
        ipv4 = nodes.ci.networking.primaryIPAddress;
        ipv6 = "fd00:1::11";
      };
      ci-02 = {
        ipv4 = second;
        ipv6 = "fd00:1::12";
      };
    };
  client =
    { nodes, ... }:
    {
      imports = [ quiet ];
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1 = {
        ipv4.addresses = [
          {
            address = (addressesOf nodes).ci-02.ipv4;
            prefixLength = 24;
          }
        ];
        ipv6.addresses = lib.mapAttrsToList (_: address: {
          address = address.ipv6;
          prefixLength = 64;
        }) (addressesOf nodes);
      };
      environment.systemPackages = [ pkgs.openssh ];
    };
  seconds = 120;
  # Software emulation (no KVM on a CI builder) renders every kernel message on a framebuffer console: boot
  # on the serial line alone, quietly.
  quiet = {
    virtualisation.qemu.consoles = lib.mkForce [ "ttyS0" ];
    boot.consoleLogLevel = lib.mkForce 3;
  };
in
pkgs.testers.runNixOSTest (
  { nodes, ... }:
  {
    name = "github-registrar-broker";
    requiredFeatures.kvm = false;
    nodes = {
      ci = client;
      dev =
        { nodes, ... }:
        {
          imports = [
            quiet
            ../../modules/nixos/github-registrar-broker.nix
          ];
          virtualisation.vlans = [ 1 ];
          atyrode.githubRegistrarBroker = {
            appKeyFile = "/etc/registrar-fixture/key.pem";
            clientId = "4711";
            api = "http://127.0.0.1:8080";
            hosts = lib.mapAttrs (name: address: address // { publicKey = publicKeyOf name; }) (
              addressesOf nodes
            );
          };
          # As the toggle check does (wsl-ci-toggle-ssh.nix): a forced-command account needs no logind session, and
          # starting one for it under software emulation takes longer than a request.
          security.pam.services.sshd.startSession = lib.mkForce false;
          services.openssh = {
            enable = true;
            settings = {
              PasswordAuthentication = false;
              KbdInteractiveAuthentication = false;
            };
          };
          environment.etc."registrar-fixture/key.pem" = {
            source = "${appKey}/key.pem";
            user = "gh-registrar";
            group = "gh-registrar";
            mode = "0400";
          };
          systemd.services.fake-github = {
            wantedBy = [ "multi-user.target" ];
            before = [ "github-registrar-broker.service" ];
            serviceConfig.ExecStart = "${python}/bin/python3 ${./github-registrar-broker-fake.py} 8080 ${appKey}/public.pem";
          };
          environment.systemPackages = [ pkgs.curl ];
        };
    };
    testScript =
      let
        labelsOf =
          name: slot: builtins.toJSON nodes.dev.atyrode.githubRegistrarBroker.hosts.${name}.slots.${slot};
        releaseFirst = builtins.toJSON nodes.dev.atyrode.githubRegistrarBroker.hosts.ci-01.releaseFirst.labels;
      in
      ''
        import json
        import shlex

        refusal = "Only mint NAME, find NAME, list, delete ID and drain ID are available on this SSH endpoint."
        epoch = 1797521133
        options = (
            "-F /dev/null -T -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no "
            "-o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
        )

        sources = {"ci-01": "${(addressesOf nodes).ci-01.ipv4}", "ci-02": "${(addressesOf nodes).ci-02.ipv4}"}

        def registrar(source, key, account, verb):
            """`verb` over SSH to `account`, with the key of host `key`, from the address of host `source`."""
            return ci.execute(
                f"timeout ${toString seconds} ssh {options} -4 -b {sources[source]} -i /root/key-{key} {account}@dev {shlex.quote(verb)} 2>&1"
            )

        def fake():
            return json.loads(dev.succeed("curl -s http://127.0.0.1:8080/_fake/state"))

        def runners():
            return {entry["id"]: entry for entry in fake()["runners"]}

        start_all()
        dev.wait_for_unit("fake-github.service")
        dev.wait_for_unit("sshd.service")
        for host in ("ci-01", "ci-02"):
            dev.wait_for_unit(f"github-registrar-broker-{host}.socket")
        dev.wait_for_open_port(8080)
        ci.succeed("install -m 600 ${keys.ci-01}/id /root/key-ci-01")
        ci.succeed("install -m 600 ${keys.ci-02}/id /root/key-ci-02")

        # Each host mints one runner of its own.
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", f"mint ci-01-2-{epoch}")
        assert status == 0, (status, out)
        assert out.lstrip().startswith("{"), repr(out)
        first = json.loads(out)
        assert set(first) == {"runner", "encoded_jit_config"} and set(first["runner"]) == {"id"}, out
        status, out = registrar("ci-02", "ci-02", "ci-reg-ci-02", f"mint ci-02-3-{epoch + 1}")
        assert status == 0, (status, out)
        assert out.lstrip().startswith("{"), repr(out)
        second = json.loads(out)
        one, two = first["runner"]["id"], second["runner"]["id"]
        assert one != two

        # The labels are the broker's own for the slot, from the host's slot lists; a release-first name takes the other set.
        names = {entry["name"]: [label["name"] for label in entry["labels"]] for entry in runners().values()}
        assert names[f"ci-01-2-{epoch}"] == json.loads('${labelsOf "ci-01" "2"}'), names
        assert names[f"ci-02-3-{epoch + 1}"] == json.loads('${labelsOf "ci-02" "3"}'), names
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", f"mint ci-01-1-rf-{epoch + 2}")
        assert status == 0, (status, out)
        names = {entry["name"]: [label["name"] for label in entry["labels"]] for entry in runners().values()}
        assert names[f"ci-01-1-rf-{epoch + 2}"] == json.loads('${releaseFirst}'), names

        # A name that is not the caller's own never reaches the broker: the forced command refuses it, and everything else.
        for host, account, verbs in (
            ("ci-01", "ci-reg-ci-01", (
                f"mint ci-02-1-{epoch}", f"find ci-02-1-{epoch}", f"mint ci-02-1-rf-{epoch}", "id", "list extra", "delete",
                "delete 0", "delete 1 2", "drain abc", "", "sh -c id", f"mint ci-02-1-{epoch};id")),
            ("ci-02", "ci-reg-ci-02", (f"mint ci-01-1-{epoch}", f"find ci-01-1-{epoch}", f"mint ci-01-1-rf-{epoch}")),
        ):
            for verb in verbs:
                status, out = registrar(host, host, account, verb)
                assert status == 64 and refusal in out, (account, verb, status, out)
        before = runners()

        # list and find see this host's runners alone.
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", "list")
        assert status == 0 and {entry["name"] for entry in json.loads(out)["runners"]} == {f"ci-01-2-{epoch}", f"ci-01-1-rf-{epoch + 2}"}, out
        status, out = registrar("ci-02", "ci-02", "ci-reg-ci-02", "list")
        assert status == 0 and {entry["name"] for entry in json.loads(out)["runners"]} == {f"ci-02-3-{epoch + 1}"}, out
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", f"find ci-01-2-{epoch}")
        assert status == 0 and [entry["id"] for entry in json.loads(out)["runners"]] == [one], out

        # Neither can delete or drain the other's runner: 404, and the runner is left untouched.
        for host, account, foreign in (("ci-01", "ci-reg-ci-01", two), ("ci-02", "ci-reg-ci-02", one)):
            for verb in ("delete", "drain"):
                status, out = registrar(host, host, account, f"{verb} {foreign}")
                assert status == 0 and out.strip() == "404", (account, verb, status, out)
        assert runners() == before, (before, runners())

        # Each can drain, then delete, its own.
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", f"drain {one}")
        assert status == 0 and out.strip() == "200", (status, out)
        assert [label["name"] for label in runners()[one]["labels"]] == ["wsl-ci-draining"], runners()[one]
        status, out = registrar("ci-01", "ci-01", "ci-reg-ci-01", f"delete {one}")
        assert status == 0 and out.strip() == "204", (status, out)
        assert one not in runners() and two in runners()
        status, out = registrar("ci-02", "ci-02", "ci-reg-ci-02", f"delete {two}")
        assert status == 0 and out.strip() == "204", (status, out)
        assert two not in runners()

        # A key opens its own account from its own host's address alone: the account's `from=` and AllowUsers refuse
        # it from the other's, and neither key opens the other's account.
        for source, key, account in (("ci-02", "ci-01", "ci-reg-ci-01"), ("ci-01", "ci-02", "ci-reg-ci-02"),
                                     ("ci-01", "ci-01", "ci-reg-ci-02"), ("ci-02", "ci-02", "ci-reg-ci-01")):
            status, out = registrar(source, key, account, "list")
            assert status != 0 and "Permission denied" in out, (source, key, account, status, out)

        # On the machine itself: an account reaches its own socket and not the other's; root, who reaches both, is
        # refused by the broker (its UID is no account's).
        socket = "/run/github-registrar-broker/registrar-{}.sock"
        curl = "curl -s -o /dev/null -w '%{{http_code}}' --unix-socket " + socket + " -H 'Host: github-agent-broker' http://broker/runners"
        assert dev.succeed("runuser -u ci-reg-ci-01 -- " + curl.format("ci-01")).strip() == "200"
        dev.fail("runuser -u ci-reg-ci-01 -- " + curl.format("ci-02"))
        dev.fail("runuser -u ci-reg-ci-02 -- " + curl.format("ci-01"))
        assert dev.succeed(curl.format("ci-01")).strip() == "403"
        assert dev.succeed(curl.format("ci-02")).strip() == "403"
        for mode in dev.succeed("stat -c '%a %U' " + socket.format("ci-01") + " " + socket.format("ci-02")).splitlines():
            assert mode in ("600 ci-reg-ci-01", "600 ci-reg-ci-02"), mode

        # The broker never logged a JIT configuration, a token or a key.
        journal = dev.succeed("journalctl -b --no-pager -u github-registrar-broker.service")
        assert f"registrar-ci-01: registered ci-01-2-{epoch} as runner {one}" in journal, journal
        for secret in ("SklUQ09ORklH", "ghs_", "BEGIN", "Bearer"):
            assert secret not in journal, secret
      '';
  }
)
