# End-to-end NixOS VM check for the CI host's localhost-only read-only Docker
# Hub pull-through mirror (../../modules/nixos/myparcelle-ci-registry-mirror.nix):
#   - docker-registry.service binds 127.0.0.1:5000 only and proxies an upstream
#     OCI registry in read-only mode;
#   - /run/myparcelle-ci-registry-mirror is 0750 root:myparcelle-ci and its
#     mirror.sock is 0660 root:myparcelle-ci (unreachable by other users,
#     non-writable directory for myparcelle-ci);
#   - from an isolated network namespace (`unshare --net`, zero TCP route to
#     host loopback), the shipped static `myparcelle-ci-registry-bridge` running
#     as `myparcelle-ci` pulls a manifest and blob through mirror.sock ->
#     systemd-socket-proxyd -> docker-registry -> upstream;
#   - stopping upstream still serves both manifest and blob from local cache;
#   - POST (upload), PUT (valid manifest) and DELETE through the bridge are all
#     rejected with HTTP 405;
#   - stopping docker-registry while a client connects through mirror.sock logs
#     over stderr without SIGSYS core-dumping systemd-socket-proxyd.
{
  lib,
  pkgs,
}:
let
  upstreamPort = 18500;
  upstreamConfig = pkgs.writeText "upstream-registry.json" (
    builtins.toJSON {
      version = "0.1";
      log.level = "warn";
      storage = {
        filesystem.rootdirectory = "/var/lib/upstream-registry";
        delete.enabled = true;
      };
      http = {
        addr = "127.0.0.1:${toString upstreamPort}";
        secret = "upstream-fixture";
      };
    }
  );
  seedScript = pkgs.writeText "seed-upstream.py" ''
    import hashlib, json, sys, urllib.request

    base = sys.argv[1]
    blob = b"myparcelle-ci-mirror-layer-fixture\n"
    blob_digest = "sha256:" + hashlib.sha256(blob).hexdigest()
    cfg = json.dumps({
        "architecture": "amd64",
        "os": "linux",
        "rootfs": {"type": "layers", "diff_ids": [blob_digest]},
    }).encode()
    cfg_digest = "sha256:" + hashlib.sha256(cfg).hexdigest()
    manifest = json.dumps({
        "schemaVersion": 2,
        "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
        "config": {
            "mediaType": "application/vnd.docker.container.image.v1+json",
            "size": len(cfg),
            "digest": cfg_digest,
        },
        "layers": [{
            "mediaType": "application/vnd.docker.image.rootfs.diff.tar",
            "size": len(blob),
            "digest": blob_digest,
        }],
    }).encode()

    def upload_blob(data, digest):
        resp = urllib.request.urlopen(urllib.request.Request(
            f"{base}/v2/library/fixture/blobs/uploads/", method="POST"
        ))
        loc = resp.headers["Location"]
        sep = "&" if "?" in loc else "?"
        urllib.request.urlopen(urllib.request.Request(
            f"{loc}{sep}digest={digest}",
            data=data,
            method="PUT",
            headers={"Content-Type": "application/octet-stream"},
        ))

    upload_blob(blob, blob_digest)
    upload_blob(cfg, cfg_digest)
    urllib.request.urlopen(urllib.request.Request(
        f"{base}/v2/library/fixture/manifests/v1",
        data=manifest,
        method="PUT",
        headers={"Content-Type": "application/vnd.docker.distribution.manifest.v2+json"},
    ))
    print(json.dumps({"blob_digest": blob_digest, "manifest": manifest.decode(), "blob": blob.decode()}))
  '';
  clientScript = pkgs.writeText "mirror-client.py" ''
    import hashlib, json, sys, urllib.error, urllib.request

    mode, base, digest, expected_manifest, expected_blob = sys.argv[1:6]
    accept = {"Accept": "application/vnd.docker.distribution.manifest.v2+json"}

    if mode == "pull":
        m = urllib.request.urlopen(urllib.request.Request(
            f"{base}/v2/library/fixture/manifests/v1", headers=accept
        ), timeout=10).read().decode()
        b = urllib.request.urlopen(f"{base}/v2/library/fixture/blobs/{digest}", timeout=10).read().decode()
        assert m == expected_manifest, (m, expected_manifest)
        assert b == expected_blob, (b, expected_blob)
    elif mode == "writes-rejected":
        checks = [
            ("POST", "/v2/library/fixture/blobs/uploads/", None, {}),
            ("PUT", "/v2/library/fixture/manifests/evil", expected_manifest.encode(),
             {"Content-Type": "application/vnd.docker.distribution.manifest.v2+json"}),
            ("DELETE", f"/v2/library/fixture/blobs/{digest}", None, {}),
        ]
        for method, path, data, headers in checks:
            req = urllib.request.Request(f"{base}{path}", data=data, method=method, headers=headers)
            try:
                resp = urllib.request.urlopen(req, timeout=10)
                raise AssertionError(f"{method} {path} unexpectedly succeeded with {resp.status}")
            except urllib.error.HTTPError as exc:
                assert exc.code == 405, (method, path, exc.code, exc.read())
    else:
        raise SystemExit(f"unknown mode {mode}")
  '';
