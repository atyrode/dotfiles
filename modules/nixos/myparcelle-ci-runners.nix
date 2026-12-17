# Self-hosted GitHub Actions operations runners for myParcelle on dev-01
# (myParcelle's deploy/README.md § CI runners).
#
# Deployment and preview jobs run under a dedicated account:
#
#   user       `myparcelle-ci`, a system account with its own home under
#              /var/lib and its own rootless Docker engine; no wheel, no
#              docker group, no SSH login, no access to /home.
#   isolation  every job runs in a fresh pair of containers in that engine: a
#              Docker-in-Docker daemon (the job's own engine, for `services:`,
#              buildx and compose) and the upstream actions/runner image
#              sharing its network namespace, so every job has its own
#              loopback and ports. Both are deleted with their volumes when
#              the job ends; the next job starts from the images again.
#              Each slot's engine is on its own Docker bridge.
#   ephemeral  each start mints a just-in-time runner configuration: one
#              runner, one job, then it de-registers and the unit restarts.
#   credential the long-lived GitHub token that mints those configurations is
#              a root-only file the operator places (a fine-grained token on
#              the one repository, Administration: write). Only root's
#              ExecStartPre reads it; the CI account receives the single-use
#              runner configuration and nothing else.
#   limits     each job's containers are capped (CPU, memory), and the CI
#              account's whole slice is capped below what dev, Keycloak and
#              the agents need.
#   routing    deployment and preview jobs run on these runners.
#              PR checks and merge-queue jobs go to ci-01 instead.
#
# Docker Hub limits anonymous pulls per address, and every job's engine starts
# empty, so each engine pulls Docker Hub images through mirror.gcr.io, as on
# ci-01. There is no mirror service on this host.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "myparcelle-ci";
  uid = 940;
  home = "/var/lib/${user}";
  runtimeDir = "/run/user/${toString uid}";
  dockerHost = "unix://${runtimeDir}/docker.sock";
  docker = config.virtualisation.docker.rootless.package;

  repository = "tyrode-dev/myParcelle";
  slots = lib.imap1 (slot: network: { inherit slot network; }) [
    "myparcelle-ci"
    "myparcelle-ci-2"
  ];
  labels = [
    "self-hosted"
    "linux"
    "x64"
    "dev-01"
    "dev-01-ops"
  ];
  # Preview builds select slot 1 so they cannot occupy both operations slots.
  slotLabels = slot: labels ++ lib.optional (slot == 1) "dev-01-ops-build";
  # Root-only; the operator places it, nothing in this repository holds it.
  tokenDirectory = "/var/lib/myparcelle-ci-runners";
  tokenFile = "${tokenDirectory}/github-token";
  runnerBase = "ghcr.io/actions/actions-runner:2.338.2@sha256:6d0b2d80d80f143f77dcb676e50920100bbb547e39e883454d57f45ab8c31300";
  composeBin = "docker/compose-bin:v2.40.3@sha256:e39da8206cc48c6e2c99ce371935eef9d7eff7db600a993fd357de8b75621edf";
  dindImage = "docker:28.5.2-dind@sha256:2a232a42256f70d78e3cc5d2b5d6b3276710a0de0596c145f627ecfae90282ac";

  # The upstream runner image plus what GitHub's hosted Ubuntu image gives the
  # workflows and the runner image lacks: Compose, gh, Node on PATH, and
  # Playwright's Chromium with its libraries. The browser lives at
  # PLAYWRIGHT_BROWSERS_PATH, owned by the runner user, so a job's
  # `playwright install --with-deps chromium` finds it present instead of
  # restoring ~170 MB from the Actions cache in every browser lane; a version
  # myParcelle's bun.lock moves to is downloaded by the job until this pin
  # follows it.
  dockerfile = pkgs.writeText "myparcelle-ci-runner.Dockerfile" ''
    FROM ${runnerBase}
    USER root
    ENV PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
    COPY --from=${composeBin} /docker-compose /usr/local/lib/docker/cli-plugins/docker-compose
    RUN apt-get update \
     && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
          gh xz-utils zstd openssh-client \
     && ln -s /home/runner/externals/node24/bin/node /usr/local/bin/node \
     && ln -s /home/runner/externals/node24/bin/npm /usr/local/bin/npm \
     && ln -s /home/runner/externals/node24/bin/npx /usr/local/bin/npx \
     && npx --yes playwright@1.60.0 install --with-deps chromium \
     && chown -R runner:runner /ms-playwright \
     && rm -rf /var/lib/apt/lists/* /root/.npm \
     && install -d -o runner -g runner /home/runner/_work
    USER runner
  '';
  runnerImage = "localhost/myparcelle-ci-runner:${builtins.substring 0 12 (baseNameOf dockerfile)}";

  # The runner container holds the job's processes, and the engine holds its
  # services. Both are capped per slot and also share the account slice below.
  runnerLimits = [
    "--cpus=2"
    "--memory=1536m"
    "--memory-swap=1536m"
  ];
  engineLimits = [
    "--cpus=2"
    "--memory=1g"
    "--memory-swap=1g"
  ];

  dockerEnvironment = [
    "DOCKER_HOST=${dockerHost}"
    "XDG_RUNTIME_DIR=${runtimeDir}"
    "HOME=${home}"
  ];

  # Root: reads the operator's token and leaves one runner's configuration,
  # readable by the CI account only, in the unit's runtime directory. The
  # token reaches curl on stdin, never argv or the environment.
  mintRunner = pkgs.writeShellApplication {
    name = "myparcelle-ci-mint-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      slot=$1
      labels=$2
      name=dev-01-ops-$slot-$(date +%s)
      [[ -s ${tokenFile} ]] || {
        echo "myparcelle-ci: ${tokenFile} is not placed; the runner waits for it" >&2
        exit 1
      }
      body=$(jq -cn --arg name "$name" --argjson labels "$labels" \
        '{name: $name, runner_group_id: 1, labels: $labels, work_folder: "_work"}')
      umask 077
      response=$(printf 'Authorization: Bearer %s\n' "$(<${tokenFile})" |
        curl --silent --show-error --fail-with-body --max-time 30 -H @- \
          -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
          --data "$body" https://api.github.com/repos/${repository}/actions/runners/generate-jitconfig)
      jq -er .encoded_jit_config <<<"$response" >"$RUNTIME_DIRECTORY/jitconfig"
      jq -er .runner.id <<<"$response" >"$RUNTIME_DIRECTORY/runner-id"
      chown ${user}: "$RUNTIME_DIRECTORY/jitconfig"
      printf 'Registered runner %s with labels %s\n' "$name" "$labels"
    '';
  };

  # Root, after the unit stops: a runner minted but never connected (the unit
  # stopped or failed before its job) is removed rather than left offline.
  # A runner that ran its job is already gone, and the 404 is expected.
  forgetRunner = pkgs.writeShellApplication {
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
        curl --silent --output /dev/null --max-time 30 -H @- -X DELETE \
          -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
          "https://api.github.com/repos/${repository}/actions/runners/$id" || true
    '';
  };

  removeJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-remove-job";
    runtimeInputs = [ docker ];
    text = ''
      name=myparcelle-ci-runner-$1
      docker rm --force --volumes "$name" "$name-engine" >/dev/null 2>&1 || true
      docker volume rm --force "$name-work" "$name-socket" >/dev/null 2>&1 || true
    '';
  };

  # The CI account: one job in fresh containers, then exit; systemd restarts
  # the unit, which mints the next runner.
  runJob = pkgs.writeShellApplication {
    name = "myparcelle-ci-run-job";
    runtimeInputs = [
      docker
      pkgs.coreutils
      removeJob
    ];
    text = ''
      slot=$1
      network=$2
      name=myparcelle-ci-runner-$slot
      ACTIONS_RUNNER_INPUT_JITCONFIG=$(<"$RUNTIME_DIRECTORY/jitconfig")
      export ACTIONS_RUNNER_INPUT_JITCONFIG
      rm -f "$RUNTIME_DIRECTORY/jitconfig"
      myparcelle-ci-remove-job "$slot"
      trap 'myparcelle-ci-remove-job "$slot"' EXIT

      # The job's engine. Its socket and the job's workspace are volumes both
      # containers mount at the same paths, so bind mounts a job asks the
      # engine for (compose files, build contexts) resolve to the same files.
      docker run --detach --rm --privileged --name "$name-engine" --network "$network" \
        ${lib.escapeShellArgs engineLimits} \
        --env DOCKER_TLS_CERTDIR= \
        --volume "$name-socket:/var/run/engine" --volume "$name-work:/home/runner/_work" \
        --entrypoint sh ${dindImage} -c \
        'chown 1001:1001 /home/runner/_work && exec dockerd-entrypoint.sh dockerd --host unix:///var/run/engine/docker.sock --group 123 --registry-mirror https://mirror.gcr.io' \
        >/dev/null

      docker run --rm --name "$name" --network "container:$name-engine" \
        ${lib.escapeShellArgs runnerLimits} \
        --env ACTIONS_RUNNER_INPUT_JITCONFIG --env DOCKER_HOST=unix:///var/run/engine/docker.sock \
        --volume "$name-socket:/var/run/engine" --volume "$name-work:/home/runner/_work" \
        --entrypoint bash ${runnerImage} -c \
        'for _ in $(seq 60); do docker version >/dev/null 2>&1 && exec /home/runner/run.sh; sleep 1; done; echo "the job engine did not start" >&2; exit 1'
    '';
  };

  prepare = pkgs.writeShellApplication {
    name = "myparcelle-ci-prepare";
    runtimeInputs = [ docker ];
    text = ''
      for network in ${lib.escapeShellArgs (map (slot: slot.network) slots)}; do
        docker network inspect "$network" >/dev/null 2>&1 || docker network create "$network" >/dev/null
      done
      docker image inspect ${runnerImage} >/dev/null 2>&1 ||
        docker build --pull --tag ${runnerImage} - <${dockerfile}
    '';
  };

  dockerUnit = "user@${toString uid}.service";
in
{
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
    tmpfiles.rules = [ "d ${tokenDirectory} 0700 root root - -" ];

    # Budget 2 CPUs and 3 GiB per slot in the shared account slice so a preview
    # build and an operations job can run together. The half CPU weight yields
    # to dev, Keycloak and the agents under contention.
    slices."user-${toString uid}" = {
      overrideStrategy = "asDropin";
      sliceConfig = {
        MemoryHigh = "5800M";
        MemoryMax = "6G";
        CPUQuota = "400%";
        CPUWeight = 50;
      };
    };

    services = {
      myparcelle-ci-prepare = {
        description = "myParcelle CI runner image and network";
        after = [ dockerUnit ];
        requires = [ dockerUnit ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = user;
          Group = user;
          Environment = dockerEnvironment;
          ExecStartPre = "${pkgs.bash}/bin/bash -c 'for _ in $(seq 60); do [ -S ${runtimeDir}/docker.sock ] && exit 0; sleep 1; done; exit 1'";
          ExecStart = lib.getExe prepare;
          TimeoutStartSec = "20min";
        };
      };
    }
    // lib.listToAttrs (
      map (
        { slot, network }:
        lib.nameValuePair "myparcelle-ci-runner-${toString slot}" {
          description = "myParcelle CI runner ${toString slot} (one job, then re-registers)";
          after = [
            "network-online.target"
            "myparcelle-ci-prepare.service"
          ];
          wants = [ "network-online.target" ];
          requires = [ "myparcelle-ci-prepare.service" ];
          wantedBy = [ "multi-user.target" ];
          # The slots themselves do not restart on a switch: these slots run the production deploy and the preview
          # jobs, and a restart would kill the job a slot is running. systemd reloads the changed definition, and
          # each slot mints its new registration at its next one-job restart. Cost: an idle slot keeps its old
          # registration until it takes a job. A change that must reach the slots at once restarts each idle slot
          # by hand, in a quiet window (see docs/hosts.md).
          # This holds for a change to the slot units alone. Both slots `Require` myparcelle-ci-prepare, which keeps
          # the default restartIfChanged: a change to it (the runner image, the slot networks) restarts it, and
          # its stop stops both slots, killing a running deploy. Such a change needs a no-deploy, no-preview window.
          restartIfChanged = false;
          # Waiting for the token file, or for GitHub, retries forever.
          startLimitIntervalSec = 0;
          serviceConfig = {
            User = user;
            Group = user;
            Environment = dockerEnvironment;
            RuntimeDirectory = "myparcelle-ci-runner-${toString slot}";
            RuntimeDirectoryMode = "0700";
            ExecStartPre = "+${lib.getExe mintRunner} ${toString slot} ${lib.escapeShellArg (builtins.toJSON (slotLabels slot))}";
            ExecStart = "${lib.getExe runJob} ${toString slot} ${lib.escapeShellArg network}";
            ExecStopPost = [
              "${lib.getExe removeJob} ${toString slot}"
              "+${lib.getExe forgetRunner}"
            ];
            Restart = "always";
            RestartSec = 5;
            # A job's own ceiling is the workflow's timeout-minutes.
            TimeoutStopSec = 90;
            # Not ProtectHome: it would hide /run/user, the engine's socket.
            # /home/alex is mode 700 to this account in any case.
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        }
      ) slots
    );
  };
}
