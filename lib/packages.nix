# Reviewed package policy and the two pkgs constructors:
# repositoryPkgsFor (registry-aware overlay for this repository's targets)
# and evaluationPkgsFor (empty-registry overlay for portable evaluations).
{
  clan-core,
  lib,
  nixpkgs,
  self,
  targets,
}:

let
  inherit (targets)
    capabilitySummary
    publicBootstrapProfile
    publicHost
    rawBootstrapProfiles
    rawHosts
    validateBootstrapProfileRegistry
    validateHostRegistry
    ;

  # Each name corresponds to a reviewed package in a selected capability.
  # Homebrew casks are governed independently by the nix-darwin module.
  allowedUnfreePackages = [
    "agy"
    "chatgpt"
    "claude-code"
    "obsidian"
    "nvidia-x11"
    "orbstack"
    "postman"
    "reaper"
    "spotify"
  ];
  homebrewCasks = import ../modules/darwin/casks.nix;
  windowsPackageInventory = import ../fleet/windows-packages.nix;
  revision = self.rev or self.dirtyRev or "dirty";

  mkPackageOverlay =
    {
      hostRegistry ? { },
      runtimeProfiles ? { },
    }:
    let
      publicRegistry = lib.mapAttrs publicHost (validateHostRegistry hostRegistry);
      publicRuntimeProfiles = lib.mapAttrs publicBootstrapProfile (
        validateBootstrapProfileRegistry runtimeProfiles
      );
    in
    lib.composeManyExtensions [
      (final: _previous: {
        agy = final.callPackage ../pkgs/agy { };
        atyrode-preview = final.callPackage ../pkgs/atyrode-preview { };
        # Repository-owned on every platform: upstream releases outpace
        # nixpkgs, which also cannot build codex on aarch64-darwin.
        codex = final.callPackage ../pkgs/codex { };
        codex-seed = final.callPackage ../pkgs/codex-seed { };
        omp = final.callPackage ../pkgs/omp { };
        omp-configured = final.callPackage ../pkgs/omp-configured { };
        omp-settings = final.callPackage ../pkgs/omp-configured/settings.nix { };
        ovnfs = final.callPackage ../pkgs/ovnfs { };
        ovnfs-guard = final.callPackage ../pkgs/ovnfs-guard { };
        # The fleet CLI, from the same clan-core revision that builds the
        # machines, so `clan secrets` and `clan vars` on the operator's
        # machine speak the layout the machines evaluate.
        # clan-core 26.05 predates two nixpkgs changes: it pins Nix 2.31,
        # which nixpkgs has removed, and it hands makeWrapper `--unset VAR`
        # as one word, which the Python wrapper hook no longer splits.
        clan-cli =
          (clan-core.packages.${final.stdenv.hostPlatform.system}.clan-cli.override {
            nix = final.nixVersions.nix_2_34;
          }).overridePythonAttrs
            (old: {
              makeWrapperArgs = lib.concatMap (
                arg: if lib.hasPrefix "--unset " arg then lib.splitString " " arg else [ arg ]
              ) old.makeWrapperArgs;
            });
        atyrode = final.callPackage ../pkgs/atyrode {
          capabilities = capabilitySummary;
          inherit homebrewCasks revision;
          hostRegistry = publicRegistry // publicRuntimeProfiles;
          windowsPackages = windowsPackageInventory;
        };
      })
      (
        _final: previous:
        lib.optionalAttrs previous.stdenv.hostPlatform.isDarwin {
          # nixpkgs Darwin fixup replaces Obsidian's Developer ID signature
          # with an ad-hoc one. The pinned upstream DMG and derivation audit
          # in #89 verified that skipping fixup preserves its signed bundle.
          obsidian = previous.obsidian.overrideAttrs (_: {
            dontFixup = true;
          });
          # Prism Launcher 11.0.3 bundles executable framework symlinks.
          # The generic Qt hook scans every one and crashes Bash on Darwin,
          # so wrap only the app's actual launcher.
          prismlauncher = previous.prismlauncher.overrideAttrs (previousAttrs: {
            dontWrapQtApps = true;
            buildCommand = previousAttrs.buildCommand + ''
              launcher="$out/Applications/PrismLauncher.app/Contents/MacOS/prismlauncher"
              target="$(readlink -e "$launcher")"
              rm "$launcher"
              makeQtWrapper "$target" "$launcher"
            '';
          });
          # nixpkgs Darwin fixup replaces Spotify's Developer ID signature
          # with an ad-hoc one, breaking macOS privacy identity (TN3179).
          # The focused test in #89 validated that skipping fixup preserves it.
          # nixpkgs fetches the image only from web.archive.org, so a refusing
          # archive stops every Mac build. Spotify's own server is the second
          # address: fetchurl moves on when a download is refused, not when the
          # hash differs, so the archived copy stays first and still works after
          # Spotify replaces its unversioned file. Drop version and src once
          # nixpkgs has this version, unless the archive is refusing again.
          spotify = previous.spotify.overrideAttrs (_: {
            version = "1.3.14.3042";
            src = previous.fetchurl {
              urls = [
                "https://web.archive.org/web/20261222180225/https://download.scdn.co/SpotifyARM64.dmg"
                "https://download.scdn.co/SpotifyARM64.dmg"
              ];
              hash = "sha256-wQxHrI8XAaA3W2ogIptM2uVkZ9hnR3cau7UyWh0mhPI=";
            };
            dontFixup = true;
          });
          # nixpkgs Darwin fixup likewise replaces VLC's verified upstream
          # Developer ID signature even though the derivation only repacks
          # the app bundle and creates a wrapper outside it (#89).
          vlc-bin = previous.vlc-bin.overrideAttrs (_: {
            dontFixup = true;
          });
        }
      )
    ];

  agentToolsOverlay = mkPackageOverlay {
    hostRegistry = rawHosts;
    runtimeProfiles = rawBootstrapProfiles;
  };

  # Registry-aware pkgs for this repository's own targets and checks.
  repositoryPkgsFor =
    system:
    import nixpkgs {
      inherit system;
      config.allowUnfreePredicate = package: builtins.elem (lib.getName package) allowedUnfreePackages;
      overlays = [ agentToolsOverlay ];
    };

  # Empty-registry pkgs for portable/server evaluations that must not see
  # this repository's fixed host identities.
  evaluationPkgsFor =
    system:
    import nixpkgs {
      inherit system;
      config.allowUnfreePredicate = package: builtins.elem (lib.getName package) allowedUnfreePackages;
      overlays = [ (mkPackageOverlay { }) ];
    };
in
{
  inherit
    agentToolsOverlay
    allowedUnfreePackages
    evaluationPkgsFor
    homebrewCasks
    mkPackageOverlay
    repositoryPkgsFor
    windowsPackageInventory
    ;
}