in
pkgs.testers.runNixOSTest (
  { nodes, ... }:
  let
    mirror = nodes.machine.myparcelle.ciHost.registryMirror;
    bridgeBin = "${mirror.bridge}/libexec/atyrode/myparcelle-ci-registry-bridge";
  in
  {
    name = "ci-host-registry-mirror";
    requiredFeatures.kvm = false;
    nodes.machine = {
      imports = [ ../../modules/nixos/myparcelle-ci-registry-mirror.nix ];
      virtualisation = {
        cores = 2;
        vlans = [ ];
        qemu.consoles = lib.mkForce [ "ttyS0" ];
      };
      boot.consoleLogLevel = lib.mkForce 3;
      networking.useDHCP = false;

      networking.firewall = {
        enable = true;
        allowedTCPPorts = lib.mkForce [ 22 ];
      };

      users = {
        groups.myparcelle-ci.gid = 940;
        users.myparcelle-ci = {
          uid = 940;
          group = "myparcelle-ci";
          isSystemUser = true;
        };
      };

      myparcelle.ciHost.registryMirror = {
        enable = true;
        remoteUrl = "http://127.0.0.1:${toString upstreamPort}";
      };

      systemd.services = {
        upstream-registry = {
          description = "Local fixture OCI upstream registry";
          wantedBy = [ "multi-user.target" ];
          before = [ "docker-registry.service" ];
          serviceConfig = {
            Environment = [ "OTEL_TRACES_EXPORTER=none" ];
            StateDirectory = "upstream-registry";
            ExecStart = "${lib.getExe pkgs.distribution} serve ${upstreamConfig}";
          };
        };
        docker-registry = {
          after = [ "upstream-registry.service" ];
          wants = [ "upstream-registry.service" ];
        };
      };

      environment.systemPackages = [
        pkgs.iproute2
        pkgs.python3
        pkgs.util-linux
      ];
    };

    testScript = ''
      import json, shlex

      sock_dir = "${mirror.socketDirectory}"
      sock = "${mirror.socketPath}"
      bridge = "${bridgeBin}"

      machine.start()
      machine.wait_for_unit("upstream-registry.service")
      machine.wait_for_open_port(${toString upstreamPort})
      machine.wait_for_unit("docker-registry.service")
      machine.wait_for_open_port(${toString mirror.port})
      machine.wait_for_unit("myparcelle-ci-registry-mirror.socket")

      # 1. Socket directory permissions & loopback-only listener.
      assert machine.succeed(f"stat -c '%a %U:%G' {sock_dir}").strip() == "750 root:myparcelle-ci"
      assert machine.succeed(f"stat -c '%a %U:%G' {sock}").strip() == "660 root:myparcelle-ci"
      listeners = machine.succeed("ss -H -ltn sport = :${toString mirror.port}").strip()
      assert listeners and all(line.split()[3].startswith("127.0.0.1:") for line in listeners.splitlines()), listeners

      # Non-CI accounts cannot traverse or connect; CI account cannot modify the directory.
      machine.fail(f"setpriv --reuid=nobody --regid=nogroup --clear-groups test -r {sock}")
      machine.fail(f"setpriv --reuid=myparcelle-ci --regid=myparcelle-ci --clear-groups touch {sock_dir}/evil")
      machine.fail(f"setpriv --reuid=myparcelle-ci --regid=myparcelle-ci --clear-groups rm -f {sock}")

      # 2. Seed one OCI image into upstream.
      seed = json.loads(machine.succeed("python3 ${seedScript} http://127.0.0.1:${toString upstreamPort}"))
      digest = seed["blob_digest"]
      manifest = seed["manifest"]
      blob = seed["blob"]

      def run_isolated_bridge(mode):
          # Fresh network namespace with only its own loopback: no TCP route to host 127.0.0.1.
          cmd = (
              "ip link set lo up && "
              "setpriv --reuid=myparcelle-ci --regid=myparcelle-ci --clear-groups sh -c "
              + shlex.quote(
                  f"{bridge} 127.0.0.1:${toString mirror.port} {sock} & "
                  "pid=$!; trap 'kill $pid 2>/dev/null || true' EXIT; "
                  "for _ in $(seq 50); do "
                  "  python3 -c 'import socket; s=socket.create_connection((\"127.0.0.1\", ${toString mirror.port}), 1); s.close()' 2>/dev/null && break; "
                  "  sleep 0.1; "
                  "done; "
                  f"python3 ${clientScript} {shlex.quote(mode)} http://127.0.0.1:${toString mirror.port} "
                  f"{shlex.quote(digest)} {shlex.quote(manifest)} {shlex.quote(blob)}"
              )
          )
          machine.succeed("unshare --net bash -ec " + shlex.quote(cmd))

      # 3. Cold pull through isolated netns -> bridge -> Unix socket -> systemd-socket-proxyd -> docker-registry.
      run_isolated_bridge("pull")
      # 4. Read-only enforcement: POST, PUT and DELETE are rejected with 405.
      run_isolated_bridge("writes-rejected")

      # 5. Stop upstream: cached manifest and blob must still be served locally.
      machine.succeed("systemctl stop upstream-registry.service")
      run_isolated_bridge("pull")
      # OTEL_TRACES_EXPORTER=none must silence distribution v3's localhost:4318 trace export noise.
      machine.fail("journalctl -u docker-registry.service --no-pager | grep -q 'traces export'")

      # 6. Stop docker-registry and hit the socket: systemd-socket-proxyd must log
      #    connection failure cleanly without core-dumping.
      machine.succeed("systemctl stop docker-registry.service")
      machine.succeed(
          "setpriv --reuid=myparcelle-ci --regid=myparcelle-ci --clear-groups python3 -c "
          + shlex.quote(
              f"import socket; s = socket.socket(socket.AF_UNIX); s.settimeout(5); "
              f"s.connect({sock!r}); s.sendall(b'GET /v2/ HTTP/1.1\\r\\nHost: localhost\\r\\n\\r\\n'); "
              f"s.recv(16)"
          )
          + " || true"
      )
      machine.wait_until_succeeds(
          "journalctl -u myparcelle-ci-registry-mirror.service --no-pager | grep -q 'Failed to connect to remote host'",
          timeout=15,
      )
      assert machine.succeed("systemctl show -p Result --value myparcelle-ci-registry-mirror.service").strip() != "core-dump"
      assert machine.succeed("systemctl show -p ExecMainStatus --value myparcelle-ci-registry-mirror.service").strip() != "31"
    '';
  }
)
