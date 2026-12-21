{
  age,
  age-plugin-se,
  agy,
  atyrode-preview,
  bubblewrap,
  callPackage,
  capabilities,
  claude-code,
  clever-tools,
  codex,
  coreutils,
  curl,
  diffutils,
  enableTestHooks ? false,
  findutils,
  # Published flake activated by `atyrode apply` without --repo. Must stay a
  # github: ref; the CLI derives the ls-remote URL from it.
  flakeRef ? "github:atyrode/dotfiles",
  revision ? "unknown",
  # The reviewed signer set doctor git judges a signing key against. A check
  # overrides it with a file naming a key it minted, the one way to reach the
  # authorized state without committing a fixture key to the fleet's own list.
  gitAllowedSigners ? ../../modules/home/git/allowed-signers,
  gawk,
  gitMinimal,
  glibc,
  gnugrep,
  gnused,
  homebrewCasks,
  hostname,
  hostRegistry,
  includeAgentRuntime ? true,
  includeClever ? true,
  jq,
  lib,
  makeWrapper,
  nh,
  nix,
  openssh,
  openssl,
  omp-configured,
  python3,
  runtimeShell,
  # Clan's registration directory the identity probes read: a machine or a
  # user is registered when its key.json is here. A check overrides it with
  # a fixture tree, the one way to reach the registered state without a real
  # recipient in the committed one.
  sopsDirectory ? ../../sops,
  # Only directory names and the presence of ciphertext are inspected; secret
  # contents never enter the diagnostic inventory.
  varsDirectory ? ../../vars,
  stdenvNoCC,
  # Checks can package an independent peer inventory without changing runtime validation.
  ternWorkspace ? import ../../fleet/tern-workspace.nix,
  tmux,
  util-linux,
  windowsPackages,
  writeShellApplication,
  zsh,
}:

let
  # The generated agent context asks Clever Cloud one question -- is there a
  # session here -- and a workstation rarely carries clever-tools itself. This
  # exposes one copy to the CLI so the probe has an answer on a machine that
  # has no clever of its own.
  cleverTool = writeShellApplication {
    name = "atyrode-clever";
    runtimeInputs = [ clever-tools ];
    text = ''
      exec clever "$@"
    '';
  };

  capabilityDescriptions = builtins.toFile "atyrode-capabilities.json" (builtins.toJSON capabilities);
  agentsPolicy = ../../modules/home/agents/AGENTS.md;
  homebrewCaskInventory = builtins.toFile "atyrode-homebrew-casks.json" (
    builtins.toJSON homebrewCasks
  );
  homebrewBrewfile = builtins.toFile "atyrode-Brewfile" (
    lib.concatStringsSep "\n" (
      [
        ''tap "homebrew/homebrew-core"''
        ''tap "homebrew/homebrew-cask"''
      ]
      ++ map (cask: ''cask "${cask}"'') homebrewCasks
    )
    + "\n"
  );
  registry = builtins.toFile "atyrode-host-registry.json" (builtins.toJSON hostRegistry);
  windowsPackageInventory = builtins.toFile "atyrode-windows-packages.json" (
    builtins.toJSON windowsPackages
  );
  # The fleet's Windows phase is available from its x86_64 WSL guest.
  buildsWindowsHelpers = stdenvNoCC.hostPlatform.system == "x86_64-linux";
  windowsHelpers = callPackage ./windows { };
  ternSettings = callPackage ../../modules/home/tern/package.nix { platform = "windows"; };
  ternTunnelManifest = builtins.toFile "atyrode-tern-tunnel.json" (
    builtins.toJSON {
      inherit (ternWorkspace)
        endpoint
        port
        serverAddress
        serverPublicKey
        ;
      inherit (ternWorkspace.peers.windows) address;
      expectedPublicKey = ternWorkspace.peers.windows.publicKey;
    }
  );
  # Fleet's public address is stated once, in the osquery flags; register-secrets
  # writes the enrollment secrets to the server the endpoints enroll with.
  fleetUrl = "https://${
    lib.head (
      lib.concatMap (
        flag:
        let
          m = builtins.match "--tls_hostname=(.*)" flag;
        in
        lib.optionals (m != null) m
      ) (import ../../fleet/osquery.nix { secretPath = "/unused"; })
    )
  }";
  authBrokerInventory = ../../fleet/auth-broker.json;
  systemPolicy = ../../fleet/system-boundary.json;
  provisioningPolicy = ../../fleet/provisioning.json;
  directories =
    path: lib.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir path));
  varRoots = [
    (varsDirectory + "/shared")
  ]
  ++ map (host: varsDirectory + "/per-machine/${host}") (
    directories (varsDirectory + "/per-machine")
  );
  clanVarNames = builtins.toFile "atyrode-clan-var-names.json" (
    builtins.toJSON (
      lib.unique (
        lib.concatMap (
          root:
          lib.concatMap (
            generator:
            map (file: "${generator}/${file}") (
              builtins.filter (file: builtins.pathExists (root + "/${generator}/${file}/secret")) (
                directories (root + "/${generator}")
              )
            )
          ) (directories root)
        ) varRoots
      )
    )
  );
  # The services whose disruption an unattended activation may never cause,
  # read by libexec/atyrode-disruption on every apply, rollback and fleet
  # deploy. Compiled in rather than read from the checkout so the policy a
  # closure is reviewed with is the policy that guards its activation.
  serviceProtection = ../../fleet/service-protection.json;
  tools = builtins.toFile "atyrode-tool-inventory.json" (
    builtins.toJSON (
      [
        {
          name = "Nix";
          command = "nix";
          capability = "base";
          version = lib.getVersion nix;
          versionOwner = "pinned nixpkgs/system installer";
          mutableState = "shared Nix store and user evaluation caches";
          launchModes = [
            "build"
            "develop"
            "shell"
          ];
        }
        {
          name = "nh";
          command = "nh";
          capability = "base";
          version = lib.getVersion nh;
          versionOwner = "pinned nixpkgs";
          mutableState = "none beyond Nix state";
          launchModes = [
            "home"
            "darwin"
            "os"
          ];
        }
        {
          name = "Antigravity CLI";
          command = "agy";
          capability = "agent-tools";
          version = lib.getVersion agy;
          versionOwner = "repository package derivation";
          mutableState = "~/.gemini/antigravity-cli";
          launchModes = [
            "interactive"
            "print"
            "acp"
          ];
        }
        {
          name = "Claude Code";
          command = "claude";
          capability = "agent-tools";
          version = lib.getVersion claude-code;
          versionOwner = "pinned nixpkgs";
          mutableState = "~/.claude and ~/.claude.json";
          launchModes = [
            "interactive"
            "print"
          ];
        }
        {
          name = "Codex";
          command = "codex";
          capability = "agent-tools";
          version = lib.getVersion codex;
          versionOwner = "repository package derivation";
          mutableState = "~/.codex";
          launchModes = [
            "interactive"
            "exec"
          ];
        }
      ]
      ++ lib.optionals includeAgentRuntime [
        {
          name = "OMP";
          command = "omp";
          capability = "agent-tools";
          version = lib.getVersion omp-configured;
          versionOwner = "repository package derivation";
          mutableState = "profile-scoped auth, sessions, MCP state, and caches";
          launchModes = [
            "normal"
            "generated"
            "untrusted"
            "acp"
          ];
        }
      ]
      ++ [
        {
          name = "tmux adapter";
          command = "tmux";
          capability = "agent-tools";
          version = lib.getVersion tmux;
          versionOwner = "pinned nixpkgs";
          mutableState = "tmux server sockets and sessions";
          launchModes = [
            "interactive"
          ];
        }
        {
          name = "bubblewrap isolation backend";
          command = "bwrap";
          capability = "agent-tools";
          platform = "linux";
          version = lib.getVersion bubblewrap;
          versionOwner = "pinned nixpkgs";
          mutableState = "none";
          launchModes = [ "OMP task isolation" ];
        }
        {
          name = "comma";
          command = ",";
          capability = "base";
          version = "nix-index-database input";
          versionOwner = "pinned flake input";
          mutableState = "shared Nix store";
          launchModes = [ "on-demand command" ];
        }
        {
          name = "nix-index";
          command = "nix-locate";
          capability = "base";
          version = "nix-index-database input";
          versionOwner = "pinned flake input";
          mutableState = "immutable packaged index";
          launchModes = [ "lookup" ];
        }
        {
          name = "Zsh";
          command = "zsh";
          capability = "base";
          version = lib.getVersion zsh;
          versionOwner = "pinned nixpkgs";
          mutableState = "history and completion cache";
          launchModes = [
            "interactive"
            "login"
          ];
        }
      ]
    )
  );
