# ci-01, ci-02 and ci-03: the dedicated GitHub Actions runner hosts for myParcelle's
# CI (myParcelle's deploy/README.md § The CI host contract). The machines are
# the same size and import this one module; the machine's name, in its
# runner names and journal lines, and its heavy slot count (`ciHeavySlots` in
# fleet/hosts.nix: four, three on ci-03) tell them apart. The runners follow the
# same shape as dev-01's (myparcelle-ci-runners.nix), which this module does
# not touch; what differs is stated here so a reader of one need not diff the
# other.
#
#   user       `myparcelle-ci`, a system account with its own home under
#              /var/lib and its own rootless Docker engine; no wheel, no
#              docker group, no SSH login, no access to /home.
#   isolation  every job runs in a fresh pair of containers in that engine: a
#              privileged `docker:dind` sibling (the job's own engine, for
#              `services:`, buildx and compose, with its own /var/lib/docker
#              volume) and the myParcelle runner image sharing its network
#              namespace, so every job has its own loopback and ports. Both,
#              and their volumes, are deleted when the job ends. The engine is
#              privileged only inside the account's rootless user namespace:
#              it holds nothing of the host, and the rootless engine hides
#              the host's loopback from containers.
#   ephemeral  each start mints a just-in-time runner configuration: one
#              runner, one job, then it de-registers and the unit restarts.
#   credential the long-lived GitHub token that mints those configurations is
#              the clan var `myparcelle-ci-github-token` (a fine-grained token
#              on the one repository, Administration: write), placed root-only
#              by sops-nix. Only root's ExecStartPre reads it; the CI account
#              receives the single-use runner configuration and nothing else.
#              With `myparcelle.ciHost.registrar.enable` (./myparcelle-ci-registrar.nix;
#              off on every host) there is no token: dev-01's registrar mints
#              (and deletes) the registrations over SSH with the host's own
#              generated key, the verbs `mint NAME`, `find NAME`, `list` and `delete ID`.
#   labels     slots 1–4 of every CI host carry (a host whose registry entry sets
#              `ciHeavySlots` runs slots 1 to that count instead; ci-03 runs 1–3)
#              `self-hosted linux x64 ci-01 ci-01-heavy ci-01-small ci-shared ci-01-host`.
#              These name the dedicated CI pool, not a machine: ci-02 registers
#              the same labels, so every route that names them takes either
#              host with no workflow change. PR and merge-group jobs can use any
#              available slot. Labels select capacity, never privilege. Names
#              are `<host>-<slot>-<epoch>` (`ci-01-3-…`, `ci-02-3-…`).
#              A fifth runner (slot 5) carries
#              `self-hosted linux x64 ci-01-light ci-01-host`: capped at 0.5 CPU and
#              1 GiB, no engine, for the tiny jobs that would otherwise queue
#              behind four heavy ones. It has no `ci-01` label, so no gate or
#              heavy route reaches it.
#              A sixth runner (slot 6) carries
#              `self-hosted linux x64 ci-untrusted-light`: capped at 0.5 CPU and
#              512 MiB, no engine, for short jobs whose workflow file may come
#              from any ref (the dispatch runner planners). It carries no
#              `ci-01*` label, so no pool or protected route reaches it, and
#              those jobs neither take slot 5 from protected work nor go hosted.
#   compare    slots 1 and 2 also carry `ci-compare`. The advisory visual compare
#              of myParcelle requests it (repository variable CI_RUNS_ON_COMPARE,
#              set by `bun run ci:compare-route -- on` once both slots list the
#              label), so at most two compares per host run at once while every
#              slot still takes every other job: capped by placement, nothing idles.
#   build     slot 4 also carries `ci-01-production-image` for the release image
#              build, so either host can build a release image. A host
#              registered with fewer than four heavy slots has no slot 4 and so
#              does not carry the label; the other hosts still do.
#   release    a slot that may (1-3, never the production-image slot, at most the
#   first      heavy slots less one per host) registers its next runner with
#              `self-hosted linux x64 ci-shared ci-release-first` and the name
#              `<host>-<slot>-rf-<epoch>`, so only the release qualification's pool
#              jobs fit it, when ./myparcelle-ci-release-signal.nix says queued
#              release jobs have no idle runner; any doubt registers normally. The
#              host's mode is `off` unless fleet/ci-release-first.nix says
#              otherwise (docs/hosts.md § CI host release-first runners).
#   image      the public image myParcelle publishes, pinned by digest like
#              every other input of this repository (Chromium, Firefox and
#              WebKit included). To follow a new image, bump `runnerImage` from
#              `bun deploy/ci-runner-image/image.ts digest` in a myParcelle checkout.
#
# Sizing (a starting point, tuned from the queue's real load). The machine has
# 12 shared vCPUs and 32 GiB; about 3 GiB stay with the host (kernel, sshd, the
# mirror, a deployment's Nix evaluation), so the account's slice is held to
# 29 GiB. Keep all four slots eligible for ordinary jobs: a fixed large/small
# split queued browser jobs ~18 minutes behind two large slots while the small ones idled.
# Each slot's engine (DinD) has a 2.5 GiB limit (Keycloak peaked at 2.16 GiB),
# except slot 4, whose release image build can use 6 GiB. The runner containers
# deliberately have NO memory limit, as on dev-01: the application under test reads its cgroup's memory.max and
# refuses heavy document work near it, and counts page cache. With a 4 GiB
# runner limit its `bun` lane failed (plu-admin-questions-documents,
# cgroupBytes 2.9 GB) though nothing was OOM-killed; with 2.5 GiB the types
# lane was OOM-killed (exit 137). The trade-off: no per-runner memory wall. A
# runaway job can take memory from the other slots up to the account slice's
# 29 GiB, never the host's 3 GiB reserve. Four browser runners at about 3.3 GiB
# each, all four engine limits (three at 2.5 GiB, slot 4 at 6 GiB), the light
# slot's 1 GiB and the untrusted light slot's 0.5 GiB total about 28.2 GiB. A
# host registered with three heavy slots (`ciHeavySlots = 3`, slot 4 dropped)
# totals about 18.9 GiB: three runners, three 2.5 GiB engines and the two light
# slots.
# Slots are not CPU-pinned: cgroup weight shares the account's 12-core quota
# (CPU weight 50 favours the host's own services under contention). Without an
# affinity mask every job would see 12 CPUs and size its workers (myParcelle's
# GATE_CORES, else availableParallelism) for all of them, so each runner gets
# GATE_CORES=3 (`gateCores` below): four jobs then budget 12 cores together. A
# three-slot host keeps GATE_CORES=3, so its three jobs budget 9 of the 12
# cores and leave the rest to the host and the light slots. Counts
# and the budget remain a starting point to tune.
#
# Priority: when a heavy slot's runner receives its job, the slot sets the CPU
# weight of the job's two containers from the job message the runner logs
# before any step runs (`myparcelle-ci-job-weight.sh`): 200 for the release's
# full check, 25 for advisory and on-request work, 100 for the rest. A weight
# decides who slows down when the four slots want more than the quota; it
# never caps a job on a quiet host.
#
# Isolation: each slot has its own network and no shared host-writable mount.
# Jobs use GitHub Actions' ref-scoped cache, not a host browser-build store.
#
# Network: jobs reach the public internet only (nftables table below); the CI
# hosts are not on the fleet overlay at all.
#
# Each fresh engine uses a public Docker Hub mirror. There is no shared
# on-host registry cache or Bun generation.
{
  config,
  host,
  hostId,
  lib,
  machineDirectory,
  pkgs,
  ...
}:
let
  machineAddress = import (machineDirectory + "/address.nix");
  # Every CI host's own uplink, this one included: a job reaches no CI host.
  ciHostAddresses = map (ciHost: import (../../fleet/machines + "/${ciHost}/address.nix")) (
    import ../../fleet/ci-hosts.nix
  );
  # dev-01's uplink: a job reaches its web hosts, never its sshd (egress table below).
  devAddress = import ../../fleet/machines/dev-01/address.nix;
  user = "myparcelle-ci";
  uid = 940;
  home = "/var/lib/${user}";
  runtimeDir = "/run/user/${toString uid}";
  dockerHost = "unix://${runtimeDir}/docker.sock";
  docker = config.virtualisation.docker.rootless.package;

  repository = "tyrode-dev/myParcelle";
  # The slots and their labels: shared with dev-01's registrar broker.
  slots = import ./myparcelle-ci-slots.nix { inherit lib host hostId; };
  inherit (slots) productionImageSlot lightSlots slotNumbers;
  engineMemory = slot: if slot == productionImageSlot then "6g" else "2560m";
  gateCores = 3;
  registrar = config.myparcelle.ciHost.registrar;

  # Release-first registration (docs/hosts.md): the labels and slots come from the
  # shared slot lists, with the per-host cap one fewer than the heavy slots so a
  # host always keeps a normal one.
  releaseFirst = config.myparcelle.ciHost.releaseFirst;
  inherit (slots) releaseFirstLabels releaseFirstSlots heavySlotNumbers;
  releaseFirstCap = lib.length heavySlotNumbers - 1;
  # What a normal heavy slot can take, over all slots: the labels a host-bound job of a qualification fits.
  releaseNormalLabels = lib.unique (lib.concatMap slots.slotLabels heavySlotNumbers);

  # Root-only, placed by sops-nix from the clan var below.
  tokenFile = "/run/secrets/vars/myparcelle-ci-github-token/token";
  reported = config.clan.core.vars.generators.myparcelle-ci-github-token.files."token".path;

  # ci-01's release reads use their own SSH identity and a pinned dev-01,
  # independently of where the slots register their runners.
  releaseRead = hostId == "ci-01" && releaseFirst.readAccess;
  readKeyFile = "/run/secrets/vars/myparcelle-ci-release-read/private-key";
  readKeyReported =
    config.clan.core.vars.generators.myparcelle-ci-release-read.files.private-key.path;
  readHost = "dev-01.${devAddress.domain}";
  readClient = import ./myparcelle-ci-release-read-command.nix {
    inherit pkgs lib;
    host = readHost;
    keyFile = readKeyFile;
    knownHosts = pkgs.writeText "myparcelle-ci-release-read-known-hosts" (
      "${readHost} " + builtins.readFile ../../fleet/machines/dev-01/ssh-host-ed25519.pub
    );
  };

  # The admission drain (see the unit comment below and docs/hosts.md). Its flag
  # sits in a root-owned directory of its own: the CI account's home is
  # /var/lib/myparcelle-ci, and a job must not be able to lift the drain.
  drainFlag = "/var/lib/myparcelle-ci-drain/drain";
  drain = import ./myparcelle-ci-drain.nix (
    {
      inherit pkgs repository;
      flag = drainFlag;
      slots = slotNumbers;
      runnerLog = lib.getExe runnerLog;
    }
    // (
      if registrar.enable then
        { registrar = { inherit (registrar) command keyFile; }; }
      else
        { inherit tokenFile; }
    )
  );

  # Release-first registration (see the header and docs/hosts.md): the helper
  # decides at mint time and removes a surplus idle release-first runner. Every
  # host carries it; `off` (the default) answers without reading anything.
  releaseStateDirectory = "/var/lib/myparcelle-ci-release-first";
  releaseSignal = import ./myparcelle-ci-release-signal.nix {
    inherit pkgs repository drainFlag;
    # Never consult a leftover registration token after a switch to the registrar.
    tokenFile = if registrar.enable then null else tokenFile;
    host = hostId;
    inherit (releaseFirst) mode assignment readCommand;
    switchable = releaseFirstSlots;
    cap = releaseFirstCap;
    queueLabels = releaseFirstLabels;
    normalLabels = releaseNormalLabels;
    stateDirectory = releaseStateDirectory;
    runnerLog = lib.getExe runnerLog;
  };
  releaseSignalCommand = "${releaseSignal}/libexec/atyrode/myparcelle-ci-release-signal";

  # A distinct user-defined bridge for each slot: a heavy slot's runner/engine
  # pair, or a light slot's one container. Traffic between containers on one
  # bridge never meets the egress table, so no two slots may share one.
  slotNetwork = slot: "myparcelle-ci-${toString slot}";
  leaseFile = slot: "/var/lib/myparcelle-ci-slot-${toString slot}/lease";

  inherit (import ./myparcelle-ci-images.nix) runnerImage dindImage;
  innerDaemonConfig = builtins.toJSON {
    ipv6 = false;
    ip6tables = false;
    registry-mirrors = [ "https://mirror.gcr.io" ];
  };

  dockerEnvironment = [
    "DOCKER_HOST=${dockerHost}"
    "XDG_RUNTIME_DIR=${runtimeDir}"
    "HOME=${home}"
  ];

  # With the registrar (./myparcelle-ci-registrar.nix) the host holds no token: its slots mint and forget through
  # dev-01 (./myparcelle-ci-registrar-mint.nix says how); the label list the unit passes is not sent.
  registrarMint = import ./myparcelle-ci-registrar-mint.nix {
    inherit hostId;
    inherit (registrar) command;
    releaseSignal = releaseSignalCommand;
    flag = drainFlag;
    sleep = lib.getExe' pkgs.coreutils "sleep";
  };
  registrarForget = ''
    id_file="$RUNTIME_DIRECTORY/runner-id"
    [[ -s $id_file ]] || exit 0
    id=$(<"$id_file")
    ${registrar.command} delete "$id" >/dev/null || true
  '';

  # Root owns the slot's runtime directory. Only the single-use configuration
  # leaves it, on the downgraded job process's stdin. The token reaches curl
  # on stdin, never argv or the environment.
  tokenMintRunner = pkgs.writeShellApplication {
    name = "myparcelle-ci-mint-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      slot=$1
      release_labels=$2
      normal_labels=$3
      [[ -s ${tokenFile} ]] || {
        echo "myparcelle-ci: ${tokenFile} is not placed; the runner waits for it" >&2
        exit 1
      }
      labels=$normal_labels
      suffix=
      # A slot that may register release-first asks the helper, which answers
      # `normal` on any doubt or error (and always, in mode off).
      if [[ $release_labels != - && $(${releaseSignalCommand} decide "$slot") == release ]]; then
        labels=$release_labels
        suffix=-rf
      fi
      body=$(jq -cn --arg name "${hostId}-$slot$suffix-$(date +%s)" --argjson labels "$labels" \
        '{name: $name, runner_group_id: 1, labels: $labels, work_folder: "_work"}')
      umask 077
      response=$(printf 'Authorization: Bearer %s\n' "$(<${tokenFile})" |
        curl -q --silent --show-error --fail --max-time 30 -H @- \
          -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
          --data "$body" https://api.github.com/repos/${repository}/actions/runners/generate-jitconfig)
      jq -er '.runner.id | select(type == "number" and . > 0 and floor == .)' \
        <<<"$response" >"$RUNTIME_DIRECTORY/runner-id"
      jq -er '.encoded_jit_config | strings | select(test("^[A-Za-z0-9+/=]+$"))' \
        <<<"$response" >"$RUNTIME_DIRECTORY/jitconfig"
    '';
  };

  # Root, after the unit stops: a runner minted but never connected is removed
  # rather than left offline. A runner that ran its job is already gone, and
  # the 404 is expected.
  tokenForgetRunner = pkgs.writeShellApplication {
    name = "myparcelle-ci-forget-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
    ];
    text = ''
      id_file="$RUNTIME_DIRECTORY/runner-id"
      [[ -s $id_file && -s ${tokenFile} ]] || exit 0
      id=$(<"$id_file")
      printf 'Authorization: Bearer %s\n' "$(<${tokenFile})" |
        curl -q --silent --output /dev/null --max-time 30 -H @- -X DELETE \
          -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
          "https://api.github.com/repos/${repository}/actions/runners/$id" || true
    '';
  };

  registrarMintRunner = pkgs.writeShellApplication {
    name = "myparcelle-ci-mint-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = registrarMint;
  };
  registrarForgetRunner = pkgs.writeShellApplication {
    name = "myparcelle-ci-forget-runner";
    runtimeInputs = [ pkgs.coreutils ];
    text = registrarForget;
  };
  mintRunner = if registrar.enable then registrarMintRunner else tokenMintRunner;
  forgetRunner = if registrar.enable then registrarForgetRunner else tokenForgetRunner;

  removeJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-remove-job";
    runtimeInputs = [
      docker
      pkgs.gnugrep
    ];
    text = ''
      name=myparcelle-ci-runner-$1
      docker rm --force --volumes "$name" "$name-engine" >/dev/null 2>&1 || true
      docker volume rm --force "$name-work" "$name-socket" "$name-data" >/dev/null 2>&1 || true

      # Absence must be verified by a successful list, including when a
      # daemon outage made the remove calls above fail.
      containers=$(docker container ls --all --format '{{.Names}}')
      volumes=$(docker volume ls --format '{{.Name}}')
      if grep -Fxq -e "$name" -e "$name-engine" <<<"$containers" ||
         grep -Fxq -e "$name-work" -e "$name-socket" -e "$name-data" <<<"$volumes"; then
        echo "Job objects still present after teardown: $name" >&2
        exit 1
      fi
    '';
  };

  # A job's CPU weight class, read from its runner's log (header: Priority).
  jobWeight = pkgs.writeShellApplication {
    name = "myparcelle-ci-job-weight";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.jq
    ];
    text = builtins.readFile ./myparcelle-ci-job-weight.sh;
  };

  # The CI account: one job in fresh containers, then exit; systemd restarts
  # the unit, which mints the next runner.
  runJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-run-job";
    runtimeInputs = [
      docker
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      slot=$1
      engine_memory=$2
      network=$3
      name=myparcelle-ci-runner-$slot
      IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
      export ACTIONS_RUNNER_INPUT_JITCONFIG

      # The job's engine. Its socket, its image store and the job's workspace
      # are volumes; the socket and the workspace are mounted by both
      # containers at the same paths, so bind mounts a job asks the engine for
      # (compose files, build contexts) resolve to the same files.
      # No IPv6 egress beyond the job's own throwaway engine. The runner
      # shares this IPv4-only namespace, and RootlessKit has no IPv6. The
      # inner daemon defaults to IPv4-only; a job may still create its own
      # private IPv6 network inside its disposable engine.
      engine=$(docker run --detach --rm --privileged --name "$name-engine" --network "$network" \
        --memory="$engine_memory" --memory-swap="$engine_memory" \
        --sysctl net.ipv6.conf.all.disable_ipv6=1 \
        --sysctl net.ipv6.conf.default.disable_ipv6=1 \
        --env DOCKER_TLS_CERTDIR= \
        --volume "$name-socket:/var/run/engine" --volume "$name-work:/home/runner/_work" \
        --volume "$name-data:/var/lib/docker" \
        --entrypoint sh ${dindImage} -c \
        'mkdir -p /etc/docker && printf "%s\n" "$1" >/etc/docker/daemon.json && chown 1001:1001 /home/runner/_work &&
         exec dockerd-entrypoint.sh dockerd --config-file /etc/docker/daemon.json --host unix:///var/run/engine/docker.sock --group 123' \
        sh ${lib.escapeShellArg innerDaemonConfig})

      # The job's CPU weight, beside it: once the runner logs the job message,
      # both containers (and so every container in the job's engine) get the
      # class's weight. Both are bound by ID (the engine's from its start, the
      # runner's from --cidfile), never re-resolved by name. Reading stops at
      # the first message; a failure leaves the default weight and never
      # touches the job.
      cidfile=$XDG_RUNTIME_DIR/myparcelle-ci-runner-$slot.cid
      rm -f "$cidfile"
      trap 'rm -f "$cidfile"' EXIT
      weigh() {
        local runner="" id line weight class
        for _ in $(seq 120); do
          [[ -s $cidfile ]] && runner=$(<"$cidfile") && break
          sleep 1
        done
        [[ $runner =~ ^[0-9a-f]{64}$ && $engine =~ ^[0-9a-f]{64}$ ]] || return 0
        line=$(${lib.getExe jobWeight} < <(docker logs --follow "$runner" 2>&1)) || return 0
        [[ -n $line ]] || return 0
        read -r weight class <<<"$line"
        for id in "$runner" "$engine"; do
          if systemctl --user set-property --runtime "docker-$id.scope" "CPUWeight=$weight"; then
            echo "myparcelle-ci: slot $slot $class job: container ''${id:0:12} CPU weight $weight"
          else
            echo "myparcelle-ci: slot $slot $class job: could not set the CPU weight of container ''${id:0:12}" >&2
          fi
        done
      }
      weigh &

      # As root: the image's own entry gives the `runner` account its home and
      # waits up to 60 s for the engine, then drops to `runner`.
      docker run --rm --name "$name" --cidfile "$cidfile" --network "container:$name-engine" --user 0 \
        --env GATE_CORES=${toString gateCores} \
        --env ACTIONS_RUNNER_INPUT_JITCONFIG --env DOCKER_HOST=unix:///var/run/engine/docker.sock \
        --volume "$name-socket:/var/run/engine" --volume "$name-work:/home/runner/_work" \
        --entrypoint /usr/local/bin/myparcelle-ci-entry ${runnerImage} job
    '';
  };

  # A light runner: one container, capped, with no engine and no Docker socket,
  # alone on its slot's network.
  runLightJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-run-light-job";
    runtimeInputs = [ docker ];
    text = ''
      slot=$1
      memory=$2
      cpus=$3
      network=$4
      name=myparcelle-ci-runner-$slot
      IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
      export ACTIONS_RUNNER_INPUT_JITCONFIG
      docker run --rm --name "$name" --network "$network" --user 1001:1001 \
        --memory="$memory" --memory-swap="$memory" --cpus="$cpus" \
        --env HOME=/home/runner --env ACTIONS_RUNNER_INPUT_JITCONFIG \
        --volume "$name-work:/home/runner/_work" \
        --entrypoint /home/runner/run.sh ${runnerImage}
    '';
  };

  # Env and identity are dropped only for Docker calls and job startup. No
  # root helper reads a configuration file from the CI account's home.
  asCI =
    "${lib.getExe' pkgs.util-linux "setpriv"} --reuid=${user} --regid=${user} --clear-groups "
    + "${lib.getExe' pkgs.coreutils "env"} -i ${lib.escapeShellArgs dockerEnvironment}";

  # Root's drain reads a slot's runner log through the CI account's engine, the
  # only one that holds the container. Bounded like verifyCleanup: a hung engine
  # makes the read fail (exit 124), which the drain treats as unreadable.
  runnerLog = pkgs.writeShellApplication {
    name = "myparcelle-ci-runner-log";
    text = ''
      exec ${lib.getExe' pkgs.coreutils "timeout"} --kill-after=5s 30s ${asCI} ${lib.getExe' docker "docker"} logs "myparcelle-ci-runner-$1" 2>&1
    '';
  };

  startJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-start-job";
    text = ''
      exec 3<"$RUNTIME_DIRECTORY/jitconfig"
      ${lib.getExe' pkgs.coreutils "rm"} "$RUNTIME_DIRECTORY/jitconfig"
      exec ${asCI} ${lib.getExe runJob} "$@" <&3 3<&-
    '';
  };

  startLightJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-start-light-job";
    text = ''
      exec 3<"$RUNTIME_DIRECTORY/jitconfig"
      ${lib.getExe' pkgs.coreutils "rm"} "$RUNTIME_DIRECTORY/jitconfig"
      exec ${asCI} ${lib.getExe runLightJob} "$@" <&3 3<&-
    '';
  };

  verifyCleanup = pkgs.writeShellApplication {
    name = "myparcelle-ci-verify-cleanup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      if timeout --kill-after=5s 45s ${asCI} ${lib.getExe removeJob} "$1"; then
        exit 0
      fi
      logger -p daemon.crit -t myparcelle-ci "${hostId} slot $1 quarantined: failed to verify container and volume cleanup; see runner unit journal"
      exit 1
    '';
  };

  reserveSlot = pkgs.writeShellApplication {
    name = "myparcelle-ci-reserve-slot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      # Reserve the on-disk directory entry before job state can exist. An
      # out-of-space failure during teardown then cannot lose quarantine.
      if ! touch "$STATE_DIRECTORY/lease" || ! sync "$STATE_DIRECTORY"; then
        logger -p daemon.crit -t myparcelle-ci "${hostId} slot $1 refused startup: could not persist the cleanup lease"
        exit 1
      fi
      ${lib.getExe verifyCleanup} "$1"
      # Stop must not clear the lease if the pre-start cleanup failed.
      touch "$RUNTIME_DIRECTORY/release-allowed"
    '';
  };

  stopJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-stop-job";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      [[ -e $RUNTIME_DIRECTORY/release-allowed ]] || exit 0
      trap '${lib.getExe forgetRunner}' EXIT
      ${lib.getExe verifyCleanup} "$@"
      rm "$STATE_DIRECTORY/lease"
    '';
  };

  prepare = pkgs.writeShellApplication {
    name = "myparcelle-ci-prepare";
    runtimeInputs = [
      docker
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      network=$1
      for _ in $(seq 60); do
        [[ -S ${runtimeDir}/docker.sock ]] && break
        sleep 1
      done
      docker network inspect "$network" >/dev/null 2>&1 || docker network create --ipv6=false "$network" >/dev/null
      # Serialize cold image pulls across slots. Each slot restarts on error,
      # rather than depending on a shared oneshot that can fail at boot.
      exec 9>${runtimeDir}/myparcelle-ci-image.lock
      flock 9
      for image in ${runnerImage} ${dindImage}; do
        docker image inspect "$image" >/dev/null 2>&1 || docker pull --quiet "$image" >/dev/null
      done
    '';
  };
  dockerUnit = "user@${toString uid}.service";
in
{
  imports = [
    ./myparcelle-ci-registrar.nix
    ./myparcelle-ci-release-first-options.nix
  ];

  myparcelle.ciHost.releaseFirst.readCommand =
    if releaseRead then "${readClient}/libexec/atyrode/myparcelle-ci-release-read" else null;

  assertions =
    lib.optionals (!registrar.enable) [
      {
        assertion = reported == "/no-such-path" || reported == tokenFile;
        message = "myparcelle-ci-host expects ${tokenFile}, but sops-nix places it at ${reported}";
      }
    ]
    ++ lib.optionals releaseRead [
      {
        assertion = readKeyReported == "/no-such-path" || readKeyReported == readKeyFile;
        message = "myparcelle-ci-host expects ${readKeyFile}, but sops-nix places it at ${readKeyReported}";
      }
    ]
    ++ [
      {
        assertion = !releaseFirst.readAccess || hostId == "ci-01";
        message = "myparcelle-ci-host: releaseFirst.readAccess is restricted to ci-01";
      }
      {
        assertion = releaseFirst.mode == "off" || releaseRead;
        message = "myparcelle-ci-host: releaseFirst.mode ${releaseFirst.mode} needs releaseFirst.readAccess";
      }
      {
        assertion = releaseFirst.mode == "off" || !registrar.enable;
        message = "myparcelle-ci-host: active release-first needs repository-level registration; the registrar does not provide fleet-wide runner inventory and removal to the helper";
      }
      {
        # Release-first runners must stay out of every route but the release pool's:
        # no ci-01* label (host-bound, heavy, small, production image) and no compare.
        assertion = lib.all (
          label: !(lib.hasPrefix "ci-01" label) && label != "ci-compare"
        ) releaseFirstLabels;
        message = "myparcelle-ci-host: the release-first labels must carry no ci-01* label and no ci-compare";
      }
      {
        assertion =
          releaseFirstCap >= 0
          && releaseFirstCap < lib.length heavySlotNumbers
          && releaseFirstCap <= lib.length releaseFirstSlots;
        message = "myparcelle-ci-host: the release-first cap must leave at least one normal heavy slot and fit the switchable slots (0 for a host with one heavy slot: it never switches)";
      }
    ];

  clan.core.vars.generators = lib.mkMerge [
    # Only the published half goes to dev-01's forced-command account.
    (lib.mkIf releaseRead {
      myparcelle-ci-release-read = {
        files.private-key = {
          secret = true;
          owner = "root";
          group = "root";
          mode = "0400";
        };
        files.public-key.secret = false;
        runtimeInputs = [ pkgs.openssh ];
        script = ''
          ssh-keygen -q -t ed25519 -N "" -C ci-read-${hostId} -f "$out/private-key"
          mv "$out/private-key.pub" "$out/public-key"
        '';
      };
    })

    # Per machine and prompted, never shared or minted: GitHub issues the token.
    (lib.mkIf (!registrar.enable) {
      myparcelle-ci-github-token = {
        prompts."token" = {
          description = "the GitHub token that mints ${hostId}'s runner registrations (fine-grained, tyrode-dev/myParcelle only, Administration: write)";
          type = "hidden";
        };

        files."token" = {
          secret = true;
          owner = "root";
          group = "root";
          mode = "0400";
        };

        # One line of the token alphabet; a header, a JSON envelope or an empty
        # paste is refused without being quoted.
        script = ''
          token=$(tr -d '\n' <"$prompts/token")
          [[ "$token" =~ ^[A-Za-z0-9_]{20,}$ ]] ||
            { echo "myparcelle-ci-github-token: token is not a GitHub token" >&2; exit 1; }
          printf '%s\n' "$token" >"$out/token"
        '';
      };
    })
  ];

  # The emergency flag `off` (the helper's, docs/hosts.md) sits here, away from the CI account's home.
  systemd.tmpfiles.rules = [ "d ${releaseStateDirectory} 0700 root root -" ];

  # Run as root. The operator reads `status` at a fixed root-owned path, never on PATH.
  environment.etc."myparcelle-ci/release-signal".source = releaseSignalCommand;

  # Egress of everything the CI account's engine does for a job (the rootless
  # engine's own userspace networking emits it as this uid) is public
  # internet only: private ranges, carrier-grade NAT, link-local (the
  # hosting metadata endpoint included) and their IPv6 equivalents are
  # refused, and so are the public addresses of every CI host, this one
  # included (no route from a job to any CI host's sshd or to a sibling's
  # jobs). dev-01's public address stays reachable on everything but its
  # sshd: it serves public web hosts, and a job looping failed logins on port
  # 22 would get this host's own address refused by sshd's per-source
  # penalties, the address a host-side SSH client of dev-01 (runner
  # registrar or release reads) shares with the jobs. Loopback is left
  # alone: the engine's resolver may be there, and the rootless engine already
  # hides the host's loopback from containers.
  networking.nftables = {
    enable = true;
    tables.myparcelle-ci-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid ${toString uid} ip daddr { ${
            lib.concatStringsSep ", " (machineAddress.blockedJobIPv4 ++ map (a: a.ipv4) ciHostAddresses)
          } } counter reject
          meta skuid ${toString uid} ip6 daddr { ${
            lib.concatStringsSep ", " (machineAddress.blockedJobIPv6 ++ map (a: a.ipv6) ciHostAddresses)
          } } counter reject
          meta skuid ${toString uid} ip daddr ${devAddress.ipv4} tcp dport 22 counter reject
          meta skuid ${toString uid} ip6 daddr ${devAddress.ipv6} tcp dport 22 counter reject
        }
      '';
    };
  };

  # Run as root (the operator reaches a CI host as root over SSH; no sudo or
  # polkit rule grants it to anyone else). A helper under libexec/atyrode at a
  # fixed root-owned path, never on PATH.
  environment.etc."myparcelle-ci/drain".source = "${drain}/libexec/atyrode/myparcelle-ci-drain";

  users = {
    groups.${user}.gid = uid;
    users.${user} = {
      inherit uid home;
      group = user;
      isSystemUser = true;
      createHome = true;
      homeMode = "700";
      # A user manager for the account's rootless Docker engine, with no login.
      linger = true;
      subUidRanges = [
        {
          startUid = 200000;
          count = 65536;
        }
      ];
      subGidRanges = [
        {
          startGid = 200000;
          count = 65536;
        }
      ];
    };
  };

  systemd = {
    # The whole CI account (its engine and every job in it) is held under
    # this, whatever the per-job limits add up to.
    slices."user-${toString uid}" = {
      overrideStrategy = "asDropin";
      sliceConfig = {
        MemoryHigh = "28G";
        MemoryMax = "29G";
        CPUQuota = "1200%";
        CPUWeight = 50;
      };
    };

    services = {
      # Rootless Docker applies --memory only to controllers its user
      # manager was delegated.
      "user@${toString uid}" = {
        overrideStrategy = "asDropin";
        serviceConfig.Delegate = "cpu io memory pids";
      };
    }
    // lib.listToAttrs (
      map (
        slot:
        let
          light = lightSlots.${toString slot} or null;
        in
        lib.nameValuePair "myparcelle-ci-runner-${toString slot}" {
          description = "myParcelle CI runner ${hostId}-${toString slot} (one job, then re-registers)";
          after = [
            "network-online.target"
            "nftables.service"
            dockerUnit
          ];
          wants = [ "network-online.target" ];
          requires = [
            dockerUnit
            "nftables.service"
          ];
          wantedBy = [ "multi-user.target" ];
          # No slot restarts on a switch. A restart would kill the job the unit is running, and every slot is ephemeral:
          # systemd reloads the changed definition, and each slot mints its new labels, image and limits at its next
          # one-job restart (one job, de-register, restart). Cost: a change reaches a slot when its running job ends, and an
          # idle slot keeps its old registration until it takes a job. A change that must apply at once (a limit, a
          # security fix) uses `/etc/myparcelle-ci/drain on`, wait, apply, then `off` (docs/hosts.md); a manual
          # restart while the drain flag is set is skipped and leaves the slot down.
          restartIfChanged = false;
          # An unverified teardown leaves the durable lease in place. The
          # operator checks job state before releasing the slot again.
          # Both the lease and the drain flag are named here for boot and manual starts.
          # systemd tests Condition*= only on a start from inactive, never on a Restart=
          # restart (that start begins in auto-restart-queued, an activating state), so both
          # gates are enforced again by the ExecCondition list below, which runs on every
          # start and whose skip Restart=always does not retry.
          unitConfig.ConditionPathExists = [
            "!${leaseFile slot}"
            "!${drainFlag}"
          ];
          # Waiting for the token, or for GitHub, retries forever.
          startLimitIntervalSec = 0;
          serviceConfig = {
            Environment = [ "HOME=/root" ];
            RuntimeDirectory = "myparcelle-ci-runner-${toString slot}";
            RuntimeDirectoryMode = "0700";
            StateDirectory = "myparcelle-ci-slot-${toString slot}";
            StateDirectoryMode = "0700";
            # Every start, the restart after a job too: a leased slot (unverified teardown) or a
            # drained host skips it before ExecStartPre can mint a registration. A skip is not a
            # failure, and Restart=always does not restart a unit its ExecCondition skipped.
            ExecCondition = [
              "${lib.getExe' pkgs.coreutils "test"} ! -e ${leaseFile slot}"
              "${lib.getExe' pkgs.coreutils "test"} ! -e ${drainFlag}"
            ];
            ExecStartPre = [
              "${asCI} ${lib.getExe prepare} ${slotNetwork slot}"
              "${lib.getExe reserveSlot} ${toString slot}"
              "${lib.getExe mintRunner} ${toString slot} ${
                lib.escapeShellArg (
                  if light != null || !(lib.elem slot releaseFirstSlots) then
                    "-"
                  else
                    builtins.toJSON releaseFirstLabels
                )
              } ${lib.escapeShellArg (builtins.toJSON (slots.runnerLabels slot))}"
            ];
            ExecStart =
              if light != null then
                "${lib.getExe startLightJob} ${toString slot} ${light.memory} ${light.cpus} ${slotNetwork slot}"
              else
                "${lib.getExe startJob} ${toString slot} ${engineMemory slot} ${slotNetwork slot}";
            ExecStopPost = [
              "${lib.getExe stopJob} ${toString slot}"
              "${releaseSignalCommand} disarm ${toString slot}"
            ];
            Restart = "always";
            RestartSec = 5;
            TimeoutStartSec = "20min";
            # A job's own ceiling is the workflow's timeout-minutes.
            TimeoutStopSec = 90;
            # Not ProtectHome: it would hide /run/user, the engine's socket.
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        }
      ) slotNumbers
    );
  };
}
