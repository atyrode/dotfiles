{ lib, pkgs }:

let
  stubOmp =
    pkgs.runCommand "omp-stub"
      {
        meta = {
          mainProgram = "omp";
          platforms = lib.platforms.all;
        };
      }
      ''
            mkdir -p "$out/bin" "$out/share/zsh/site-functions"
            cat > "$out/bin/omp" <<'EOF'
        #!${pkgs.runtimeShell}
        if [[ " $* " == *" auth-broker serve "* ]]; then
          printf '%s\n' "$@" >> "''${BROKER_STUB_LOG:?}"
          trap 'exit 0' INT TERM
          while true; do sleep 1; done
        fi
        if [[ -n "$GOPLS_STUB_LOG" ]]; then
          command -v gopls > "$GOPLS_STUB_LOG"
        fi
        if [[ -n "$GH_STUB_LOG" ]]; then
          command -v gh > "$GH_STUB_LOG"
        fi
        if [[ -n "$TYPESCRIPT_LSP_STUB_LOG" ]]; then
          command -v typescript-language-server > "$TYPESCRIPT_LSP_STUB_LOG"
        fi
        printf '%s\n' "$@"
        EOF
            chmod +x "$out/bin/omp"
            printf '#compdef omp\n' > "$out/share/zsh/site-functions/_omp"
      '';
  stubSsh =
    pkgs.runCommand "ssh-stub"
      {
        meta = {
          mainProgram = "ssh";
          platforms = lib.platforms.all;
        };
      }
      ''
        mkdir -p "$out/bin"
        cat > "$out/bin/ssh" <<'EOF'
        #!${pkgs.runtimeShell}
        printf '%s\n' "$@" > "''${SSH_STUB_LOG:?}"
        trap 'exit 0' INT TERM
        while true; do sleep 1; done
        EOF
        chmod +x "$out/bin/ssh"
      '';

  configuredStub = pkgs.callPackage ../../pkgs/omp-configured {
    omp = stubOmp;
  };
  # Placeholder root replaced with a per-run mktemp directory in omp-auth-broker.nix.
  brokerFixtureRoot = "/@CHECK_AGENT_AUTH_BROKER_ROOT@";
  brokerTokenFile = "${brokerFixtureRoot}/auth-broker.token";
  evalAgentTools =
    platformPkgs: extraAgentTools:
    (lib.evalModules {
      specialArgs.pkgs = platformPkgs;
      modules = [
        (
          { lib, ... }:
          {
            options = {
              home.packages = lib.mkOption {
                type = lib.types.listOf lib.types.package;
                default = [ ];
              };
              home.sessionVariables = lib.mkOption {
                type = lib.types.attrsOf lib.types.str;
                default = { };
              };
              home.file = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              xdg.dataHome = lib.mkOption { type = lib.types.str; };
              xdg.stateHome = lib.mkOption { type = lib.types.str; };
              xdg.configHome = lib.mkOption { type = lib.types.str; };
              xdg.cacheHome = lib.mkOption { type = lib.types.str; };
              xdg.configFile = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              services.ollama = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              systemd.user.services = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              systemd.user.timers = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              launchd.agents = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              programs.gh = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
              };
              assertions = lib.mkOption {
                type = lib.types.listOf lib.types.anything;
                default = [ ];
              };
            };

            config = {
              xdg.configHome = "${brokerFixtureRoot}/xdg-config";
              xdg.dataHome = "${brokerFixtureRoot}/xdg-data";
              xdg.stateHome = "${brokerFixtureRoot}/xdg-state";
              xdg.cacheHome = "${brokerFixtureRoot}/xdg-cache";
              services.ollama.enable = false;
              # A fixture is not a clan machine, so nothing sets the broker
              # role for it; the serve fixtures name a token path under the
              # scratch tree that the broker check populates itself.
              atyrode.agentTools = {
                enable = true;
                ompPackage = configuredStub;
                authBroker = {
                  role = "serve";
                  tokenFile = brokerTokenFile;
                };
              }
              // extraAgentTools;
            };
          }
        )
        ../../modules/home/agent-tools/contract.nix
      ];
    }).config;
  linuxAgentTools = evalAgentTools (
    pkgs
    // {
      stdenv = pkgs.stdenv // {
        hostPlatform = pkgs.stdenv.hostPlatform // {
          isLinux = true;
          isDarwin = false;
        };
      };
    }
  ) { };
  linuxClientAgentTools =
    evalAgentTools
      (
        pkgs
        // {
          openssh = stubSsh;
          stdenv = pkgs.stdenv // {
            hostPlatform = pkgs.stdenv.hostPlatform // {
              isLinux = true;
              isDarwin = false;
            };
          };
        }
      )
      {
        authBroker = {
          role = "tunnel";
          target = "alex@broker.example";
        };
      };
  darwinAgentTools = evalAgentTools (
    pkgs
    // {
      stdenv = pkgs.stdenv // {
        hostPlatform = pkgs.stdenv.hostPlatform // {
          isLinux = false;
          isDarwin = true;
        };
      };
    }
  ) { };
in
{
  inherit
    brokerFixtureRoot
    brokerTokenFile
    configuredStub
    darwinAgentTools
    evalAgentTools
    linuxAgentTools
    linuxClientAgentTools
    ;
}
