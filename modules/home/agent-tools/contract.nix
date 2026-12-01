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

  # Host-wide pressure guard: when the machine is out of both memory and swap,
  # earlyoom ends the largest expendable agent worker before the kernel
  # chooses a state-owning process. Runs unprivileged, which suffices because
  # the whole agent stack belongs to this user. Deliberately no
  # Nice=/OOMScoreAdjust= on the unit: upstream recommends both, but they need
  # privileges a user service does not have and would make it fail to start.
  #
  # When it acts. earlyoom acts only while available memory AND free swap are
  # both under their floors (`earlyoom -h`: "both memory and swap must be below
  # minimum"). Without any swap device the swap test is vacuously true, so the
  # guard degenerates to the memory floor alone and ends work on every
  # transient dip; a host without swap should therefore not run this guard
  # with these floors (#955: dev-01 had no swap and took 2,357 stops in two
  # days). With swap present -m 15 -s 20 means: under 15% of RAM available
  # and more than 80% of swap in use. That fits swap on zram, where "swap
  # nearly full" also means "RAM nearly full of compressed pages": while the
  # device has room the kernel can still reclaim, so a burst makes the machine
  # slower (visible as memory pressure stall) instead of costing a job; the
  # guard is the backstop for when reclaim has run out. Each floor also has a
  # SIGKILL level at half its value (7.5% / 10%) that earlyoom adds itself.
  #
  # Victim selection. `--sort-by-rss` picks the largest process, which is what
  # "fattest expendable worker" means; the default picks the highest kernel
  # oom_score, which a small process with a raised oom_score_adj wins (#955:
  # 184 stops of `sleep`, freeing nothing, 99 in one minute). Under
  # --sort-by-rss, earlyoom adds 3 GiB to the size of a --prefer match and
  # subtracts 3 GiB for --avoid: that is a bias, and against a 9 GiB harness a
  # bias of 3 GiB protects nothing. So state owners are listed under
  # --ignore, which removes them from the candidates altogether; if only they
  # are left, the guard finds no victim and the kernel's own OOM killer
  # decides, exactly as on a host without the guard.
  #
  # Workloads cannot volunteer through oom_score_adj any more: with
  # --sort-by-rss it neither selects nor excludes (only -1000 is skipped).
  # The supported way to be a first victim is to run as a process whose name
  # is in the --prefer list below, and a new kind of recreatable worker is
  # added to that list here; there is deliberately no per-workload escape.
  #
  # Policy. An `omp` session holds conversation state and in-flight edits that
  # nothing can reconstruct, and the terminal and machine infrastructure
  # around it (tmux, sshd, systemd, zsh) anchors even more of it: those are
  # ignored. What a session *spawns* is the opposite: language servers,
  # watchers, bundlers, headless Chrome, `nix` clients and QEMU guests are the
  # unbounded half, they are what actually grows, and each is recreated on
  # demand: those are preferred, largest first. Anything else (a database, a
  # container engine) is neutral: chosen only when no preferred process is
  # larger than it is by more than 3 GiB.
  # `MainThread` is in the preferred list because Node renames the main thread
  # of the TypeScript servers, which are routinely the single largest
  # processes here. Patterns are anchored to the whole process name (the
  # kernel's 15-character comm), so Chromium's `chromium` processes need their
  # own entry (`chrome` alone never matches) and QEMU's `qemu-system-x86_64`
  # arrives truncated, hence `qemu-system-.*`. `nix` is the client only; the
  # daemon (`nix-daemon`) is not matched and is root's anyway.
  earlyoomSupervisor = pkgs.writeShellScript "atyrode-earlyoom" ''
    exec ${pkgs.earlyoom}/bin/earlyoom \
      -m ${toString rgcfg.earlyoom.memoryPercent} \
      -s ${toString rgcfg.earlyoom.swapPercent} \
      -r 0 \
      --sort-by-rss \
      --ignore '^(sshd|systemd|dbus-daemon|zsh|tmux.*|omp)$' \
      --prefer '^(bun|node|chrome|chromium|MainThread|nix|qemu-system-.*)$'
  '';
in
{
  options.atyrode.agentTools = {
    enable = lib.mkEnableOption "the declarative OMP stack";

    ompPackage = lib.mkPackageOption pkgs "omp-configured" { };
    ompAgentsPackage = lib.mkPackageOption pkgs "omp-agents" { };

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
            Run earlyoom as a user service. It can only kill this user's
            processes, which covers the entire agent stack.
          '';
        };

        memoryPercent = lib.mkOption {
          type = lib.types.ints.between 1 100;
          default = 15;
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
          default = 20;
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
          pkgs.omp-settings
        ];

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