in
stdenvNoCC.mkDerivation {
  pname = "atyrode";
  version = "0.1.0";
  src = ./atyrode;
  libSrc = ./lib;
  runtimeSrc = ./runtime;
  disruptionSrc = ./disruption;
  inputsSrc = ./inputs;
  ovnfsProcsSrc = ./libexec/ovnfs-procs;
  wslPathSrc = ./wsl-path;
  nativeBuildInputs = [ makeWrapper ];
  stripExclude = lib.optionals buildsWindowsHelpers [
    "tern-tunnel.exe"
    "osquery-fleet.exe"
  ];

  dontUnpack = true;
  installPhase = ''
    ${lib.optionalString buildsWindowsHelpers ''
      for helper in tern-tunnel osquery-fleet; do
        install -D -m0555 "${windowsHelpers}/bin/$helper.exe" "$out/libexec/atyrode/windows/$helper.exe"
      done
    ''}
    install -D -m755 "$src" "$out/bin/atyrode"
    install -d -m755 "$out/libexec/atyrode/lib"
    install -m644 "$libSrc"/*.sh "$out/libexec/atyrode/lib/"
    touch "$out/libexec/atyrode/wsl-ci-activation-lease-v1"
    install -D -m755 "$runtimeSrc" "$out/libexec/atyrode-runtime"
    substituteInPlace "$out/libexec/atyrode-runtime" \
      --replace-fail '@shell@' '${runtimeShell}' \
      --replace-fail '@omp@' '${if includeAgentRuntime then lib.getExe omp-configured else ""}'
    install -D -m755 "$disruptionSrc" "$out/libexec/atyrode-disruption"
    substituteInPlace "$out/libexec/atyrode-disruption" \
      --replace-fail '@python3@' '${python3.interpreter}' \
      --replace-fail '@service_protection@' '${serviceProtection}'
    install -D -m755 "$inputsSrc" "$out/libexec/atyrode-inputs"
    substituteInPlace "$out/libexec/atyrode-inputs" \
      --replace-fail '@python3@' '${python3.interpreter}'
    install -D -m755 "$ovnfsProcsSrc" "$out/libexec/atyrode/ovnfs-procs"
    substituteInPlace "$out/libexec/atyrode/ovnfs-procs" \
      --replace-fail '@python3@' '${python3.interpreter}'
    install -D -m755 "$wslPathSrc" "$out/libexec/atyrode-wsl-path"
    substituteInPlace "$out/libexec/atyrode-wsl-path" \
      --replace-fail '@python3@' '${python3.interpreter}'
    ${lib.optionalString (buildsWindowsHelpers || enableTestHooks) ''
      install -D -m0444 '${ternTunnelManifest}' "$out/libexec/atyrode/windows/tern-tunnel.json"
    ''}
    install -D -m0444 ${./windows/wsl-ci-firewall.ps1} "$out/libexec/atyrode/windows/wsl-ci-firewall.ps1"
    install -D -m0444 ${./windows/wsl-config.ps1} "$out/libexec/atyrode/windows/wsl-config.ps1"
    substituteInPlace "$out/bin/atyrode" \
      --replace-fail '@agents_policy@' '${agentsPolicy}' \
      --replace-fail '@atyrode_preview_parser@' '${lib.getExe atyrode-preview}' \
      --replace-fail '@atyrode_disruption@' "$out/libexec/atyrode-disruption" \
      --replace-fail '@clever_tool@' '${if includeClever then lib.getExe cleverTool else ""}' \
      --replace-fail '@ovnfsProcs@' "$out/libexec/atyrode/ovnfs-procs" \
      --replace-fail '@atyrode_runtime@' "$out/libexec/atyrode-runtime" \
      --replace-fail '@capabilities@' '${capabilityDescriptions}' \
      --replace-fail '@flakeRef@' '${flakeRef}' \
      --replace-fail '@git_allowed_signers@' '${gitAllowedSigners}' \
      --replace-fail '@homebrew_brewfile@' '${homebrewBrewfile}' \
      --replace-fail '@homebrew_casks@' '${homebrewCaskInventory}' \
      --replace-fail '@shell@' '${runtimeShell}' \
      --replace-fail '@registry@' '${registry}' \
      --replace-fail '@revision@' '${revision}' \
      --replace-fail '@sops_directory@' '${sopsDirectory}' \
      --replace-fail '@clan_var_names@' '${clanVarNames}' \
      --replace-fail '@auth_broker_inventory@' '${authBrokerInventory}' \
      --replace-fail '@fleet_url@' '${fleetUrl}' \
      --replace-fail '@system_policy@' '${systemPolicy}' \
      --replace-fail '@provisioning_policy@' '${provisioningPolicy}' \
      --replace-fail '@lib_dir@' "$out/libexec/atyrode/lib" \
      --replace-fail '@test_hooks@' '${if enableTestHooks then "1" else "0"}' \
      --replace-fail '@tools@' '${tools}' \
      --replace-fail '@windows_packages@' '${windowsPackageInventory}' \
      --replace-fail '@windows_osquery_exe@' "$out/libexec/atyrode/windows/osquery-fleet.exe" \
      --replace-fail '@windows_tern_settings_exe@' '${
        lib.optionalString (
          buildsWindowsHelpers || enableTestHooks
        ) "${ternSettings}/libexec/atyrode/tern-settings-windows"
      }' \
      --replace-fail '@windows_canary_port@' '${toString (import ../../fleet/machines/wsl/address.nix).attestationPort}' \
      --replace-fail '@windows_firewall_script@' "$out/libexec/atyrode/windows/wsl-ci-firewall.ps1" \
      --replace-fail '@windows_wslconfig_script@' "$out/libexec/atyrode/windows/wsl-config.ps1" \
      --replace-fail '@windows_networking_mode@' '${(import ../../fleet/machines/wsl/address.nix).networkingMode}' \
      --replace-fail '@windows_tunnel_exe@' "$out/libexec/atyrode/windows/tern-tunnel.exe"
    wrapProgram "$out/bin/atyrode" \
      --run 'export ATYRODE_ORIG_PATH="''${ATYRODE_ORIG_PATH:-$PATH}"' \
      --prefix PATH : ${
        lib.makeBinPath (
          [
            coreutils
            age
            curl
            diffutils
            findutils
            gawk
            gitMinimal
            gnugrep
            gnused
            hostname
            jq
            nh
            nix
            openssh
            openssl
          ]
          # The operator ceremony runs only where the Secure Enclave is, and
          # the plugin's Linux closure is a Swift runtime no Linux host needs
          # (modules/home/profiles/security.nix says why).
          ++ lib.optional stdenvNoCC.hostPlatform.isDarwin age-plugin-se
          # WSL apply needs flock even when the caller provides no system PATH.
          # Its Windows phase also encodes a PowerShell script for WSL interop.
          ++ lib.optionals stdenvNoCC.hostPlatform.isLinux [
            glibc.bin
            util-linux
          ]
        )
      }
  '';

  meta = {
    description = "Safe operator and agent interface for atyrode dotfiles";
    license = lib.licenses.mit;
    mainProgram = "atyrode";
    platforms = lib.platforms.all;
  };
}
