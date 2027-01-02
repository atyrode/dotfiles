# The account that runs myParcelle's unattended services on dev-01.
#
# What `main` does without a human -- fast-forward and rebuild the development
# surface every minute, poll production for the watcher, take pull-request
# previews from the preview deploy key, route them -- runs as its own account
# instead of the operator's. That account has no sudo (apart from the scoped
# `myparcelle-preview-unit` wrapper in modules/nixos/myparcelle-preview.nix),
# is not a Nix trusted user, has no operator login (`gh`, `clever`), cannot read
# the operator's home or the fleet age key, and has its own rootless Docker
# engine for the development Keycloak. A bad merge on `main` or a stolen
# deploy key therefore reaches this account's data and nothing else.
#
# The units are declared here, with store paths from this repository's
# nixpkgs (Bun is nixpkgs' 1.4.x, inside myParcelle's `engines.bun` range; the
# version guard only warns on a differing patch, and the preview path runs the
# repository's own pinned Bun from `nix develop`), instead of being rendered once by myParcelle's
# `bun run dev:hosted:setup` with the store paths of whatever shell ran it: a
# rebuilt host has them, and a store collection cannot leave them dangling.
# They are global user units fenced by `ConditionUser`, so only the account's
# manager runs them; the account's own `~/.config/systemd/user` still takes
# drop-ins, and a unit file of the same name there still wins over these (that
# is how the operator's old copies stay in charge until cut-over removes them).
#
# Secrets and mutable state are NOT declared here. They stay in the account's
# home at the paths myParcelle's tooling validates (owner-only files under
# `~/.config/atyrode` and `~/.config/myparcelle`, drop-ins in
# `~/.config/systemd/user/myparcelle-dev.service.d`); the units that need one
# are skipped until it exists, except the watcher, which fails instead (see its
# unit). docs/hosts.md lists them.
{
  config,
  host,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.atyrode.myparcelleDev;
  inherit (cfg) account;
  # A normal-range uid: a system uid (< 1000) makes systemd-journald write the
  # account's user-unit logs to the system journal, where its own
  # `journalctl --user` (and myParcelle's hot-reload check) sees nothing.
  uid = 1001;
  home = "/home/${account}";
  checkout = "${home}/myParcelle-preview";
  previews = "${home}/myparcelle-previews";
  state = "${home}/.config/atyrode";
  envFile = "${state}/myparcelle-dev.env";
  relayCheckout = "${host.homeDirectory}/.local/share/myparcelle-ci-status/repo";
  heavyLockDir = "/run/myparcelle-heavy";
  heavyLockSuffixes = [
    ""
    ".dev-build"
    ".gate"
    ".handoff"
  ];
  bunBin = lib.getExe pkgs.bun;

  # Everything the surface's scripts and `bun install` lifecycle steps call.
  # The units used to carry the closure of the `nix develop` shell of whoever
  # rendered them (with an editor's language servers in it); this is the part
  # the scripts use. The account's login PATH has the same set, so the preview
  # receiver (an ssh forced command, no unit around it) finds git and nix.
  tools = with pkgs; [
    bash
    bun
    nodejs
    git
    gh
    procps
    openssh
    curl
    openssl
    jq
    gnutar
    gzip
    bzip2
    xz
    zstd
    brotli
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    diffutils
    patch
    file
    gnumake
    gcc
    binutils
    patchelf
    python3
    util-linux
    systemd
    docker
    caddy
  ];
  libraryPath = "${lib.getLib pkgs.stdenv.cc.cc}/lib";

  only = user: {
    # Skipped, not failed, for every other user manager.
    ConditionUser = user;
  };
  docs = anchor: "https://github.com/tyrode-dev/myParcelle/blob/main/${anchor}";
in
{
  options.atyrode.myparcelleDev.account = lib.mkOption {
    type = lib.types.str;
    default = "myparcelle-dev";
    description = "System account that runs myParcelle's unattended services.";
  };
  options.atyrode.myparcelleDev.memoryHigh = lib.mkOption {
    type = lib.types.str;
    default = "4G";
    description = "MemoryHigh for the development surface, or infinity to disable throttling.";
  };
  options.atyrode.myparcelleDev.memoryMax = lib.mkOption {
    type = lib.types.str;
    default = "5G";
    description = "MemoryMax for the development surface.";
  };
  options.atyrode.myparcelleDev.oomScoreAdjust = lib.mkOption {
    type = lib.types.ints.between 0 1000;
    default = 200;
    description = "Kernel OOM score adjustment for the development surface.";
  };

  config = {
    atyrode.myparcellePreview.owner = account;

    assertions = [
      {
        # The account exists so that what runs `main` unattended is not
        # root-equivalent; either of these would undo that.
        assertion =
          !(builtins.elem "wheel" config.users.users.${account}.extraGroups)
          && !(builtins.elem account config.nix.settings.trusted-users);
        message = "${account} must not be in wheel or a Nix trusted user";
      }
      {
        assertion =
          !(lib.any (rule: lib.hasInfix "/tmp/myparcelle-heavy.lock" rule) config.systemd.tmpfiles.rules);
        message = "myparcelle-dev-account must not declare world-writable /tmp/myparcelle-heavy.lock* tmpfiles rules";
      }
      {
        assertion =
          builtins.elem "d ${heavyLockDir} 2770 ${host.username} ${account} -" config.systemd.tmpfiles.rules
          && lib.all (
            suffix:
            builtins.elem "f ${heavyLockDir}/myparcelle-heavy.lock${suffix} 0660 ${host.username} ${account} -" config.systemd.tmpfiles.rules
          ) heavyLockSuffixes;
        message = "myparcelle-dev-account must declare ${heavyLockDir} (2770 ${host.username}:${account}) with 0660 lock files";
      }
    ];

    users = {
      groups.${account}.gid = uid;
      users.${account} = {
        inherit uid home;
        group = account;
        isNormalUser = true;
        createHome = true;
        homeMode = "700";
        hashedPassword = "!";
        # sshd runs the preview deploy key's forced command through the login
        # shell, so this account cannot have `nologin`.
        shell = pkgs.bash;
        packages = tools;
        # A user manager for the units below and the account's own rootless
        # Docker engine (virtualisation.docker.rootless, vps.nix), no login.
        linger = true;
        # Rootless Docker needs a sub-id range; declared, not allocated, so it
        # cannot overlap alex (100000) or myparcelle-ci (200000).
        autoSubUidGidRange = false;
        subUidRanges = [
          {
            startUid = 300000;
            count = 65536;
          }
        ];
        subGidRanges = [
          {
            startGid = 300000;
            count = 65536;
          }
        ];
      };
    };

    # The account reads the private repository over HTTPS with one fine-grained
    # token (tyrode-dev/myParcelle only; Contents, Actions and Metadata: Read),
    # which the operator stores with `gh auth login --with-token` as the account
    # (~/.config/gh/hosts.yml). A deploy key is not an option: the GitHub
    # enterprise policy for tyrode-dev disables them. Git asks `gh` for it, for
    # repositories under the account's home only, so no other user's git (and no
    # other path) ever sends it. Checkouts use
    # https://github.com/tyrode-dev/myParcelle.git; the very first clone, which
    # has no repository yet, passes the helper with `git -c`.
    programs.git = {
      enable = true;
      config.includeIf."gitdir:${home}/".path = toString (
        pkgs.writeText "myparcelle-dev-git-credentials" ''
          [credential "https://github.com"]
          	helper = !${lib.getExe pkgs.gh} auth git-credential
        ''
      );
    };

    # The machine-wide build lock (myParcelle deploy/dev-surface.md § Agents'
    # machine lock): the follow's builds queue behind the agents' heavy work, and
    # agents hold off while the surface builds, so both the operator account and
    # this account must open the same lock files. Keep them in a dedicated
    # setgid directory under /run (0770/2770, 0660 files) owned by the operator
    # and grouped to this account instead of world-writable 0666 files in /tmp:
    # other local accounts (such as myparcelle-ci) cannot open or hold the lock,
    # and there is no /tmp ageing or fs.protected_regular hazard.
    # myParcelle's scripts/with-dev-build-lock.sh must open
    # /run/myparcelle-heavy/myparcelle-heavy.lock* in lockstep before cutover.
    systemd.tmpfiles.rules = [
      "d ${heavyLockDir} 2770 ${host.username} ${account} -"
    ]
    ++ map (
      suffix: "f ${heavyLockDir}/myparcelle-heavy.lock${suffix} 0660 ${host.username} ${account} -"
    ) heavyLockSuffixes
    # The release proposal's heartbeat (myParcelle scripts/release-proposal-alert.ts
    # writes it after every pass as the operator; scripts/watcher.ts reads it
    # here). The watcher hears a proposal timer that stopped, which the
    # operator's own units cannot, and this account cannot read his home.
    # Only he writes it; only this account's group traverses it; setgid so
    # each heartbeat is this group's, and nothing else is shared.
    ++ [ "d /var/lib/myparcelle-release-proposal 2750 ${host.username} ${account} -" ];

    systemd.user.services = {
      # Both modes of the surface in one unit; scripts/dev-hosted.sh reads the
      # mode file at every start (deploy/dev-surface.md).
      myparcelle-dev = {
        description = "myParcelle development surface";
        documentation = [ (docs "deploy/README.md") ];
        requires = [ "docker.service" ];
        after = [ "docker.service" ];
        wantedBy = [ "default.target" ];
        # No checkout or no identity file yet means not provisioned: skip,
        # the way an absent checkout answers 502 at the edge.
        unitConfig = only account // {
          ConditionPathExists = [
            "${checkout}/package.json"
            envFile
          ];
        };
        path = tools;
        environment.LD_LIBRARY_PATH = libraryPath;
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = checkout;
          Environment = [
            "PARCEL_APP_HOSTED_DEV_ENV_FILE=${envFile}"
            "DOCKER_HOST=unix://%t/docker.sock"
          ];
          EnvironmentFile = envFile;
          ExecStartPre = "${bunBin} scripts/setup-hosted-dev.mjs keycloak";
          ExecStart = "${bunBin} run dev:hosted";
          Restart = "on-failure";
          RestartSec = 5;
          KillMode = "control-group";
          TimeoutStartSec = 900;
          TimeoutStopSec = 20;
          # Bounded like production (one cgroup, a known limit), so the API's
          # memory guard and its 70/85/95 % warnings work on dev too. The whole
          # unit counts: API, tsc --watch and Vite. Normal use stays near
          # 1.5-2.5 GB; MemoryHigh throttles reclaim before the hard limit,
          # which leaves room for tsc's full compile at start.
          MemoryHigh = cfg.memoryHigh;
          MemoryMax = cfg.memoryMax;
          OOMScoreAdjust = cfg.oomScoreAdjust;
          MemorySwapMax = 0;
        };
      };

      # Fast-forward a clean main to origin/main and bring the surface up to
      # it. Batch work nobody waits on: at most two cores, weight 20, so the
      # surface people are looking at keeps its share of the twelve (a follow
      # whose /storybook/ build ends « exit null » was SIGTERMed by earlyoom,
      # modules/home/agent-tools/contract.nix, not stopped by this cap; the
      # next tick retries).
      myparcelle-dev-follow = {
        description = "myParcelle development surface: follow main";
        documentation = [ (docs "deploy/README.md") ];
        unitConfig = only account // {
          ConditionPathExists = "${checkout}/package.json";
        };
        path = tools;
        environment.LD_LIBRARY_PATH = libraryPath;
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = checkout;
          Environment = [ "PARCEL_APP_HOSTED_DEV_ENV_FILE=${envFile}" ];
          ExecStart = "${bunBin} scripts/hosted-dev-surface.mjs follow";
          TimeoutStartSec = "30min";
          CPUQuota = "200%";
          CPUWeight = 20;
        };
      };

      # Production and its login; alerts through admin.tyrode.dev's notify
      # ingest with the credential in `~/.config/myparcelle/tyrode-notify.env`.
      # Unlike the units above it has no ConditionPathExists: a skipped run is
      # neither failed nor reported, so a wrong condition is silent. That is how
      # the watcher produced nothing from 2026-12-08 14:21Z, when its condition
      # still named the retired Discord bot credential (tyrode-dev/myParcelle#4484
      # moved it to tyrode-notify.env). Without the credential or the checkout
      # the run now fails (the watcher exits 1 after saving its probe evidence;
      # a missing checkout fails on WorkingDirectory): `failed` under the
      # account's `systemctl --user --failed`, which operator-alerts reports.
      myparcelle-watcher = {
        description = "myParcelle watcher: production and its login, alerts via admin.tyrode.dev";
        documentation = [ (docs "deploy/dev-surface.md") ];
        unitConfig = only account;
        path = tools;
        environment = {
          LD_LIBRARY_PATH = libraryPath;
          # Whose heartbeat the watcher trusts in /var/lib/myparcelle-release-proposal
          # (the tmpfiles rule above); without it the watcher does not watch.
          RELEASE_PROPOSAL_HEARTBEAT_WRITER = host.username;
        };
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = checkout;
          ExecStart = "${bunBin} scripts/watcher.ts";
          TimeoutStartSec = 120;
        };
      };

      # Host routing and the on-demand TLS question for the edge's
      # `*.preview.myparcelle.tyrode.dev` (myparcelle-dev.nix). The Caddyfile is
      # regenerated and reloaded by the receiver's scripts/preview/preview.sh;
      # this declares only the process, so a rebuilt host has it.
      myparcelle-preview-router = {
        description = "myParcelle pull-request preview router";
        documentation = [ (docs "deploy/README.md") ];
        wantedBy = [ "default.target" ];
        unitConfig = only account // {
          ConditionPathExists = "${previews}/router/Caddyfile";
        };
        serviceConfig = {
          ExecStart = "${lib.getExe pkgs.caddy} run --config ${previews}/router/Caddyfile --adapter caddyfile";
          Restart = "on-failure";
          MemoryMax = "256M";
        };
      };

      # One batched GitHub query a minute, read by agents through
      # `bun run ci:status` (myParcelle docs/workflows/DELIVERY.md). It stays
      # with the operator's account: its state directory is shared with every
      # agent's `gh` guard (budget.sqlite, claims) and it polls under the
      # operator's `gh` login, so a move needs myParcelle to make that ledger
      # multi-user and a read-only token for the account first.
      myparcelle-ci-status = {
        description = "myParcelle CI-status relay: one batched GitHub query a minute, read by agents through bun run ci:status";
        documentation = [ (docs "docs/workflows/DELIVERY.md#ci-status-relay") ];
        wantedBy = [ "default.target" ];
        unitConfig = only host.username // {
          ConditionPathExists = "${relayCheckout}/scripts/ci/status-relay.ts";
        };
        path = tools;
        environment = {
          LD_LIBRARY_PATH = libraryPath;
          # The checkout's `gh` quota guard first, as in the dev shell: the
          # relay's requests are accounted in the shared ledger.
          PATH = lib.mkForce "${relayCheckout}/scripts/ci/bin:${lib.makeBinPath tools}";
        };
        serviceConfig = {
          Type = "simple";
          WorkingDirectory = relayCheckout;
          ExecStart = "${bunBin} scripts/ci/status-relay.ts";
          Restart = "always";
          RestartSec = 30;
          MemoryMax = "256M";
          # The relay's stop path exits with the SIGTERM status.
          SuccessExitStatus = 143;
        };
      };
    };

    systemd.user.timers = {
      myparcelle-dev-follow = {
        description = "Keep the myParcelle development surface on main";
        documentation = [ (docs "deploy/README.md") ];
        wantedBy = [ "timers.target" ];
        unitConfig = only account;
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "1min";
          AccuracySec = "10s";
        };
      };
      myparcelle-watcher = {
        description = "Run the myParcelle watcher every five minutes";
        documentation = [ (docs "deploy/dev-surface.md") ];
        wantedBy = [ "timers.target" ];
        unitConfig = only account;
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "5min";
          AccuracySec = "30s";
        };
      };
    };
  };
}
