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
    "arduino-ide"
    "chatgpt"
    "claude-code"
    "obsidian"
    "nvidia-x11"
    "orbstack"
    "parsec-bin"
    "postman"
    "reaper"
    "spotify"
    "steam"
    "steam-original"
    "steam-unwrapped"
    "steamcmd"
    "vital"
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
      (final: previous: {
        atyrode-preview = final.callPackage ../pkgs/atyrode-preview { };
        # Pin the official uncompressed manifest without changing the
        # nixpkgs installer, platform fixups or self-update policy.
        claude-code = previous.claude-code.override {
          manifest = {
            version = "2.1.332";
            platforms = {
              darwin-arm64.checksum = "5b8214f8f082f3187420b27b4063b9b4f4d9412cd66ea436d6d1966ad582700f";
              linux-arm64.checksum = "50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0";
              linux-x64.checksum = "a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026";
            };
          };
        };
        # Repository-owned on every platform: upstream releases outpace
        # nixpkgs, which also cannot build codex on aarch64-darwin.
        codex = final.callPackage ../pkgs/codex { };
        codex-seed = final.callPackage ../pkgs/codex-seed { };
        omp = final.callPackage ../pkgs/omp { };
        omp-agents = final.callPackage ../pkgs/omp-agents { };
        omp-configured = final.callPackage ../pkgs/omp-configured { };
        omp-settings = final.callPackage ../pkgs/omp-configured/settings.nix { };
        # The fleet CLI, from the same clan-core revision that builds the
        # machines, so `clan secrets` and `clan vars` on the operator's
        # machine speak the layout the machines evaluate.
        clan-cli = clan-core.packages.${final.stdenv.hostPlatform.system}.clan-cli;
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
          spotify = previous.spotify.overrideAttrs (_: {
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
      (
        final: previous:
        let
          sources = {
            "aarch64-darwin" = final.fetchurl {
              url = "https://github.com/oven-sh/bun/releases/download/bun-v1.4.5/bun-darwin-aarch64.zip";
              hash = "sha256-tda8LhPK8U5XyJZh6J79Bz/xYWW0G/5DiCYWQQYJzRA=";
            };
            "aarch64-linux" = final.fetchurl {
              url = "https://github.com/oven-sh/bun/releases/download/bun-v1.4.5/bun-linux-aarch64.zip";
              hash = "sha256-GGVqO/DqVkH1eWrkITt1JVV5pwoP3tLzN5M3hVaM34Q=";
            };
            "x86_64-linux" = final.fetchurl {
              url = "https://github.com/oven-sh/bun/releases/download/bun-v1.4.5/bun-linux-x64-baseline.zip";
              hash = "sha256-3LI6GKHC//EtV7zvaW27tC62f94p9DgW7LWVRZokxGM=";
            };
          };
        in
        {
          # Nixpkgs currently ships Bun 1.3.13, whose numeric extended-stdio
          # cleanup closes descriptors borrowed from the caller. Keep the
          # nixpkgs derivation's patchelf, Darwin ICU signing, and completions,
          # replacing only its official release source set.
          bun = previous.bun.overrideAttrs (old: {
            version = "1.4.5";
            src = sources.${previous.stdenv.hostPlatform.system};
            passthru = old.passthru // {
              inherit sources;
            };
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
