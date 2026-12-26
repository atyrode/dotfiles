{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.atyrode.agentTools;
  rgcfg = cfg.resourceGuard;
  managedSkills = ../agents/skills;
  earlyoomPolicy = import ../../shared/earlyoom-policy.nix;

  # Trusted sessions share one credential pool in OMP's default profile.
  #
  # One broker serves the fleet and every other machine tunnels to it. Which
  # is which, and where the tunnel goes, are decided in Nix by
  # modules/shared/omp-auth-broker.nix from fleet/auth-broker.json and arrive
  # here as the authBroker options: nothing is read from a file at run time to
  # choose. The bearer token is a shared clan var, placed by sops-nix and
  # linked to ~/.omp/auth-broker.token, where OMP reads it on both sides; the
  # broker therefore never mints one, and a broker host whose token is not yet
  # placed refuses to serve rather than inventing a token no client holds.
  bcfg = cfg.authBroker;
  brokerBind = "127.0.0.1:46171";
  ompSettings = pkgs.omp-settings.override {
    authBrokerUrl = if bcfg.role == null then null else "http://${brokerBind}";
  };
  rawOmpPackage = cfg.ompPackage.rawOmp or pkgs.omp;
  rawOmp = lib.getExe rawOmpPackage;
  brokerSupervisor = pkgs.writeShellScript "omp-auth-broker" (
    if bcfg.role == "serve" then
      ''
        set -euo pipefail
        token_file=${lib.escapeShellArg bcfg.tokenFile}
        if [[ ! -s "$token_file" ]]; then
          echo "omp auth broker: no bearer token at $token_file; generate it on an operator device (clan vars generate <this machine>), then atyrode apply" >&2
          exit 1
        fi
        exec ${rawOmp} --profile default auth-broker serve --bind=${brokerBind}
      ''
    else
      ''
        exec ${lib.getExe pkgs.openssh} \
          -NT \
          -L ${brokerBind}:127.0.0.1:46171 \
          -o ExitOnForwardFailure=yes \
          -o ServerAliveInterval=30 \
          -o ServerAliveCountMax=3 \
          ${lib.escapeShellArg bcfg.target}
      ''
  );

  # The myParcelle quota guard that omp's agent shells put in front of `gh`
  # (pkgs/omp-configured/agent-gh.bash) is that repository's own launcher. It
  # is kept at origin/main as immutable per-revision trees behind a `current`
  # symlink, so a call that starts while main moves reads one whole revision.
  ghGuardRoot = "${config.xdg.dataHome}/atyrode/gh-guard";
  ghGuardEnabled =
    pkgs.stdenv.hostPlatform.isLinux && (config.home.sessionVariables.ATYRODE_HOST or null) == "dev-01";
  ghGuardSync = cfg.ompPackage.ghGuardSync or pkgs.omp-configured.ghGuardSync;
  ghRouted = cfg.ompPackage.ghRouted or pkgs.omp-configured.ghRouted;
  ghAgentGuard = (cfg.ompPackage.ghAgentGuard or pkgs.omp-configured.ghAgentGuard) (
    lib.escapeShellArg ghGuardRoot
  );
  myParcelleCanonicalUrl = "https://github.com/tyrode-dev/myParcelle.git";
  myParcelleSyncMinutes = 15;
  myParcelleSyncInterval = "${toString myParcelleSyncMinutes}m";
  # Bounds one whole run: the observer's own fetch stops at 90 s, and a fast-forward
  # of the launch checkout must not be cut off halfway through its files.
  myParcelleFetchTimeoutSeconds = 600;
  myParcelleObservationDir = "atyrode-myparcelle";
  myParcelleObserverGit = "${config.xdg.stateHome}/atyrode/myparcelle-freshness.git";
  rulesSync = pkgs.replaceVars ./rules-sync.js {
    myParcelleEnabled = lib.boolToString ghGuardEnabled;
    canonicalUrl = myParcelleCanonicalUrl;
    observerGit = myParcelleObserverGit;
    observationDir = myParcelleObservationDir;
    maxAgeSeconds = toString (myParcelleSyncMinutes * 60 + myParcelleFetchTimeoutSeconds);
    ovnfs = if ghGuardEnabled then lib.getExe pkgs.ovnfs else "";
  };
  launchFolderGuard = pkgs.replaceVars ./launch-folder-guard.js {
    canonicalUrl = myParcelleCanonicalUrl;
  };
  myParcelleFetch = pkgs.writeShellApplication {
    name = "myparcelle-fetch";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.git
      pkgs.jq
    ];
    text = builtins.readFile ./myparcelle-fetch.sh;
  };

  # Per-user pressure guard, for hosts without a host-wide one (wsl, portable
  # profiles). Floors and the reasoning for both guards are in
  # modules/shared/earlyoom-policy.nix. This guard's arguments are what they
  # were before #955 (score-based selection, --avoid): unprivileged, it cannot
  # stop other users' processes, so size-ordered selection would only rank
  # them first and be refused.
  #
  # Scope. Runs unprivileged, so it can only stop this user's processes, yet
  # earlyoom chooses among every process on the host regardless of owner; when
  # the top candidate belongs to someone else, the kill is refused ("kill
  # failed: Operation not permitted") and earlyoom retries the same process a
  # second later, freeing nothing (#955: 11,415 refused attempts in six days on
  # dev-01). That is why dev-01 runs the host-wide system service instead
  # (modules/nixos/dev-memory.nix) and turns this one off. Deliberately no Nice=/OOMScoreAdjust= on the unit: they need
  # privileges a user service does not have and would make it fail to start.
  earlyoomSupervisor = pkgs.writeShellScript "atyrode-earlyoom" ''
    exec ${pkgs.earlyoom}/bin/earlyoom \
      -m ${toString rgcfg.earlyoom.memoryPercent} \
      -s ${toString rgcfg.earlyoom.swapPercent} \
      -r 0 \
      --avoid '${earlyoomPolicy.user.avoid}' \
      --prefer '${earlyoomPolicy.user.prefer}'
  '';
