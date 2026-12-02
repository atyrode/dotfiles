# Test-only. The TEST-NET address exists on win only while this fixture runs;
# WSL reaches it via its normal NAT uplink, without a UID or nft exception.
{
  pkgs,
  storeDir,
  logDir,
  fetchUid,
}:
let
  inherit (pkgs) lib;
  address = "192.0.2.42";
  privatePort = 5443;
  publicPort = 5444;
  backendPort = 5099;
  registry = "${address}:${toString privatePort}";
  publicRegistry = "${address}:${toString publicPort}";
  state = "/run/held-warm-fixture";
  shared = "/tmp/shared/held-warm-fixture";
  layouts = pkgs.runCommand "held-warm-registry-layouts" { } ''
    mkdir -p "$out"
    ${pkgs.python3}/bin/python3 ${./wsl-ci-rehearsal-held-images.py} "$out"
  '';
  # The Nix-controlled manifests, not a tag lookup on the network, supply the
  # pins. The guest receives only their digests; only win receives the blobs.
  digests = builtins.fromJSON (builtins.readFile "${layouts}/pins.json");
  pins = {
    serviceImages = [ "${publicRegistry}/fixture/public:v1@${digests.public}" ];
    warmImage = "${registry}/fixture/private@${digests.private}";
  };
  backendConfig = pkgs.writeText "held-warm-distribution.yml" ''
    version: 0.1
    log: { level: error }
    storage: { filesystem: { rootdirectory: ${state}/distribution } }
    http: { addr: "127.0.0.1:${toString backendPort}" }
  '';
  seedPolicy = pkgs.writeText "held-warm-oci-seed-policy.json" ''
    {"default":[{"type":"reject"}],"transports":{"oci":{
      "${layouts}/private":[{"type":"insecureAcceptAnything"}],
      "${layouts}/public":[{"type":"insecureAcceptAnything"}]
    }}}
  '';
  winTool = pkgs.writeShellApplication {
    name = "held-registry";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
      iproute2
      openssl
      skopeo
      systemd
    ];
    text = ''
      address=${address}
      private_port=${toString privatePort}
      public_port=${toString publicPort}
      backend=127.0.0.1:${toString backendPort}
      layouts=${layouts}
      seed_policy=${seedPolicy}
      state=${state}
      shared=${shared}
      ${builtins.readFile ./wsl-ci-rehearsal-held-journal.sh}
      ${builtins.readFile ./wsl-ci-rehearsal-held-win.sh}
    '';
  };
  wslTool = pkgs.writeShellApplication {
    name = "held-warm-fixture";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gnugrep
      jq
      nftables
      openssl
      python3
      systemd
      util-linux
    ];
    text = ''
      state=${state}
      shared=${shared}
      store=${storeDir}
      logs=${logDir}
      address=${address}
      private_port=${toString privatePort}
      fetch_uid=${toString fetchUid}
      registries=(${registry} ${publicRegistry})
      digests=(${digests.public} ${digests.private})
      verifier=${../../modules/nixos/myparcelle-ci-wsl-images.py}
      scanner=${./wsl-ci-rehearsal-scan.py}
      ${builtins.readFile ./wsl-ci-rehearsal-held-journal.sh}
      ${builtins.readFile ./wsl-ci-rehearsal-held-wsl.sh}
    '';
  };
in
{
  inherit address privatePort registry;
  winModule = {
    environment.systemPackages = [ winTool ];
    networking.firewall.interfaces.eth1.allowedTCPPorts = [
      privatePort
      publicPort
    ];
    systemd.services.held-warm-backend.serviceConfig.ExecStart =
      "${lib.getExe pkgs.distribution} serve ${backendConfig}";
    systemd.services.held-warm-registry.serviceConfig.ExecStart = lib.escapeShellArgs [
      "${pkgs.python3}/bin/python3"
      "${./wsl-ci-rehearsal-held-registry.py}"
      address
      (toString publicPort)
      (toString privatePort)
      (toString backendPort)
      state
      shared
    ];
  };
  wslModule = {
    environment.systemPackages = [ wslTool ];
    specialisation.held-warm.configuration = {
      _module.args.wslCiWarmPins = pins;
      clan.core.vars.generators.myparcelle-ci-ghcr-read.files.token.path = lib.mkForce "${state}/token";
    };
  };
}