in
{
  options.atyrode.agentTools = {
    enable = lib.mkEnableOption "the declarative OMP stack";

    ompPackage = lib.mkPackageOption pkgs "omp-configured" { };

    authBroker = {
      # Set by modules/shared/omp-auth-broker.nix on every clan machine. A
      # home that is not a clan machine (a portable profile, a check fixture)
      # has no role and runs no broker service: it holds no token to serve
      # with, and a tunnel to a broker it cannot authenticate to is noise.
      role = lib.mkOption {
        type = lib.types.nullOr (
          lib.types.enum [
            "serve"
            "tunnel"
          ]
        );
        default = null;
        description = ''
          What this machine's broker service does: `serve` runs the fleet's
          one OMP auth broker on loopback; `tunnel` keeps an SSH local-forward
          to the machine that does. `null` runs nothing.
        '';
      };

      target = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "alex@dev-01.example.org";
        description = "SSH `user@host` the tunnel forwards to; required when role is `tunnel`.";
      };

      tokenFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Where sops-nix places the shared bearer token. The broker refuses to
          serve while it is absent, so that it never mints a token of its own.
        '';
      };
    };

    resourceGuard = {
      # The agent stack (OMP sessions, their language servers, Chrome, and bun
      # workers) runs under the user manager's app.slice. Account for it there,
      # but let host-wide pressure reach earlyoom: unlike a cgroup MemoryMax
      # kill, earlyoom can preserve state-owning harness processes while
      # shedding their individually recreatable workers.
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Account for the agent stack in app.slice and run an unprivileged,
          victim-aware earlyoom guard. Linux-only: both mechanisms are systemd
          and cgroup features with no macOS equivalent.
        '';
      };

      memoryHigh = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "8G";
        description = ''
          MemoryHigh for app.slice, or null to leave it unset. This is a
          throttle, not a limit: past it the kernel forces reclaim onto the
          allocating task itself, so the thread is put to sleep rather than
          anything being killed.

          Off by default because that behaviour is wrong for this workload. An
          agent stack sits at a high, spiky steady state, so a percentage cap
          parks it permanently just above the watermark and every allocation
          pays synchronous reclaim into swap and refaults straight back out.
          Measured on a 16 GB host at 60%: 2.7 million throttle events and 46
          minutes of accumulated full stall, against zero OOM kills - the
          throttle never once protected anything, it only wedged sessions, and
          a wedged agent session is unrecoverable in a way a killed one is not.

          Removing it removes that proven harm. Host-wide earlyoom is the
          graceful fallback for the default policy: it waits for genuine
          memory-and-swap pressure, then prefers recreatable workers over the
          state-owning harness. Set MemoryHigh only for a workload whose
          allocation is smooth enough that reclaim keeps up.
        '';
      };

      memoryMax = lib.mkOption {
        type = lib.types.str;
        default = "infinity";
        example = "12G";
        description = ''
          MemoryMax for app.slice. The default deliberately leaves the hard
          ceiling disabled: a cgroup OOM kill cannot distinguish state-owning
          harness processes from recreatable workers, while earlyoom can.
          Set a finite value only when bounding the entire slice matters more
          than preserving its sessions.
        '';
      };

      earlyoom = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Run earlyoom as a user service. It can only stop this user's
            processes: a host whose largest candidates belong to other users
            (build users, CI containers) runs the host-wide system service
            instead (as dev-01 does, see modules/nixos/dev-memory.nix) and
            turns this off, because a refused kill is retried on the same
            process and frees nothing.
          '';
        };

        memoryPercent = lib.mkOption {
          type = lib.types.ints.between 1 100;
          default = earlyoomPolicy.memoryPercent;
          description = ''
            Available-memory floor, in percent. earlyoom acts only while this
            and the swap floor are breached together. With a swap device that
            means "less than this much memory available and the swap nearly
            used up", which on zram (where used swap is compressed RAM) is the
            point of real exhaustion; a burst the kernel can still absorb into
            swap does not trigger it. Without any swap device the swap floor
            is always breached, the guard acts on this floor alone, and it
            ends work on every transient dip: give such a host swap or raise
            the bar (lower this value) before enabling the guard.
          '';
        };

        swapPercent = lib.mkOption {
          type = lib.types.ints.between 1 100;
          default = earlyoomPolicy.swapPercent;
          description = ''
            Free-swap floor, in percent: the guard acts only while less than
            this share of the swap device is free (20 means more than 80%
            used). Always breached when there is no swap. See memoryPercent.
          '';
        };
      };
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        home.packages = [
          cfg.ompPackage
          ompSettings
        ]
        # The agents' gh (pkgs/omp-configured/agent-gh.bash) holds the quota
        # policy where this marker is in the user's profile (libexec/atyrode is
        # linked there), and runs the guard at the root it names: both fixed,
        # whatever HOME or XDG_* a sandbox sets. That root is the dotfiles tree
        # that makes every call an agent's before the synced guard sees it
        # (pkgs/omp-configured/agent-guard.bash); gh shims of chats opened
        # before an activation read the marker too.
        ++ lib.optional ghGuardEnabled (
          pkgs.writeTextDir "libexec/atyrode/gh-guard-root" "${ghAgentGuard}"
        );

        # The user's own gh hands omp's agent processes to the guard too, so a
        # session whose PATH predates the agent launcher, or a script resolving
        # `gh` on its own, cannot spend the shared quota unguarded.
        programs.gh.package = lib.mkIf ghGuardEnabled ghRouted;

        systemd.user.services.atyrode-gh-guard-sync = lib.mkIf ghGuardEnabled {
          Unit.Description = "Keep the myParcelle gh quota guard at origin/main";
          Service = {
            Type = "oneshot";
            ExecStart = "${lib.getExe ghGuardSync} ${lib.escapeShellArg ghGuardRoot} ${lib.escapeShellArg myParcelleCanonicalUrl}";
            # A hung fetch or gc ends here instead of holding the timer; the next run clears what it left.
            TimeoutStartSec = "10min";
            Nice = 10;
          };
        };
        systemd.user.timers.atyrode-gh-guard-sync = lib.mkIf ghGuardEnabled {
          Unit.Description = "Quarter-hourly refresh of the myParcelle gh quota guard";
          Timer = {
            OnStartupSec = "1m";
            OnUnitActiveSec = myParcelleSyncInterval;
          };
          Install.WantedBy = [ "timers.target" ];
        };

        # The folder agent sessions start in, not the served or quota-guard copy.
        systemd.user.services.atyrode-myparcelle-fetch = lib.mkIf ghGuardEnabled {
          Unit.Description = "Fetch myParcelle main and fast-forward the launch checkout when no tracked file is changed";
          Service = {
            Type = "oneshot";
            RuntimeDirectory = myParcelleObservationDir;
            RuntimeDirectoryMode = "0700";
            RuntimeDirectoryPreserve = "yes";
            ExecStart = "${lib.getExe myParcelleFetch} ${lib.escapeShellArg "${config.home.homeDirectory}/myParcelle"} %t/${myParcelleObservationDir}/freshness.json ${lib.escapeShellArg myParcelleObserverGit} ${lib.escapeShellArg myParcelleCanonicalUrl}";
            TimeoutStartSec = "${toString myParcelleFetchTimeoutSeconds}s";
            Nice = 10;
          };
        };
        systemd.user.timers.atyrode-myparcelle-fetch = lib.mkIf ghGuardEnabled {
          Unit.Description = "Check myParcelle launch checkout freshness";
          Timer = {
            OnStartupSec = "1m";
            OnUnitActiveSec = myParcelleSyncInterval;
          };
          Install.WantedBy = [ "timers.target" ];
        };

        home.file.".omp/agent/extensions/rules-sync.js".source = rulesSync;

        # Nothing is written below the folder that follows main; agents work in
        # their own checkouts. docs/agent-tools.md#launch-folder-guard
        home.file.".omp/agent/extensions/launch-folder-guard.js" = lib.mkIf ghGuardEnabled {
          source = launchFolderGuard;
        };

        # Refuses tool calls that would put a secret in argv, the session
        # trace or tool output, and masks credential shapes in results; the
        # shapes file extends OMP's provider-side masking. docs/agent-tools.md#secret-guard
        home.file.".omp/agent/extensions/secret-guard.js".source = ./secret-guard.js;
        home.file.".omp/agent/secrets.yml".source = ./secrets.yml;

        # The autopilot plugin. The declared `extensions` setting names this
        # path: in OMP's own extensions directory its agent type and skill would
        # not be found. docs/agent-tools.md#autopilot
        home.file.".local/share/atyrode/omp-plugins/autopilot".source = lib.fileset.toSource {
          root = ../omp-autopilot;
          fileset = lib.fileset.unions [
            ../omp-autopilot/package.json
            ../omp-autopilot/src
            ../omp-autopilot/agents
            ../omp-autopilot/skills
          ];
        };
        # The first version was loaded from here on 23 December 2026. In a session
        # that still has it, OMP suspends it for the path above only while this
        # link exists; without the link both run. Remove it once no such session
        # is open.
        home.file.".local/share/atyrode/omp-autopilot".source =
          config.home.file.".local/share/atyrode/omp-plugins/autopilot".source;

        home.file.".agents/skills" = {
          source = managedSkills;
          recursive = true;
        };
        # Claude's native user loader uses ~/.claude/skills, not ~/.agents.
        # Reuse the same immutable tree; recursive links preserve other skills
        # and Home Manager refuses collisions instead of overwriting them.
        home.file.".claude/skills" = {
          source = managedSkills;
          recursive = true;
        };
      }

      (lib.mkIf (bcfg.role != null) {
        assertions = [
          {
            assertion = bcfg.role != "tunnel" || bcfg.target != null;
            message = "atyrode.agentTools.authBroker.role is tunnel, but no target is set";
          }
          {
            assertion = bcfg.role != "serve" || bcfg.tokenFile != null;
            message = "atyrode.agentTools.authBroker.role is serve, but no tokenFile is set";
          }
        ];

        # A broker host whose token is not yet placed has nothing to serve
        # with; the condition keeps the unit from restarting every five
        # seconds until the value is generated, and the supervisor's own check
        # is what says so in the journal when it is started by hand.
        systemd.user.services = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
          atyrode-omp-auth-brokers = {
            Unit = {
              Description =
                if bcfg.role == "serve" then
                  "OMP authentication broker"
                else
                  "SSH tunnel to the OMP authentication broker on ${bcfg.target}";
              After = [ "network.target" ];
            }
            // lib.optionalAttrs (bcfg.role == "serve") { ConditionPathExists = bcfg.tokenFile; };
            Service = {
              Type = "simple";
              ExecStart = "${brokerSupervisor}";
              Restart = "on-failure";
              RestartSec = 5;
            };
            Install.WantedBy = [ "default.target" ];
          };
        };

        launchd.agents = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
          atyrode-omp-auth-brokers = {
            enable = true;
            config = {
              ProgramArguments = [ "${brokerSupervisor}" ];
              RunAtLoad = true;
              # PathState is launchd's ConditionPathExists: the broker is kept
              # alive only while its token is placed.
              KeepAlive = if bcfg.role == "serve" then { PathState.${bcfg.tokenFile} = true; } else true;
              ProcessType = "Background";
            };
          };
        };
      })

      {
        # Ollama remains a general local-model backend and playground.
        # Operators pull models explicitly; enabling the daemon downloads none.
        services.ollama = {
          enable = lib.mkDefault true;
          port = lib.mkDefault 11434;
          environmentVariables.OLLAMA_KEEP_ALIVE = lib.mkDefault "5m";
        };
      }

      (lib.mkIf (rgcfg.enable && pkgs.stdenv.hostPlatform.isLinux) {
        # A drop-in rather than a systemd.user.slices unit: Home Manager would
        # write a full app.slice into ~/.config/systemd/user, which takes
        # precedence over and therefore replaces systemd's own definition. The
        # drop-in only adds the limits and leaves upstream's unit intact.
        xdg.configFile."systemd/user/app.slice.d/50-atyrode-memory.conf".text = ''
          [Slice]
          MemoryAccounting=yes
        ''
        + lib.optionalString (rgcfg.memoryHigh != null) ''
          MemoryHigh=${rgcfg.memoryHigh}
        ''
        + ''
          MemoryMax=${rgcfg.memoryMax}
        '';
      })

      (lib.mkIf (rgcfg.enable && rgcfg.earlyoom.enable && pkgs.stdenv.hostPlatform.isLinux) {
        home.packages = [ pkgs.earlyoom ];

        systemd.user.services.atyrode-earlyoom = {
          Unit = {
            Description = "Userspace OOM killer guarding the agent stack";
          };
          Service = {
            Type = "simple";
            ExecStart = "${earlyoomSupervisor}";
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = [ "default.target" ];
        };
      })
    ]
  );
}
