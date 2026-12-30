{
  atyrode,
  pkgs,
  productionAtyrode,
  productionHost,
}:

let
  declared = (import ../../fleet/machines/wsl/address.nix).networkingMode;
  fixtures = import ../lib/atyrode-fixtures.nix { inherit pkgs; };
  liveTopology = import ../../fleet/tern-workspace.nix;
  withWindowsPublicKey =
    publicKey:
    liveTopology
    // {
      peers = liveTopology.peers // {
        windows = liveTopology.peers.windows // {
          inherit publicKey;
        };
      };
    };
  # Exercise enrollment pending independently of the fleet's registered peer.
  ternWorkspace = withWindowsPublicKey null;
  fixtureAtyrode = atyrode.override { inherit ternWorkspace; };
  developmentAtyrode = fixtureAtyrode.override { revision = "unknown"; };
  launcherAtyrode = fixtureAtyrode.override {
    revision = "1111111111111111111111111111111111111111";
  };
  targetPolicy = pkgs.writeText "candidate-personal-policy" ''
    # Candidate personal policy

    This fixture deliberately differs from the launcher's embedded policy.
  '';
  targetAtyrode =
    (fixtureAtyrode.override { revision = "feedfacefeedfacefeedfacefeedfacefeedface"; }).overrideAttrs
      (old: {
        installPhase =
          builtins.replaceStrings
            [ "${../../modules/home/agents/AGENTS.md}" ]
            [
              "${targetPolicy}"
            ]
            old.installPhase;
      });
  publishedKeyAtyrode = fixtureAtyrode.override {
    sopsDirectory = pkgs.writeTextDir "secrets/fixture-nixos-age.key/secret" "{}";
  };
  serviceGeneration =
    name: service: command:
    pkgs.runCommand "${name}-home-manager-generation" { } ''
      mkdir -p "$out/home-files/.config/systemd/user"
      printf '[Unit]\nDescription=Fixture 1.0\n[Service]\nExecStart=%s\n' '${command}' \
        > "$out/home-files/.config/systemd/user/${service}.service"
    '';
  ownerOld = serviceGeneration "owner-old" "docker" "/nix/store/fixture-docker-1.0/bin/dockerd --old";
  ownerNew = serviceGeneration "owner-new" "docker" "/nix/store/fixture-docker-1.0/bin/dockerd --new";
  scopedOld = serviceGeneration "scoped-old" "caddy" "/nix/store/fixture-caddy-1.0/bin/caddy --old";
  scopedNew = serviceGeneration "scoped-new" "caddy" "/nix/store/fixture-caddy-1.0/bin/caddy --new";
  olderFlake = pkgs.writeTextDir "flake.lock" (
    builtins.toJSON {
      root = "root";
      nodes = {
        root.inputs.nixpkgs = "nixpkgs";
        nixpkgs.locked = {
          rev = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
          lastModified = 1704067200;
        };
      };
    }
  );
  unknownCandidate = pkgs.runCommand "fixture-unknown-generation" { } ''mkdir "$out"'';
  # Another refusal alongside the protected restart: an unreadable owner claim.
  ownerUnknownNew = pkgs.runCommand "owner-unknown-new-home-manager-generation" { } ''
    cp -r ${ownerNew} "$out"
    chmod -R u+w "$out"
    printf '[Unit]\nX-Atyrode-SessionOwner=maybe\n[Service]\nExecStart=/nix/store/fixture-x/bin/x\n' \
      > "$out/home-files/.config/systemd/user/unreadable.service"
  '';
  contextCandidate = pkgs.runCommand "context-candidate-home-manager-generation" { } ''
    mkdir -p "$out/home-files/.config/systemd/user"
    ln -s ${targetAtyrode} "$out/home-path"
  '';
  # The interface of Home Manager's collision check, which an activation names
  # by its store path: the generation's files, then each file in them.
  collisionCheck = pkgs.writeText "check-link-targets.sh" ''
    files="$1"
    shift
    for source in "$@"; do
      target="$HOME/''${source#"$files"/}"
      backup="$target.$HOME_MANAGER_BACKUP_EXT"
      if [[ -e "$target" && -e "$backup" ]]; then
        echo "Existing file '$backup' would be clobbered by backing up '$target'" >&2
        failed=1
      fi
    done
    exit "''${failed:-0}"
  '';
  blockedCandidate = pkgs.runCommand "blocked-home-manager-generation" { } ''
    mkdir -p "$out/home-files/.config/systemd/user"
    printf 'managed\n' > "$out/home-files/.fixturerc"
    printf '#!%s\n# bash %s\nexit 0\n' ${pkgs.runtimeShell} ${collisionCheck} > "$out/activate"
    chmod +x "$out/activate"
  '';
  mismatchedWindowsKey = builtins.concatStringsSep "" (builtins.genList (_: "1") 42) + "0=";
  mismatchedWslLauncher = developmentAtyrode.override {
    ternWorkspace = withWindowsPublicKey mismatchedWindowsKey;
  };
  enrolledWindowsKey = builtins.concatStringsSep "" (builtins.genList (_: "0") 42) + "4=";
  enrolledWslLauncher = developmentAtyrode.override {
    ternWorkspace = withWindowsPublicKey enrolledWindowsKey;
  };
  wslCandidate = pkgs.runCommand "fixture-wsl-generation-with-atyrode" { } ''
    mkdir -p "$out/etc/systemd/system" "$out/etc/systemd/user" \
      "$out/etc/profiles/per-user" "$out/etc/atyrode"
    ln -s ${targetAtyrode} "$out/etc/profiles/per-user/alex"
    printf '%s\n' '{"schemaVersion":2,"host":"fixture","flake":".","generators":[],"links":[]}' \
      > "$out/etc/atyrode/declared-inputs.json"
  '';
  guestTernSettings = pkgs.callPackage ../../modules/home/tern/package.nix { platform = "linux"; };
  bootstrapCandidate = pkgs.runCommand "fixture-wsl-bootstrap-settings-generation" { } ''
    mkdir -p "$out/etc/profiles/per-user/alex/bin"
    ln -s ${targetAtyrode}/bin/atyrode "$out/etc/profiles/per-user/alex/bin/atyrode"
    mkdir -p "$out/etc/profiles/per-user/alex/libexec/atyrode"
    ln -s ${pkgs.omp-settings}/libexec/atyrode/omp-settings "$out/etc/profiles/per-user/alex/libexec/atyrode/"
    ln -s ${guestTernSettings}/libexec/atyrode/tern-settings "$out/etc/profiles/per-user/alex/libexec/atyrode/"
  '';
in
pkgs.runCommand "check-atyrode-apply"
  {
    nativeBuildInputs = [
      developmentAtyrode
      pkgs.gh
      pkgs.jq
      pkgs.age
      pkgs.sops
    ];
  }
  ''
    ${fixtures.base}
    ${fixtures.gitNh}
    ${fixtures.identity}
    ${pkgs.python3.interpreter} ${./declared-inputs.py} ${../../pkgs/atyrode/inputs}
    ${pkgs.python3.interpreter} ${./apply-jobs.py} ${../../pkgs/atyrode/lib} ${pkgs.runtimeShell}
    ${pkgs.python3.interpreter} ${./apply-maintenance.py} ${../../pkgs/atyrode/lib} ${pkgs.runtimeShell}
    ${pkgs.python3.interpreter} ${./wsl-path.py} ${../../pkgs/atyrode/wsl-path}

    # Assertions here are bare `test` and `grep`, so without this a failure
    # exits silently and the build log ends mid-scenario with nothing to read.
    # Name the line and the command instead.
    trap 'echo "check failed at line $LINENO: $BASH_COMMAND" >&2' ERR
    cat > "$TMPDIR/bin/fake-systemd-run" <<'EOF'
    #!${pkgs.runtimeShell}
    mkdir -p "$TMPDIR/fake-systemd"
    printf '%s\n' "$*" >> "$TMPDIR/fake-systemd/run-args"
    unit=""
    path_forwarded=0
    pty=0
    if [[ -n "''${ATYRODE_TEST_MANAGER_HOST:-}" ]]; then
      export ATYRODE_HOST="$ATYRODE_TEST_MANAGER_HOST"
    fi
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --unit=*) unit="''${1#--unit=}"; shift ;;
        --pty) pty=1; shift ;;
        --setenv=*)
          export "''${1#--setenv=}"
          [[ "''${1#--setenv=}" != PATH=* ]] || path_forwarded=1
          shift
          ;;
        --) shift; break ;;
        *) shift ;;
      esac
    done
    # systemd starts a unit from the user manager's environment, not the
    # submitter's, so the unit only sees what --setenv forwards. Model that for
    # PATH: inheriting the caller's PATH here would hide the interop-PATH gap
    # that makes winget.exe unreachable from the real apply worker on WSL.
    [[ "$path_forwarded" == 1 ]] || export PATH=/usr/bin:/bin
    [[ -n "$unit" && $# -gt 0 ]] || exit 64
    # --pty connects the unit to the caller's terminal, and systemd-run then
    # waits for it and reports its exit status. Model exactly that: same stdio,
    # foreground, same status - a unit that cannot see this stdin cannot be
    # asked anything, which is the whole point of the flag.
    if [[ "$pty" == 1 ]]; then
      exec "$@"
    fi
    ${pkgs.util-linux}/bin/setsid "$@" </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" > "$TMPDIR/fake-systemd/$unit.pid"
    EOF
    cat > "$TMPDIR/bin/fake-systemctl" <<'EOF'
    #!${pkgs.runtimeShell}
    case "$*" in
      *show-environment*) exit 0 ;;
      *'show --property=LoadState,ActiveState -- docker.service')
        printf 'LoadState=loaded\nActiveState=%s\n' "''${ATYRODE_TEST_OWNER_ACTIVE:-active}" ;;
      *is-active*)
        unit=""
        for arg in "$@"; do unit="$arg"; done
        # systemctl separates answers from failures to answer: 0 active,
        # 3 inactive, 4 no such unit, and 1 when the query itself failed.
        # A bus that cannot answer is not evidence the unit is gone.
        bus="$TMPDIR/fake-systemd/bus-unanswerable"
        if [[ -s "$bus" ]]; then
          remaining="$(cat "$bus")"
          if [[ "$remaining" -gt 0 ]]; then
            printf '%s\n' "$((remaining - 1))" > "$bus"
            exit 1
          fi
        fi
        for pid_file in "$TMPDIR/fake-systemd"/$unit.pid; do
          [[ -r "$pid_file" ]] || continue
          if kill -0 "$(cat "$pid_file")" 2>/dev/null; then exit 0; fi
        done
        exit 4
        ;;
      *) exit 64 ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/fake-systemd-run" "$TMPDIR/bin/fake-systemctl"
    # Production packages ignore every test-only identity override. Otherwise
    # a project environment could spoof apply and doctor preflight identity.
    set +e
    env \
      _ATYRODE_TEST_HOSTNAME=spoofed \
      _ATYRODE_TEST_SYSTEM=${pkgs.stdenv.hostPlatform.system} \
      _ATYRODE_TEST_USER=alex \
      ${productionAtyrode}/bin/atyrode doctor host ${productionHost} --json \
      > "$TMPDIR/production-identity.out" 2> "$TMPDIR/production-identity.err"
    production_identity_status="$?"
    set -e
    test "$production_identity_status" = 65

    # A production binary must REFUSE a store-mutating command when a test-only
    # tool-substitution override is set: those seams are ignored in production, so
    # a stubbed-looking clean/apply/rollback would otherwise drive the real
    # nh/nix-env against the live store. (Regression guard for a near-miss where
    # the production binary was run with stub overrides during development.)
    for prod_cmd in clean apply rollback; do
      set +e
      env -u ATYRODE_NH -u ATYRODE_GIT -u ATYRODE_GEN_PROFILE \
        ATYRODE_NIX_ENV=/bin/true \
        ${productionAtyrode}/bin/atyrode "$prod_cmd" --yes \
        > /dev/null 2> "$TMPDIR/prod-guard.err"
      prod_guard_status="$?"
      set -e
      test "$prod_guard_status" = 64 \
        || { echo "production $prod_cmd must refuse a tool override (exit $prod_guard_status): $(cat "$TMPDIR/prod-guard.err")" >&2; exit 1; }
      grep -qF ATYRODE_NIX_ENV "$TMPDIR/prod-guard.err" \
        || { echo "production $prod_cmd refusal must name the offending override" >&2; exit 1; }
    done
    for override in ATYRODE_SYSTEMD_RUN ATYRODE_SYSTEMCTL ATYRODE_FETCH ATYRODE_TERN_TUNNEL ATYRODE_TERN_SETTINGS; do
      set +e
      env -u ATYRODE_NH -u ATYRODE_NIX_ENV -u ATYRODE_GIT -u ATYRODE_GEN_PROFILE \
        "$override=/bin/true" ${productionAtyrode}/bin/atyrode apply --plan \
        > /dev/null 2> "$TMPDIR/prod-apply-manager-guard.err"
      prod_apply_manager_guard_status="$?"
      set -e
      test "$prod_apply_manager_guard_status" = 64
      grep -qF "$override" "$TMPDIR/prod-apply-manager-guard.err"
    done
    # The guard is scoped to mutating verbs: a read-only command with the same
    # override present still runs (production simply ignores the var there).
    env ATYRODE_NIX_ENV=/bin/true ${productionAtyrode}/bin/atyrode --help >/dev/null 2>&1 \
      || { echo 'production read-only commands must not be blocked by the mutation guard' >&2; exit 1; }

    # ATYRODE_GIT / ATYRODE_NH are tool-substitution seams honoured ONLY under
    # test hooks. The wrappers below live outside PATH, so they are reachable
    # exclusively through the env var: a test-hooks build must run them, and a
    # production build must refuse the command rather than silently driving the
    # real git/nh against the live store.
    mkdir -p "$TMPDIR/seam"
    for seam_tool in git nh; do
      cat > "$TMPDIR/seam/$seam_tool" <<'EOF'
    #!${pkgs.runtimeShell}
    tool="''${0##*/}"
    printf '%s\n' "$*" >> "$TMPDIR/seam/$tool.used"
    exec "$TMPDIR/bin/$tool" "$@"
    EOF
      chmod +x "$TMPDIR/seam/$seam_tool"
    done
    rm -f "$TMPDIR/seam/git.used" "$TMPDIR/seam/nh.used"
    ATYRODE_GIT="$TMPDIR/seam/git" ATYRODE_NH="$TMPDIR/seam/nh" \
      atyrode apply --repo "$HOME/nix-dotfiles" --dry-run >/dev/null
    test -s "$TMPDIR/seam/git.used" \
      || { echo 'a test-hooks build must resolve git through ATYRODE_GIT' >&2; exit 1; }
    test -s "$TMPDIR/seam/nh.used" \
      || { echo 'a test-hooks build must resolve nh through ATYRODE_NH' >&2; exit 1; }
    for seam in git:ATYRODE_GIT nh:ATYRODE_NH; do
      seam_tool="''${seam%%:*}"
      seam_var="''${seam##*:}"
      rm -f "$TMPDIR/seam/$seam_tool.used"
      set +e
      ( unset ATYRODE_GIT ATYRODE_NH ATYRODE_NIX_ENV ATYRODE_GEN_PROFILE
        export "$seam_var=$TMPDIR/seam/$seam_tool"
        exec ${productionAtyrode}/bin/atyrode apply --plan
      ) > /dev/null 2> "$TMPDIR/prod-seam.err"
      seam_status="$?"
      set -e
      test "$seam_status" = 64 \
        || { echo "production apply must refuse $seam_var (exit $seam_status): $(cat "$TMPDIR/prod-seam.err")" >&2; exit 1; }
      grep -qF "$seam_var" "$TMPDIR/prod-seam.err" \
        || { echo "production refusal must name $seam_var" >&2; exit 1; }
      test ! -e "$TMPDIR/seam/$seam_tool.used" \
        || { echo "a production build must never reach the $seam_var stub" >&2; exit 1; }
    done

    atyrode </dev/null | grep -qF 'Usage:'

    atyrode capabilities list --json | jq -e '
      (map(.name) | index("base") and index("development"))
      and all(.[]; .description | length > 0)
      and (.[] | select(.name == "base") | .active)
      and ((.[] | select(.name == "desktop") | .active) | not)
    ' >/dev/null
    atyrode capabilities show development-x86_64-linux --json | jq -e '
      .host == "development-x86_64-linux"
      and (.description | length > 0)
      and (.capabilities | map(.name) | index("agent-tools"))
      and all(.capabilities[]; .description | length > 0)
    ' >/dev/null

    # On a machine whose identity is ambiguous the list degrades to
    # unmarked instead of dying.
    mv "$XDG_CONFIG_HOME/atyrode/host.json" "$TMPDIR/host.json"
    atyrode capabilities list --json | jq -e 'all(.[]; .active | not)' >/dev/null
    mv "$TMPDIR/host.json" "$XDG_CONFIG_HOME/atyrode/host.json"
    atyrode doctor host --json | jq -e '.ok and .registered.id == "development-x86_64-linux"' >/dev/null
    # Findings exit 69 with a complete report; the combined one reads `tools`,
    # a top-level array, beside the object families.
    combined="$(atyrode doctor --json)" || [[ "$?" == 69 ]]
    jq -e '(.ok | type == "boolean") and (.tools | type == "array") and (.host != null)' <<<"$combined" >/dev/null
    tools="$(atyrode doctor tools --json || true)"
    jq -e '
      any(.[]; .name == "OMP"
        and .capability == "agent-tools"
        and (.launchModes | index("untrusted"))
        and (.versionOwner | length > 0))
      and all(.[]; .status != "missing" or (.remediation | contains("do not install globally")))
    ' <<< "$tools" >/dev/null

    # Generated identities in files and login environments can outlive a
    # rename. Only an explicit argument may require a retired identity;
    # recovering an inherited value requires a current record or exact host.
    printf '%s\n' '{"id":"alex-aarch64-darwin"}' > "$XDG_CONFIG_HOME/atyrode/host.json"
    env _ATYRODE_TEST_SYSTEM=aarch64-darwin _ATYRODE_TEST_USER=alex \
      _ATYRODE_TEST_HOSTNAME=alex-aarch64-darwin \
      atyrode apply --repo "$HOME/nix-dotfiles" --plan --json |
      jq -e '.host == "macbook" and .backend == "nh-darwin"' >/dev/null
    printf '%s\n' '{"id":"alex-x86_64-linux-wsl"}' > "$XDG_CONFIG_HOME/atyrode/host.json"
    env _ATYRODE_TEST_SYSTEM=x86_64-linux _ATYRODE_TEST_USER=alex \
      _ATYRODE_TEST_HOSTNAME=wsl \
      atyrode context --json |
      jq -e '.host.id == "wsl"' >/dev/null
    env ATYRODE_HOST=alex-x86_64-linux-wsl \
      _ATYRODE_TEST_SYSTEM=x86_64-linux _ATYRODE_TEST_USER=alex \
      _ATYRODE_TEST_HOSTNAME=wsl atyrode context --json |
      jq -e '.host.id == "wsl"' >/dev/null
    set +e
    env ATYRODE_HOST=retired-host _ATYRODE_TEST_HOSTNAME=unregistered \
      atyrode context --json > /dev/null 2> "$TMPDIR/ambiguous-inherited-host.err"
    inherited_status="$?"
    set -e
    test "$inherited_status" = 65
    set +e
    atyrode apply alex-aarch64-darwin --repo "$HOME/nix-dotfiles" --plan \
      > /dev/null 2> "$TMPDIR/unknown-host.err"
    unknown_host_status="$?"
    set -e
    test "$unknown_host_status" = 65
    grep -qF alex-aarch64-darwin "$TMPDIR/unknown-host.err"

    # Naming an unregistered former hostname is enough to distinguish a
    # deliberate rename from applying one registered machine over another.
    env _ATYRODE_TEST_HOSTNAME=tyrode-dev-01 \
      atyrode apply dev-01 --repo "$HOME/nix-dotfiles" --plan --json \
      > "$TMPDIR/rename-plan.json" 2> "$TMPDIR/rename-plan.err"
    jq -e '.host == "dev-01" and .backend == "nh-os"' "$TMPDIR/rename-plan.json" >/dev/null

    printf '%s\n' '{"id":"dev-01"}' > "$XDG_CONFIG_HOME/atyrode/host.json"
    set +e
    env _ATYRODE_TEST_HOSTNAME=tyrode-dev-01 \
      atyrode apply --repo "$HOME/nix-dotfiles" --plan \
      > /dev/null 2> "$TMPDIR/implicit-rename.err"
    implicit_rename_status="$?"
    set -e
    test "$implicit_rename_status" = 65
    grep -qF 'atyrode apply dev-01' "$TMPDIR/implicit-rename.err"

    set +e
    env _ATYRODE_TEST_HOSTNAME=wsl \
      atyrode apply dev-01 --repo "$HOME/nix-dotfiles" --plan \
      > /dev/null 2> "$TMPDIR/cross-host.err"
    cross_host_status="$?"
    set -e
    test "$cross_host_status" = 65
    grep -qF 'apply wsl' "$TMPDIR/cross-host.err"
    printf '%s\n' '{"id":"development-x86_64-linux"}' > "$XDG_CONFIG_HOME/atyrode/host.json"

    # The CLI reads and drives this machine, so it must see the machine's own
    # programs no matter what PATH the caller had. A bootstrap that has just
    # activated still holds the PATH it started with: on a real Darwin run that
    # made every managed tool report missing, and `gh` unavailable -- a
    # healthy machine reported as broken.
    #
    # `nix-locate` is a declared tool, so doctor has an opinion about it. Here
    # it exists only inside the activated profile and nowhere on the PATH the
    # caller supplies, which is exactly the post-activation shape.
    mkdir -p "$HOME/.nix-profile/bin"
    printf '#!${pkgs.runtimeShell}\nexit 0\n' > "$HOME/.nix-profile/bin/nix-locate"
    chmod +x "$HOME/.nix-profile/bin/nix-locate"
    stripped="${pkgs.coreutils}/bin:${pkgs.jq}/bin"
    PATH="$stripped" command -v nix-locate >/dev/null && false
    # Non-zero because the stripped PATH leaves other declared tools missing;
    # the assertion is about the one that must be found regardless.
    env PATH="$stripped" "$(command -v atyrode)" doctor tools --json > "$TMPDIR/adopted.json" || true
    jq -e --arg profile "$HOME/.nix-profile/bin/nix-locate" '
      any(.[]; .name == "nix-index" and .status == "ok" and .path == $profile)
    ' "$TMPDIR/adopted.json" >/dev/null

    atyrode apply --repo "$HOME/nix-dotfiles" --plan --json | jq -e '
      .host == "development-x86_64-linux"
      and .backend == "nh-home"
      and .source == "local"
      and .revision == "0123456789ab"
      and .resolvedRevision == "0123456789abcdef0123456789abcdef01234567"
      and .mutationBoundary == "activation only after preflight"
    ' >/dev/null
    test ! -e "$XDG_STATE_HOME/atyrode/dotfiles-config"

    # A plan is a list of what will change, not a dump of what was resolved,
    # and printing one changes nothing. This is the output an operator reads
    # before committing, so it has to name the same steps the run then walks.
    rm -f "$TMPDIR/nh-args"
    atyrode apply --repo "$HOME/nix-dotfiles" --plan >/dev/null 2>"$TMPDIR/plan.err"
    test ! -e "$TMPDIR/nh-args"
    test ! -e "$XDG_STATE_HOME/atyrode/dotfiles-config"

    # The operator identity (ADR 0008 step 3, amended: one key per device):
    # every fixed host is an operator device holding its own key, a member of
    # the admins group every value is encrypted to. Off a Mac the key comes
    # from age-keygen, stubbed here for a deterministic recipient -- the one
    # the fixture sops tree registers for the device -- and the private line
    # it writes is a sentinel no output may ever carry.
    cat > "$TMPDIR/bin/age-keygen" <<'EOF'
    #!${pkgs.runtimeShell}
    minted_recipient=age1fixturedevice00000000000000000000000000000000000000000000000
    case "''${1:-}" in
      -o)
        umask 077
        printf '# created: fixture\n# public key: %s\nAGE-SECRET-KEY-1FIXTUREONLY\n' \
          "$minted_recipient" > "$2"
        printf 'Public key: %s\n' "$minted_recipient" >&2
        ;;
      *) exit 64 ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/age-keygen"
    export ATYRODE_AGE_KEYGEN="$TMPDIR/bin/age-keygen"
    device_recipient=age1fixturedevice00000000000000000000000000000000000000000000000
    operator_key="$XDG_CONFIG_HOME/sops/age/keys.txt"
    operator_probe() { # host status code
      ATYRODE_HOST="$1" atyrode doctor provisioning --json |
        jq -e --arg status "$2" --arg code "$3" '
          .surfaces[] | select(.id == "operator-identity")
          | .status == $status and (.code // "") == $code
            and .command == "atyrode operator init" and .declinable == false
            and (.implies | contains("never leaves the device"))
        ' >/dev/null
    }
    # No key yet: show says so and exits with a finding, and the probe names
    # the ceremony. A portable profile is not a device and refuses outright.
    test ! -e "$operator_key"
    operator_probe fixture-nixos incomplete not-configured
    # With stdin still open and silent, reviewing an optional key must return
    # immediately without asking, creating a key, or declining the offer.
    (
      source ${../../pkgs/atyrode/lib/narrate.sh}
      source ${../../pkgs/atyrode/lib/apply-job.sh}
      source ${../../pkgs/atyrode/lib/provisioning.sh}
      provisioning_checks="$(ATYRODE_HOST=fixture-nixos atyrode doctor provisioning --json |
        jq -c '[.surfaces[] | select(.id == "operator-identity")]')"
      label="$(jq -r '.[0].label' <<<"$provisioning_checks")"
      mkfifo "$TMPDIR/provisioning-stdin"
      exec 8<>"$TMPDIR/provisioning-stdin"
      export provisioning_checks
      export -f review_incomplete_surface interactive agent_context_reason
      timeout 5s bash -ec 'review_incomplete_surface 0 fixture-nixos ""' \
        <&8 >"$TMPDIR/noninteractive-offer.out" 2>"$TMPDIR/noninteractive-offer.err"
      test ! -s "$TMPDIR/noninteractive-offer.out"
      test "$(cat "$TMPDIR/noninteractive-offer.err")" = \
        "$label: skipped (no interactive terminal); run atyrode operator init later."

      # A detached worker must never enter the dialogue, even in a harness
      # that would otherwise present a terminal.
      _ATYRODE_TEST_TTY=1 apply_job_live=false timeout 5s bash -ec \
        'review_incomplete_surface 0 fixture-nixos ""' <&8 2>"$TMPDIR/detached-offer.err"
      cmp "$TMPDIR/noninteractive-offer.err" "$TMPDIR/detached-offer.err"

      # An agent's shell often has a terminal nobody reads. Its marker, even
      # with terminal input present, means the same: no dialogue, same text.
      _ATYRODE_TEST_TTY=1 OMPCODE=1 timeout 5s bash -ec \
        'review_incomplete_surface 0 fixture-nixos ""' <&8 2>"$TMPDIR/agent-offer.err"
      cmp "$TMPDIR/noninteractive-offer.err" "$TMPDIR/agent-offer.err"
    )
    test ! -e "$operator_key"
    test ! -e "$XDG_STATE_HOME/atyrode/provisioning-declined/operator-identity"
    set +e
    ATYRODE_HOST=fixture-nixos atyrode operator show > "$TMPDIR/operator-none.out" 2> "$TMPDIR/operator-none.err"
    operator_status="$?"
    set -e
    test "$operator_status" = 69
    test ! -s "$TMPDIR/operator-none.out"
    grep -qF 'atyrode operator init' "$TMPDIR/operator-none.err"
    set +e
    ATYRODE_HOST=development-x86_64-linux atyrode operator show > "$TMPDIR/operator-portable.out" 2> "$TMPDIR/operator-portable.err"
    operator_status="$?"
    set -e
    test "$operator_status" = 65
    operator_probe development-x86_64-linux not-applicable portable-profile
    # init on a Linux device announces the one command, lands the key at the
    # modes a secret demands, and -- the fixture sops tree already registering
    # the recipient it minted in the group -- the probe reports the device
    # registered.
    ATYRODE_HOST=fixture-nixos atyrode operator init > "$TMPDIR/operator-init.out" 2> "$TMPDIR/operator-init.err"
    grep -qE "^\\$ $TMPDIR/bin/age-keygen -o $operator_key\$" "$TMPDIR/operator-init.err"
    test ! -s "$TMPDIR/operator-init.out"
    test -f "$operator_key"
    test "$(stat -c %a "$operator_key")" = 600
    test "$(stat -c %a "''${operator_key%/*}")" = 700
    grep -qF 'AGE-SECRET-KEY-1FIXTUREONLY' "$operator_key"
    operator_probe fixture-nixos ok ""
    ATYRODE_HOST=fixture-nixos atyrode operator show > "$TMPDIR/operator-show.out" 2> "$TMPDIR/operator-show.err"
    test "$(cat "$TMPDIR/operator-show.out")" = "$device_recipient"
    # A second init keeps the key: files may already be encrypted to it, so
    # no keygen is announced and the private line is the one first written.
    ATYRODE_HOST=fixture-nixos atyrode operator init > "$TMPDIR/operator-again.out" 2> "$TMPDIR/operator-again.err"
    grep -qF 'age-keygen' "$TMPDIR/operator-again.err" && false
    test ! -s "$TMPDIR/operator-again.out"
    grep -qF 'AGE-SECRET-KEY-1FIXTUREONLY' "$operator_key"
    # A recipient clan does not register: the probe and the verb print
    # exactly the two commands that register it, in order.
    sed -i 's/^# public key: .*/# public key: age1unregistereddevice000000000000000000000000000000000000000000/' "$operator_key"
    operator_probe fixture-nixos degraded not-registered
    ATYRODE_HOST=fixture-nixos atyrode doctor provisioning --json | jq -e '
      .surfaces[] | select(.id == "operator-identity")
      | (.summary | contains("sops/users/alex-fixture-nixos/key.json in group admins"))
        and .remediation == "in any checkout, run: clan secrets users add alex-fixture-nixos age1unregistereddevice000000000000000000000000000000000000000000 && clan secrets groups add-user admins alex-fixture-nixos"' >/dev/null
    ATYRODE_HOST=fixture-nixos atyrode operator show > "$TMPDIR/operator-unregistered.out" 2> "$TMPDIR/operator-unregistered.err"
    grep -qE '^  \$ clan secrets users add alex-fixture-nixos age1unregistereddevice000000000000000000000000000000000000000000$' \
      "$TMPDIR/operator-unregistered.err"
    grep -qE '^  \$ clan secrets groups add-user admins alex-fixture-nixos$' "$TMPDIR/operator-unregistered.err"
    # A file without a recipient line is not one this ceremony wrote: it is
    # neither overwritten nor mistaken for a key, and the way out is said
    # rather than taken.
    printf 'not a key file\n' > "$operator_key"
    operator_probe fixture-nixos incomplete not-configured
    set +e
    ATYRODE_HOST=fixture-nixos atyrode operator init > "$TMPDIR/operator-foreign.out" 2> "$TMPDIR/operator-foreign.err"
    operator_status="$?"
    set -e
    test "$operator_status" = 65
    test "$(cat "$operator_key")" = 'not a key file'
    grep -qF 'age-keygen' "$TMPDIR/operator-foreign.err" && false
    rm -f "$operator_key"
    # On a Mac the key is minted by age-plugin-se inside the Secure Enclave;
    # the verb and its probe gate on the registry's system, so a Linux
    # sandbox walks the Mac's ceremony by naming the host.
    cat > "$TMPDIR/bin/age-plugin-se" <<'EOF'
    #!${pkgs.runtimeShell}
    fixture_recipient=age1se1fixtureoperator00000000000000000000000000000000000000000000
    [[ "''${1:-}" == keygen && "''${2:-}" == --access-control=any-biometry-or-passcode && "''${3:-}" == -o && -n "''${4:-}" ]] || exit 64
    umask 077
    printf '# created: fixture\n# access control: any biometry or passcode\n# public key: %s\nAGE-PLUGIN-SE-1FIXTUREONLY\n' \
      "$fixture_recipient" > "$4"
    printf 'Public key: %s\n' "$fixture_recipient"
    EOF
    chmod +x "$TMPDIR/bin/age-plugin-se"
    export ATYRODE_AGE_PLUGIN_SE="$TMPDIR/bin/age-plugin-se"
    enclave_recipient=age1se1fixtureoperator00000000000000000000000000000000000000000000
    operator_probe macbook incomplete not-configured
    ATYRODE_HOST=macbook atyrode operator init > "$TMPDIR/operator-mac.out" 2> "$TMPDIR/operator-mac.err"
    grep -qE "^\\$ .*age-plugin-se keygen --access-control=any-biometry-or-passcode -o $operator_key\$" "$TMPDIR/operator-mac.err"
    test "$(cat "$TMPDIR/operator-mac.out")" = "Public key: $enclave_recipient"
    grep -qF 'AGE-PLUGIN-SE-1FIXTUREONLY' "$operator_key"
    operator_probe macbook ok ""
    # Neither identity line ever reaches a terminal, in any of the runs above.
    for operator_output in "$TMPDIR"/operator-*.out "$TMPDIR"/operator-*.err; do
      grep -qF 'AGE-PLUGIN-SE-1' "$operator_output" && false
      grep -qF 'AGE-SECRET-KEY' "$operator_output" && false
    done

    # The machine key (ADR 0008 step 3, amended: clan's default): the age key
    # a machine decrypts its vars with is minted into the repository by an
    # operator device and placed on the machine by apply. The probe names
    # which of the two steps is owed; a host clan does not build has neither.
    machine_key_probe() { # host status code [cli]
      ATYRODE_HOST="$1" "''${4:-atyrode}" doctor provisioning --json |
        jq -e --arg status "$2" --arg code "$3" '
          .surfaces[] | select(.id == "machine-key")
          | .status == $status and (.code // "") == $code
        ' >/dev/null
    }
    machine_key_probe development-x86_64-linux not-applicable portable-profile
    atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/machine-key-apply.err" ||
      { cat "$TMPDIR/machine-key-apply.err" >&2; exit 1; }
    machine_key_probe fixture-nixos incomplete not-configured
    # Minting needs a registered operator key on this device; without one the
    # ceremony says which device can, rather than handing over clan's refusal.
    set +e
    ATYRODE_HOST=fixture-nixos atyrode provision machine-key --repo "$HOME/nix-dotfiles" > "$TMPDIR/machine-key-nodevice.out" 2> "$TMPDIR/machine-key-nodevice.err"
    machine_key_status="$?"
    set -e
    test "$machine_key_status" = 69
    grep -qF 'clan vars generate fixture-nixos' "$TMPDIR/machine-key-nodevice.err"
    # A conflicting conventional checkout must not replace the published source.
    machine_root="$TMPDIR/machine"
    export _ATYRODE_TEST_IDENTITY_ROOT="$machine_root"
    machine_key="$machine_root/var/lib/sops-nix/key.txt"
    mkdir -p "$HOME/nix-dotfiles/sops/secrets/fixture-nixos-age.key"
    printf '{"data":"ENC[AES256_GCM,fixture]","sops":{"age":[]}}\n' > "$HOME/nix-dotfiles/sops/secrets/fixture-nixos-age.key/secret"
    machine_key_probe fixture-nixos incomplete not-configured
    machine_key_probe fixture-nixos degraded not-placed ${publishedKeyAtyrode}/bin/atyrode
    # Removing the conventional checkout cannot hide a published key either.
    mv "$HOME/nix-dotfiles" "$HOME/conventional-checkout-aside"
    machine_key_probe fixture-nixos degraded not-placed ${publishedKeyAtyrode}/bin/atyrode
    mv "$HOME/conventional-checkout-aside" "$HOME/nix-dotfiles"
    mkdir -p "''${machine_key%/*}"
    printf 'AGE-SECRET-KEY-1PLACED\n' > "$machine_key"
    machine_key_probe fixture-nixos ok ""
    # A cold sudo credential cache must not hide a visible root-only key, and
    # a denied directory traversal is unknown state, not a missing key.
    (
      source ${../../pkgs/atyrode/lib/apply.sh}
      test_hooks=0
      machine_key_file() { printf '%s\n' "$machine_key"; }
      sudo() { return 1; }
      machine_key_placed
    )
    chmod 000 "''${machine_key%/*}"
    machine_key_probe fixture-nixos degraded inspection-unavailable
    chmod 700 "''${machine_key%/*}"
    # Machine state wins over a stale conventional checkout. A remote apply
    # may have placed the published key while ~/nix-dotfiles still predates it;
    # that must not offer to mint a key which already exists.
    rm -rf "$HOME/nix-dotfiles/sops/secrets/fixture-nixos-age.key"
    machine_key_probe fixture-nixos ok ""
    rm -rf "$machine_root" "$HOME/nix-dotfiles/sops/secrets/fixture-nixos-age.key"
    unset _ATYRODE_TEST_IDENTITY_ROOT
    # This sandbox is itself a registered device from here on, as a real
    # operator machine would be after its first apply, so the clan scenarios
    # below find a key where they expect one.
    printf '# created: fixture\n# public key: %s\nAGE-SECRET-KEY-1DEVICEONLY\n' "$device_recipient" > "$operator_key"
    set +e
    ATYRODE_HOST=fixture-nixos atyrode provision machine-key \
      >"$TMPDIR/machine-key-source.out" 2>"$TMPDIR/machine-key-source.err"
    machine_key_status="$?"
    set -e
    test "$machine_key_status" = 64

    LC_CTYPE=UTF-8 atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/apply-success.err" ||
      { cat "$TMPDIR/apply-success.err" >&2; exit 1; }
    # A successful apply on this portable fixture has nothing to arm: its
    # storage document is a clan var generated only for a fleet machine. The
    # arm branch is driven with a placed document further down.
    # No question is asked where nothing can answer it.
    grep -qF 'now?' "$TMPDIR/apply-success.err" && false
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = development-x86_64-linux
    test -z "$(find "$XDG_STATE_HOME/atyrode" -name '.dotfiles-config.*' -print -quit)"
    test "$(cat "$TMPDIR/nh-locale")" = C.UTF-8

    # A sandbox can neither hold nor acquire a real Clever Cloud session, and
    # explicit context diagnostics below report clever's session state, so a
    # stub keeps its own: `profile` succeeds once `login` has run.
    mkdir -p "$TMPDIR/sessionbin"
    {
      printf '#!%s\n' "${pkgs.runtimeShell}"
      printf 'case "$1" in\n'
      printf '  profile) echo clever >> "$TMPDIR/context-auth-probes"; test -e %s ;;\n' "$TMPDIR/clever-session"
      printf '  login) touch %s ;;\n' "$TMPDIR/clever-session"
      printf '  *) exit 1 ;;\n'
      printf 'esac\n'
    } > "$TMPDIR/sessionbin/clever"
    chmod +x "$TMPDIR/sessionbin/clever"
    touch "$TMPDIR/clever-session"
    export ATYRODE_CLEVER="$TMPDIR/sessionbin/clever"
    cat > "$TMPDIR/sessionbin/gh" <<'EOF'
    #!${pkgs.runtimeShell}
    echo gh >> "$TMPDIR/context-auth-probes"
    exit 1
    EOF
    chmod +x "$TMPDIR/sessionbin/gh"

    # ... and a home-manager apply writes nothing this user could not write, so
    # it must not warn about a password prompt that will never arrive.
    if grep -qF 'nh elevates' "$TMPDIR/apply-success.err"; then
      echo 'a home-manager apply warned about an elevation it never performs' >&2
      exit 1
    fi

    # Apply writes a regular, atomic policy snapshot, not diagnostic inventory.
    context_file="$XDG_CONFIG_HOME/agents/AGENTS.md"
    grep -qE '^  \$ atyrode context render$' "$TMPDIR/apply-success.err"
    test -f "$context_file"
    test ! -L "$context_file"
    test "$(stat -c %a "$context_file")" = 644
    test -z "$(find "$XDG_CONFIG_HOME/agents" -name '.AGENTS.md.*' -print -quit)"
    {
      cat ${../../modules/home/agents/AGENTS.md}
      printf '\n'
    } > "$TMPDIR/context-policy"
    sed '/^Generated at /d' "$context_file" | diff "$TMPDIR/context-policy" -
    # A copied closure renders its own policy and revision, not the invoking
    # CLI's or an unrelated global profile's. The final verdict has that same
    # owner even when the development launcher has different policy bytes.
    atyrode apply development-x86_64-linux --candidate ${contextCandidate} \
      > "$TMPDIR/candidate-context.out" 2> "$TMPDIR/candidate-context.err"
    grep -qF 'revision feedfacefeedfacefeedfacefeedfacefeedface by' "$context_file"
    { cat ${targetPolicy}; printf '\n'; } > "$TMPDIR/candidate-context-policy"
    sed '/^Generated at /d' "$context_file" | diff "$TMPDIR/candidate-context-policy" -
    if grep -qE 'remaining.*agent-context|context-stale' "$TMPDIR/candidate-context.err"; then
      echo 'candidate-owned context was judged against the launcher policy' >&2
      exit 1
    fi
    # A published launcher with an explicit dirty checkout does not hand off
    # the whole apply. Its built candidate must still own the final context.
    cat > "$TMPDIR/seam/dirty-git" <<'EOF'
    #!${pkgs.runtimeShell}
    case "$*" in
      *diff\ --quiet*) exit 1 ;;
      *) exec "$TMPDIR/bin/git" "$@" ;;
    esac
    EOF
    chmod +x "$TMPDIR/seam/dirty-git"
    ATYRODE_GIT="$TMPDIR/seam/dirty-git" ATYRODE_TEST_CANDIDATE=${contextCandidate} \
      ${launcherAtyrode}/bin/atyrode apply --repo "$HOME/nix-dotfiles" --json \
      > "$TMPDIR/dirty-context.out" 2> "$TMPDIR/dirty-context.err"
    jq -e '.source == "local" and .dirty == true' "$TMPDIR/dirty-context.out" >/dev/null
    sed '/^Generated at /d' "$context_file" | diff "$TMPDIR/candidate-context-policy" -
    if grep -qE 'remaining.*agent-context|context-stale' "$TMPDIR/dirty-context.err"; then
      echo 'dirty apply left a false context blocker' >&2
      exit 1
    fi
    rm "$TMPDIR/seam/dirty-git"
    # Rendering must not acquire inventory, even on an unregistered host with
    # an unreadable diagnostic fixture and provider credentials in the process.
    # The existing command overrides also observe calls whose failures a
    # renderer might otherwise swallow. No production seam is added.
    planted_gh_token="ghp_$(printf 'FIXTURE%.0s' 1 2 3 4 5)"
    : > "$TMPDIR/context-auth-probes"
    PATH="$TMPDIR/sessionbin:$PATH" GH_TOKEN="$planted_gh_token" \
      ATYRODE_HOST=unregistered-context-host \
      _ATYRODE_TEST_SYSTEM_FIXTURE="$TMPDIR/context-missing-fixture" \
      atyrode context render 2>"$TMPDIR/context-render.err"
    test ! -s "$TMPDIR/context-auth-probes"
    # Give the identical document a known old timestamp so a real rewrite
    # cannot accidentally generate the same bytes within the same second.
    sed -i 's/^Generated at [^ ]* /Generated at 2001-01-01T00:00:00Z /' "$context_file"
    cp "$context_file" "$TMPDIR/context-before-render"
    context_inode="$(stat -c %i "$context_file")"
    # A valid host must not cause otherwise optional inventory probes either.
    PATH="$TMPDIR/sessionbin:$PATH" GH_TOKEN="$planted_gh_token" \
      atyrode context render 2>"$TMPDIR/context-render.err"
    test ! -s "$TMPDIR/context-auth-probes"
    sed '/^Generated at /d' "$context_file" | diff "$TMPDIR/context-policy" -
    diff "$TMPDIR/context-before-render" "$context_file"
    test "$(stat -c %i "$context_file")" = "$context_inode"
    grep -qF 'ghp_FIXTURE' "$context_file" && false
    cp "$context_file" "$TMPDIR/context-before-show"
    PATH="$TMPDIR/sessionbin:$PATH" atyrode context show > "$TMPDIR/context-show"
    sed '/^## This machine$/,$d' "$TMPDIR/context-show" |
      diff "$TMPDIR/context-policy" -
    grep -qF 'development-x86_64-linux' "$TMPDIR/context-show"
    test -s "$TMPDIR/context-auth-probes"
    diff "$context_file" "$TMPDIR/context-before-show"
    PATH="$TMPDIR/sessionbin:$PATH" atyrode context |
      sed '/^Generated at /d' > "$TMPDIR/context-default"
    sed '/^Generated at /d' "$TMPDIR/context-show" |
      diff "$TMPDIR/context-default" -
    PATH="$TMPDIR/sessionbin:$PATH" atyrode context --json > "$TMPDIR/context-show.json"
    jq -e '
      .schemaVersion == 1
      and .command == "context"
      and .target == (env.XDG_CONFIG_HOME + "/agents/AGENTS.md")
      and .revision == "unknown"
      and .host.id == "development-x86_64-linux"
      and (.fleet | map(.id) | index("macbook") != null)
      and (.fleet | map(.id) | index("development-x86_64-linux") == null)
      and .authentication.gh.authenticated == false
      and .authentication.gh.acquire == "gh auth login"
      and .authentication.clever.authenticated == true
      and (.authentication | has("bitwarden") | not)
      and (.secrets.readable | length) == 0
      and .cloneRoot == null
      and .dotfilesCheckout == null
      and (.generatedAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))
    ' "$TMPDIR/context-show.json" >/dev/null
    # The fixture has a conventional checkout; diagnostics must not infer it.
    test -d "$HOME/nix-dotfiles/.git"
    diff "$context_file" "$TMPDIR/context-before-show"
    atyrode context render --json >/dev/null 2>&1 && false
    atyrode context render show >/dev/null 2>&1 && false

    # Real placed-file metadata, not mocked find output: sops can link the
    # generation root, a generator directory, and individual secret files.
    # Published per-machine and shared names must also work when directory
    # permissions permit lookup of known paths but prohibit enumeration.
    (
      secret_root="$TMPDIR/context-secrets"
      vars_root="$secret_root/run/secrets/vars"
      mkdir -p "$secret_root/run/secrets.d/1/vars" "$secret_root/targets/discovered"
      ln -s secrets.d/1 "$secret_root/run/secrets"
      mkdir -p "$vars_root/git-identity" "$vars_root/omp-auth-broker" \
        "$vars_root/omp-session-archive" \
        "$vars_root/dangling" "$vars_root/unreadable" \
        "$vars_root/not-file/value" "$vars_root/nested/deep"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$vars_root/git-identity/auth-key"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$secret_root/targets/token"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$secret_root/targets/discovered/value"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$secret_root/targets/unreadable"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$vars_root/nested/deep/value"
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$vars_root/top-level"
      chmod 000 "$secret_root/targets/unreadable"
      ln -s "$secret_root/targets/token" "$vars_root/omp-auth-broker/token"
      ln -s "$secret_root/targets/discovered" "$vars_root/discovered"
      ln -s "$secret_root/targets/unreadable" "$vars_root/git-identity/signing-key"
      ln -s "$secret_root/targets/missing" "$vars_root/omp-session-archive/restic.env"
      ln -s "$secret_root/targets/missing" "$vars_root/dangling/value"
      ln -s "$secret_root/targets/unreadable" "$vars_root/unreadable/value"
      export _ATYRODE_TEST_IDENTITY_ROOT="$secret_root"
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show --json \
        > "$TMPDIR/context-secrets.json" 2> "$TMPDIR/context-secrets.err"
      jq -e --arg root "$vars_root" '
        .secrets.readable == ([
          "discovered/value", "git-identity/auth-key", "omp-auth-broker/token"
        ] | map({name: ., path: ($root + "/" + .)}))
      ' "$TMPDIR/context-secrets.json" >/dev/null
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show \
        > "$TMPDIR/context-secrets.txt" 2>> "$TMPDIR/context-secrets.err"
      grep -qF "$vars_root/omp-auth-broker/token" "$TMPDIR/context-secrets.txt"
      if grep -qF 'FIXTURE_ONLY_CONTEXT_SECRET' "$TMPDIR/context-secrets.json" \
        "$TMPDIR/context-secrets.txt" "$TMPDIR/context-secrets.err"; then
        echo 'context disclosed a placed secret value' >&2
        exit 1
      fi
      # A public Clan output has directory metadata too, but must not become
      # a secret candidate merely because a file exists at that placed path.
      printf 'FIXTURE_ONLY_CONTEXT_SECRET\n' > "$vars_root/git-identity/auth-key.pub"
      chmod 0111 "$vars_root" "$vars_root/git-identity" "$vars_root/omp-auth-broker"
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show --json \
        > "$TMPDIR/context-secrets-private.json"
      jq -e --arg root "$vars_root" '
        .secrets.readable == ([
          "git-identity/auth-key", "omp-auth-broker/token"
        ] | map({name: ., path: ($root + "/" + .)}))
      ' "$TMPDIR/context-secrets-private.json" >/dev/null
      chmod 0700 "$vars_root" "$vars_root/git-identity" "$vars_root/omp-auth-broker"
      # A symlink at the vars root itself must work too, not only its parent.
      rm "$vars_root/git-identity/auth-key.pub"
      mv "$vars_root" "$secret_root/targets/vars"
      ln -s "$secret_root/targets/vars" "$vars_root"
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show --json \
        > "$TMPDIR/context-secrets-linked.json"
      diff <(jq -S '.secrets' "$TMPDIR/context-secrets.json") \
        <(jq -S '.secrets' "$TMPDIR/context-secrets-linked.json")
      rm -rf "$secret_root"
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show --json |
        jq -e '.secrets.readable == []' >/dev/null
    )

    # Refusals propagate through the public command without announcing a write
    # or replacing the old document. Apply must also retain the failed step.
    mv "$context_file" "$TMPDIR/context-link-target"
    cp "$TMPDIR/context-link-target" "$TMPDIR/context-preserved"
    ln -s "$TMPDIR/context-link-target" "$context_file"
    set +e
    atyrode context render >"$TMPDIR/context-refused.out" 2>"$TMPDIR/context-refused.err"
    refused_status="$?"
    atyrode apply --repo "$HOME/nix-dotfiles" \
      >"$TMPDIR/context-refused-apply.out" 2>"$TMPDIR/context-refused-apply.err"
    refused_apply_status="$?"
    set -e
    test "$refused_status" = 65
    test "$refused_apply_status" = 69
    test -L "$context_file"
    diff "$TMPDIR/context-preserved" "$TMPDIR/context-link-target"
    if grep -qF 'wrote ' "$TMPDIR/context-refused.err"; then exit 1; fi
    if grep -qF "wrote $context_file" "$TMPDIR/context-refused-apply.err"; then exit 1; fi
    rm "$context_file"
    mv "$TMPDIR/context-link-target" "$context_file"

    # An unchanged document does not need a writable directory; a real
    # replacement does, and failure must not be mistaken for a write.
    chmod 555 "$XDG_CONFIG_HOME/agents"
    set +e
    ${launcherAtyrode}/bin/atyrode context render >"$TMPDIR/context-unwritable.out" 2>"$TMPDIR/context-unwritable.err"
    unwritable_status="$?"
    set -e
    chmod 755 "$XDG_CONFIG_HOME/agents"
    test "$unwritable_status" != 0
    diff "$TMPDIR/context-preserved" "$context_file"
    if grep -qF 'wrote ' "$TMPDIR/context-unwritable.err"; then exit 1; fi

    # Exercise failures after temporary creation using the existing sourced
    # library seam, in a conditional (where Bash disables implicit errexit).
    # Neither partial rendering nor a failed chmod/rename may commit bytes;
    # cleanup must retain a different invocation's temporary and parent trap.
    for failure in policy chmod rename; do
      (
        source ${../../pkgs/atyrode/lib/context.sh}
        embedded_revision=feedfacefeedfacefeedfacefeedfacefeedface
        agents_policy=${../../modules/home/agents/AGENTS.md}
        say() { printf '%s\n' "$*" >&2; }
        case "$failure" in
          policy) agents_policy="$TMPDIR/absent-personal-policy" ;;
          chmod) chmod() { return 73; } ;;
          rename) mv() { return 74; } ;;
        esac
        trap 'touch "$TMPDIR/context-parent-exit"' EXIT
        printf 'other render\n' > "$XDG_CONFIG_HOME/agents/.AGENTS.md.other"
        if cmd_context render >"$TMPDIR/context-write-failed.out" 2>"$TMPDIR/context-write-failed.err"; then
          echo "context accepted a failed $failure step" >&2
          exit 1
        fi
        diff "$TMPDIR/context-preserved" "$context_file"
        if grep -qF 'wrote ' "$TMPDIR/context-write-failed.err"; then exit 1; fi
        test "$(cat "$XDG_CONFIG_HOME/agents/.AGENTS.md.other")" = 'other render'
        rm "$XDG_CONFIG_HOME/agents/.AGENTS.md.other"
        test -z "$(find "$XDG_CONFIG_HOME/agents" -name '.AGENTS.md.*' -print -quit)"
      )
      test -f "$TMPDIR/context-parent-exit"
      rm "$TMPDIR/context-parent-exit"
    done

    # Diagnostics are live, not a view of the deployed startup snapshot. Compare
    # both public formats with the healthy baseline, ignoring only display time.
    context_show_live() {
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show > "$TMPDIR/context-live"
      sed '/^Generated at /d' "$TMPDIR/context-live" |
        diff "$TMPDIR/context-default" -
      PATH="$TMPDIR/sessionbin:$PATH" atyrode context show --json > "$TMPDIR/context-live.json"
      diff <(jq -S 'del(.generatedAt)' "$TMPDIR/context-show.json") \
        <(jq -S 'del(.generatedAt)' "$TMPDIR/context-live.json")
    }

    # Health compares actual policy and known revision, not inventory age.
    # Missing, changed or manually replaced policy still requires the writer.
    context_probe() {
      atyrode doctor provisioning --json |
        jq -e --arg status "$1" --arg code "$2" '
          .surfaces[] | select(.id == "agent-context")
          | .status == $status and (.code // "") == $code
            and (if $status == "ok" then .remediation == null
                 elif $status == "degraded" then .remediation == "atyrode context render"
                 else .command == "atyrode context render" and .declinable == false end)
        ' >/dev/null
    }
    context_probe ok ""
    stamped_revision="$(sed -nE 's/^Generated at [^ ]+ from atyrode\/dotfiles revision ([^ ]+) by .*$/\1/p' "$context_file")"
    test -n "$stamped_revision"
    cp "$context_file" "$TMPDIR/context-fresh"
    sed -i "s/^Generated at [^ ]* /Generated at $(date -u -d '8 days ago' +%FT%TZ) /" "$context_file"
    context_probe ok ""
    printf '\nRetired diagnostic inventory\n' >> "$context_file"
    context_probe degraded context-stale
    context_show_live
    cp "$TMPDIR/context-fresh" "$context_file"
    # Development builds lack a published revision but still compare policy.
    sed -i 's/ revision [^ ]* by / revision 0123456789abcdef0123456789abcdef01234567 by /' "$context_file"
    if [[ "$stamped_revision" =~ ^[0-9a-f]{40}$ ]]; then
      context_probe degraded context-stale
    else
      context_probe ok ""
    fi
    cp "$TMPDIR/context-fresh" "$context_file"
    sed -i '1d' "$context_file"
    context_probe degraded context-stale
    # Exercise revision comparison with a published CLI, not just the unknown
    # revision used by the rest of this fixture.
    ${launcherAtyrode}/bin/atyrode context render >/dev/null
    sed -i "s/^Generated at [^ ]* /Generated at $(date -u -d '8 days ago' +%FT%TZ) /" "$context_file"
    ${launcherAtyrode}/bin/atyrode doctor provisioning --json |
      jq -e '.surfaces[] | select(.id == "agent-context") | .status == "ok"' >/dev/null
    sed -i 's/ revision [^ ]* by / revision feedfacefeedfacefeedfacefeedfacefeedface by /' "$context_file"
    ${launcherAtyrode}/bin/atyrode doctor provisioning --json |
      jq -e '.surfaces[] | select(.id == "agent-context")
        | .status == "degraded" and .code == "context-stale"' >/dev/null
    printf '# hand-written\n' > "$context_file"
    context_probe degraded context-unreadable
    context_show_live
    rm -f "$context_file"
    context_probe incomplete not-configured
    # Neither diagnostic format requires an earlier render or creates its file.
    context_show_live
    test ! -e "$context_file"
    # Off a terminal the review names the surface and the render step settles
    # it in the same run, so the machine never stays without one.
    atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/context-heal.err" ||
      { cat "$TMPDIR/context-heal.err" >&2; exit 1; }
    test -f "$context_file"
    context_probe ok ""

    # The durable half. A terminal scrolls; this is what a diagnosis reads
    # three weeks later, so it records the same story with timestamps and is
    # readable only by its owner.
    run_log="$(find "$XDG_STATE_HOME/atyrode/logs" -name '*-apply.log' | sort | tail -1)"
    test -n "$run_log"
    test -n "$(find "$run_log" -perm 600 -print -quit)"
    grep -qE 'run: env LC_ALL=C\.UTF-8 .*nh home switch' "$run_log"

    # provision names its targets, so a mistyped one cannot be mistaken for a
    # missing feature.
    atyrode provision nonsense 2>"$TMPDIR/provision-usage.err" && false
    grep -qF machine-key "$TMPDIR/provision-usage.err"

    # The archive is never offered: its environment file is a clan var, so
    # there is no ceremony this machine could run, only a generation an
    # operator device owes it or a fix for an archive that is placed but not
    # working. Every reading is a state of the environment file and the success
    # stamp, judged for a fleet machine because a portable profile has no var
    # at all.
    archive_probe() { # host status code [remediation]
      ATYRODE_HOST="$1" atyrode doctor provisioning --json |
        jq -e --arg status "$2" --arg code "$3" --arg remediation "''${4:-}" '
          .surfaces[] | select(.id == "omp-session-archive")
          | .status == $status and (.code // "") == $code
          and ($remediation == "" or .remediation == $remediation)
        ' >/dev/null ||
        { echo "atyrode: omp-session-archive on $1 did not match $2/$3 ''${4:-}" >&2; exit 1; }
    }
    archive_probe development-x86_64-linux not-applicable portable-profile
    archive_probe fixture-nixos degraded archive-input-unavailable
    # Environment placed but no success stamp: the archive has never run here.
    # That is configured-but-not-working, so it is told, never offered --
    # there is no yes/no in "your archive is broken", only a fix.
    mkdir -p "$XDG_CONFIG_HOME/omp-session-archive"
    printf "RESTIC_PASSWORD_FILE='%s'\n" "$XDG_CONFIG_HOME/omp-session-archive/repository-password" > "$XDG_CONFIG_HOME/omp-session-archive/restic.env"
    printf 'fixture-password\n' > "$XDG_CONFIG_HOME/omp-session-archive/repository-password"
    archive_probe fixture-nixos degraded never-succeeded 'atyrode archive push'
    archive_probe macbook degraded never-succeeded 'atyrode archive push'
    # A stamp older than the staleness window is degraded; a fresh one is fine.
    mkdir -p "$XDG_STATE_HOME/omp-session-archive"
    date -u -d '3 days ago' +%FT%TZ > "$XDG_STATE_HOME/omp-session-archive/last-success"
    archive_probe fixture-nixos degraded archive-stale 'journalctl --user -u omp-session-archive.service'
    archive_probe macbook degraded archive-stale 'atyrode archive push'
    printf 'not-a-timestamp\n' > "$XDG_STATE_HOME/omp-session-archive/last-success"
    archive_probe fixture-nixos degraded archive-timestamp-invalid
    date -u +%FT%TZ > "$XDG_STATE_HOME/omp-session-archive/last-success"
    archive_probe fixture-nixos ok ""
    # A recent success must not hide a lost or unreadable input.
    chmod 000 "$XDG_CONFIG_HOME/omp-session-archive/repository-password"
    archive_probe fixture-nixos degraded archive-input-unavailable
    chmod 600 "$XDG_CONFIG_HOME/omp-session-archive/repository-password"
    : > "$XDG_CONFIG_HOME/omp-session-archive/repository-password"
    archive_probe fixture-nixos degraded archive-input-unavailable
    printf 'fixture-password\n' > "$XDG_CONFIG_HOME/omp-session-archive/repository-password"
    cp "$XDG_CONFIG_HOME/omp-session-archive/restic.env" "$TMPDIR/valid-archive-env"
    printf 'RESTIC_REPOSITORY=x\n' > "$XDG_CONFIG_HOME/omp-session-archive/restic.env"
    archive_probe fixture-nixos degraded archive-config-invalid
    mv "$TMPDIR/valid-archive-env" "$XDG_CONFIG_HOME/omp-session-archive/restic.env"
    archive_probe fixture-nixos ok ""
    # Arming is an apply-owned mutation. A refused start must make the apply
    # fail, and the announced start is what shows the arm branch ran rather
    # than the skip for a missing environment file.
    set +e
    _ATYRODE_TEST_SYSTEMD_AVAILABLE=0 ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/apply-archive-arm.err"
    archive_status="$?"
    set -e
    test "$archive_status" = 69
    grep -qE '^  \$ .*fake-systemctl --user start omp-session-archive\.timer$' "$TMPDIR/apply-archive-arm.err"
    grep -qF 'now?' "$TMPDIR/apply-archive-arm.err" && false
    # A shell entered through wsl.exe names no user bus. The start must reach a
    # manager that runs all the same, and still fail where there is none.
    cat > "$TMPDIR/bin/bus-systemctl" <<'EOF'
    #!${pkgs.runtimeShell}
    case "$*" in
      *'start omp-session-archive.timer')
        [[ -n "''${XDG_RUNTIME_DIR:-}" ]] || exit 1
        printf '%s\n' "$XDG_RUNTIME_DIR" > "$TMPDIR/armed-through" ;;
      *) exec "$TMPDIR/bin/fake-systemctl" "$@" ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/bus-systemctl"
    arm_without_bus_variables() { # expected_status
      local status=0
      env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS \
        _ATYRODE_TEST_SYSTEMD_AVAILABLE=0 _ATYRODE_TEST_RUN_USER_DIR="$TMPDIR/run-user" \
        ATYRODE_SYSTEMCTL="$TMPDIR/bin/bus-systemctl" \
        atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/apply-archive-arm.err" || status="$?"
      test "$status" = "$1" || { cat "$TMPDIR/apply-archive-arm.err" >&2; return 1; }
    }
    user_runtime="$TMPDIR/run-user/''${_ATYRODE_TEST_EUID:-$(id -u)}"
    mkdir -p "$user_runtime"
    arm_without_bus_variables 69
    grep -qF 'could not arm the hourly archive timer' "$TMPDIR/apply-archive-arm.err"
    test ! -e "$TMPDIR/armed-through"
    # Bound by a relative name: a socket's path may be too long on Darwin.
    (cd "$user_runtime" && ${pkgs.python3.interpreter} -c 'import socket; socket.socket(socket.AF_UNIX).bind("bus")')
    arm_without_bus_variables 0
    grep -qxF "$user_runtime" "$TMPDIR/armed-through"
    rm -rf "$TMPDIR/run-user" "$TMPDIR/armed-through"
    rm -rf "$XDG_CONFIG_HOME/omp-session-archive" "$XDG_STATE_HOME/omp-session-archive"

    # The broker token is the same shape as the archive document: a shared
    # clan var an operator device generates and the next apply places behind
    # ~/.omp/auth-broker.token. The surface reads the link and the inventory
    # (fleet/auth-broker.json names the serving host; every other clan machine
    # tunnels) and never a vault; a portable profile has no var to read.
    broker_probe() { # host status code
      ATYRODE_HOST="$1" atyrode doctor provisioning --json |
        jq -e --arg status "$2" --arg code "$3" '
          .surfaces[] | select(.id == "omp-auth-broker")
          | .status == $status and (.code // "") == $code
        ' >/dev/null ||
        { echo "atyrode: omp-auth-broker on $1 was not $2/$3" >&2; exit 1; }
    }
    broker_probe development-x86_64-linux not-applicable portable-profile
    broker_probe fixture-nixos degraded not-generated
    ATYRODE_HOST=fixture-nixos atyrode doctor provisioning --json | jq -e --arg token "$HOME/.omp/auth-broker.token" '
      .surfaces[] | select(.id == "omp-auth-broker")
      | (.summary | startswith("tunnel mode, broker host dev-01: no bearer token at " + $token))
        and .remediation == "clan vars generate fixture-nixos (on an operator device), then atyrode apply"' >/dev/null
    mkdir -p "$HOME/.omp"
    printf 'BROKER-TOKEN-TEST' > "$HOME/.omp/auth-broker.token"
    broker_probe fixture-nixos ok ""
    ATYRODE_HOST=fixture-nixos atyrode doctor provisioning --json > "$TMPDIR/broker-placed.json"
    jq -e '.surfaces[] | select(.id == "omp-auth-broker")
      | .summary == "tunnel mode, broker host dev-01: bearer token placed"' "$TMPDIR/broker-placed.json" >/dev/null
    grep -qF 'BROKER-TOKEN-TEST' "$TMPDIR/broker-placed.json" && false
    rm "$HOME/.omp/auth-broker.token"

    (
      export _ATYRODE_TEST_IDENTITY_ROOT="$TMPDIR/osquery"
      export ATYRODE_SYSTEMCTL="$TMPDIR/bin/osquery-systemctl"
      export ATYRODE_LAUNCHCTL="$TMPDIR/bin/osquery-launchctl"
      export osquery_state=running
      cat > "$ATYRODE_SYSTEMCTL" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "$*" == 'show --property=LoadState,ActiveState -- osqueryd.service' ]] || exit 64
    : > "$TMPDIR/osquery-probed"
    case "$osquery_state" in
      running) printf 'LoadState=loaded\nActiveState=active\n' ;;
      inactive) printf 'LoadState=loaded\nActiveState=inactive\n' ;;
      missing) printf 'LoadState=not-found\nActiveState=inactive\n' ;;
      denied) printf 'Failed to connect to bus: Permission denied\n' >&2; exit 1 ;;
    esac
    EOF
      cat > "$ATYRODE_LAUNCHCTL" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "$*" == 'print system/org.nixos.osqueryd' ]] || exit 64
    : > "$TMPDIR/osquery-probed"
    case "$osquery_state" in
      running) printf 'system/org.nixos.osqueryd = {\n\tstate = running\n}\n' ;;
      inactive) printf 'system/org.nixos.osqueryd = {\n\tstate = not running\n}\n' ;;
      missing) printf 'Could not find service "org.nixos.osqueryd" in domain for system\n' >&2; exit 113 ;;
      denied) printf 'Permission denied\n' >&2; exit 1 ;;
    esac
    EOF
      chmod +x "$ATYRODE_SYSTEMCTL" "$ATYRODE_LAUNCHCTL"
      osquery_probe() { # host status daemon secret
        ATYRODE_HOST="$1" atyrode doctor provisioning --json \
          > "$TMPDIR/osquery.json" 2> "$TMPDIR/osquery.err"
        jq -e --arg status "$2" --arg daemon "$3" --arg secret "$4" '
          .pending == ([.surfaces[] | select(.status == "incomplete")] | length)
          and any(.surfaces[]; .id == "fleet-osquery" and .status == $status
            and (.daemon // "") == $daemon and (.enrollmentSecret // "") == $secret
            and .command == "" and .declinable == false)
        ' "$TMPDIR/osquery.json" >/dev/null ||
          { echo "Fleet osquery on $1 did not match $2/$3/$4" >&2; exit 1; }
        if grep -qF FIXTURE_ONLY_OSQUERY_SECRET "$TMPDIR/osquery.json" "$TMPDIR/osquery.err"; then
          echo 'Fleet osquery diagnostic exposed secret contents' >&2
          exit 1
        fi
      }
      osquery_probe development-x86_64-linux not-applicable "" ""
      test ! -e "$TMPDIR/osquery-probed"

      secret_dir="$_ATYRODE_TEST_IDENTITY_ROOT/run/secrets/vars/fleet-osquery"
      mkdir -p "$secret_dir"
      osquery_probe dev-01 degraded running missing
      # Placement may link into a generation. Metadata is observable even
      # when this account is unable to read the target file.
      secret_target="$_ATYRODE_TEST_IDENTITY_ROOT/root-only"
      printf 'FIXTURE_ONLY_OSQUERY_SECRET\n' > "$secret_target"
      chmod 000 "$secret_target"
      ln -s "$secret_target" "$secret_dir/enroll-secret"
      for osquery_host in dev-01 wsl macbook; do
        osquery_probe "$osquery_host" ok running present
      done
      # ci-01 enrolls with its own credential: the shared path does not satisfy
      # it, its own path does.
      osquery_probe ci-01 degraded running missing
      ci_secret_dir="$_ATYRODE_TEST_IDENTITY_ROOT/run/secrets/vars/fleet-osquery-ci-01"
      mkdir -p "$ci_secret_dir"
      ln -s "$secret_target" "$ci_secret_dir/enroll-secret"
      osquery_probe ci-01 ok running present
      chmod 000 "$secret_dir"
      osquery_probe dev-01 degraded running permission-unknown
      chmod 700 "$secret_dir"
      for osquery_host in wsl macbook; do
        osquery_state=inactive osquery_probe "$osquery_host" degraded not-active present
        osquery_state=missing osquery_probe "$osquery_host" degraded missing present
        osquery_state=denied osquery_probe "$osquery_host" degraded unknown present
      done
      osquery_state=inactive ATYRODE_HOST=macbook atyrode doctor provisioning |
        grep -F 'fleet-osquery: degraded — system/org.nixos.osqueryd is not active; Fleet enrollment secret at /run/secrets/vars/fleet-osquery/enroll-secret: present' >/dev/null
    )

    # The agent resource guard's visibility surface (#955): read-only, from the
    # user journal and /proc/meminfo. Stops over a fixed threshold are degraded,
    # the swap state is always reported, and an unreadable journal is never
    # mistaken for zero stops.
    (
      export XDG_CONFIG_HOME="$TMPDIR/guard-config"
      export ATYRODE_JOURNALCTL="$TMPDIR/bin/guard-journalctl"
      export _ATYRODE_TEST_MEMINFO="$TMPDIR/guard-meminfo"
      export ATYRODE_SYSTEMCTL="$TMPDIR/bin/guard-systemctl"
      export ATYRODE_HOST=fixture-nixos guard_journal=stops guard_stops=0 guard_refused=0 guard_system=not-found
      cat > "$ATYRODE_SYSTEMCTL" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "$*" == 'show --property=LoadState -- earlyoom.service' ]] || exit 64
    printf 'LoadState=%s\n' "$guard_system"
    EOF
      chmod +x "$ATYRODE_SYSTEMCTL"
      cat > "$ATYRODE_JOURNALCTL" <<'EOF'
    #!${pkgs.runtimeShell}
    # The system service is read from the system journal, the per-user one from
    # the user journal; asking the wrong one is a failure of the probe.
    if [[ "$guard_system" == loaded ]]; then
      [[ "$*" == "-u earlyoom.service --since 24 hours ago -o cat --no-pager" ]] || exit 64
    else
      [[ "$*" == "--user -u atyrode-earlyoom.service --since 24 hours ago -o cat --no-pager" ]] || exit 64
    fi
    case "$guard_journal" in
      denied) printf 'No journal files were opened due to insufficient permissions.\n'; exit 0 ;;
      hint) printf 'Hint: You are currently not seeing messages from other users and the system.\n      Users in groups adm, systemd-journal can see all messages.\n-- No entries --\n'; exit 0 ;;
      failed) printf 'Failed to open journal\n' >&2; exit 1 ;;
    esac
    # Refused kills log "sending" too but never "exited after": attempts, not stops.
    i=0
    while [[ "$i" -lt "$guard_refused" ]]; do
      printf 'sending SIGTERM to process 900%s uid 995 "bun": oom_score 900, VmRSS 3000 MiB, cmdline "bun"\n' "$i"
      printf 'kill failed: Operation not permitted\n'
      i=$((i + 1))
    done
    i=0
    while [[ "$i" -lt "$guard_stops" ]]; do
      printf 'low memory! at or below SIGTERM limits: mem 15.00%%, swap 20.00%%\n'
      printf 'sending SIGTERM to process %s uid 1000 "node": oom_score 1158, oom_score_adj 200, VmRSS 2796 MiB, cmdline "node x"\n' "$i"
      printf 'kill_release: pid=%s: process_mrelease pidfd=4 success\n' "$i"
      printf 'process %s exited after 0.100 seconds\n' "$i"
      i=$((i + 1))
    done
    EOF
      chmod +x "$ATYRODE_JOURNALCTL"
      printf 'SwapTotal:             0 kB\nSwapFree:              0 kB\n' > "$_ATYRODE_TEST_MEMINFO"
      guard_probe() { # status code stops-or-null summary-fragment
        atyrode doctor provisioning --json > "$TMPDIR/guard.json" 2> "$TMPDIR/guard.err" ||
          { echo "memory-guard: doctor failed" >&2; cat "$TMPDIR/guard.err" >&2; exit 1; }
        jq -e --arg status "$1" --arg code "$2" --arg stops "$3" --arg fragment "$4" '
          any(.surfaces[]; .id == "memory-guard" and .status == $status
            and (.code // "") == $code and .declinable == false and .command == ""
            and (if $stops == "null" then .stopsLast24Hours == null
                 else .stopsLast24Hours == ($stops | tonumber) end)
            and .stopThreshold == 10 and (.summary | contains($fragment)))
        ' "$TMPDIR/guard.json" >/dev/null ||
          { echo "memory-guard did not match $1/$2/$3/$4" >&2; cat "$TMPDIR/guard.json" >&2; exit 1; }
      }
      # No guard unit: nothing to report, and the journal is never consulted.
      guard_probe not-applicable guard-not-installed null 'runs no agent resource guard'
      mkdir -p "$XDG_CONFIG_HOME/systemd/user"
      : > "$XDG_CONFIG_HOME/systemd/user/atyrode-earlyoom.service"
      guard_probe ok "" 0 'ended 0 processes in the last 24 hours (threshold 10); 0 kill attempts failed; no swap'
      guard_stops=10 guard_probe ok "" 10 'ended 10 processes'
      guard_stops=11 guard_probe degraded guard-stopping-work 11 'ended 11 processes in the last 24 hours (more than 10); 0 kill attempts failed; no swap'
      jq -e '.surfaces[] | select(.id == "memory-guard")
        | .remediation | contains("journalctl --user -u atyrode-earlyoom.service")
          and contains("no swap, so the guard acts on the memory floor alone")' "$TMPDIR/guard.json" >/dev/null
      printf 'SwapTotal:       8388608 kB\nSwapFree:        6291456 kB\n' > "$_ATYRODE_TEST_MEMINFO"
      guard_stops=11 guard_probe degraded guard-stopping-work 11 'swap 8.0 GiB, 25% used'
      jq -e '.surfaces[] | select(.id == "memory-guard")
        | .swapKiB == {total: 8388608, free: 6291456}
          and (.remediation | contains("no swap") | not)' "$TMPDIR/guard.json" >/dev/null
      guard_stops=3 guard_probe ok "" 3 'swap 8.0 GiB, 25% used'
      # Refused kills are attempts that freed nothing: reported apart, never
      # counted as stops (50 refused attempts and 2 stops is an ok machine).
      guard_stops=2 guard_refused=50 guard_probe ok "" 2 'ended 2 processes in the last 24 hours (threshold 10); 50 kill attempts failed'
      jq -e '.surfaces[] | select(.id == "memory-guard") | .failedKillsLast24Hours == 50' "$TMPDIR/guard.json" >/dev/null
      guard_stops=0 guard_refused=50 guard_probe ok "" 0 '50 kill attempts failed'
      guard_journal=denied guard_probe degraded journal-unavailable null 'could not be counted'
      guard_journal=failed guard_probe degraded journal-unavailable null 'could not be counted'
      # dev-01's host-wide guard: earlyoom.service is loaded, the system journal
      # is read, and it wins even when a stale user unit is still linked.
      guard_system=loaded guard_stops=11 guard_probe degraded guard-stopping-work 11 'ended 11 processes'
      jq -e '.surfaces[] | select(.id == "memory-guard") | .scope == "system"
        and (.remediation | startswith("journalctl -u earlyoom.service;"))' "$TMPDIR/guard.json" >/dev/null
      rm "$XDG_CONFIG_HOME/systemd/user/atyrode-earlyoom.service"
      guard_system=loaded guard_stops=2 guard_refused=7 guard_probe ok "" 2 '7 kill attempts failed'
      # Outside the groups that may read the system journal, journalctl prints
      # a hint instead of the permission notice: still unreadable, never zero.
      guard_system=loaded guard_journal=hint guard_probe degraded journal-unavailable null 'system journal unreadable'
      guard_system=not-found guard_probe not-applicable guard-not-installed null 'runs no agent resource guard'
      : > "$XDG_CONFIG_HOME/systemd/user/atyrode-earlyoom.service"
      # The text report carries the same verdict.
      guard_stops=11 atyrode doctor provisioning |
        grep -F 'memory-guard: degraded — the guard ended 11 processes in the last 24 hours (more than 10); 0 kill attempts failed; swap 8.0 GiB, 25% used' >/dev/null
    )

    # The Git identity is a clan var: on a portable profile it is not
    # applicable, and apply neither offers nor asks anything about it.
    atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/git-identity-quiet.err" ||
      { cat "$TMPDIR/git-identity-quiet.err" >&2; exit 1; }
    atyrode doctor provisioning --json |
      jq -e '.surfaces[] | select(.id == "git-identity")
        | .status == "not-applicable" and .code == "portable-profile"' >/dev/null
    # Redirected diagnostics do not turn terminal input into a detached apply.
    # The supervised handoff must still keep the forwarded environment private.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    live_out="$(_ATYRODE_TEST_SYSTEMD_AVAILABLE=1 \
      ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run" \
      ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      ${pkgs.python3.interpreter} -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
      ${pkgs.runtimeShell} -c 'atyrode apply --repo "$HOME/nix-dotfiles" 2>"$TMPDIR/live-job-stderr"' </dev/null)" ||
      { printf '%s\n' "$live_out" >&2; exit 1; }
    if grep -qF -- '--setenv=PATH=' <<<"$live_out"; then
      echo 'the systemd handoff printed its forwarded environment to the terminal' >&2
      exit 1
    fi
    live_job="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    jq -e '.live and (.originTty | length > 0)' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$live_job/metadata.json" >/dev/null
    jq -e '.phase == "succeeded" and .exitCode == 0 and .activationCompleted == true' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$live_job/result.json" >/dev/null
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"

    # A command an agent runs is not at a terminal even when its shell has a
    # pseudo-terminal. Without a settings choice, apply would overwrite live
    # settings unasked, so it refuses during validation: nothing is built and
    # nothing is asked, and the remedy names the preview and both choices.
    rm -f "$TMPDIR/nh-args" "$TMPDIR/nh-activations"
    agent_pty=(timeout 60 ${pkgs.python3.interpreter} -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))')
    refute_agent_prompt() { # transcript
      if grep -qE '\[(Y/n|y/N)\]' "$1"; then
        echo "an agent's apply asked a question: $1" >&2
        exit 1
      fi
    }
    agent_status=0
    OMPCODE=1 "''${agent_pty[@]}" ${pkgs.runtimeShell} -c 'atyrode apply --repo "$HOME/nix-dotfiles"' \
      </dev/null >"$TMPDIR/agent-refused.out" 2>&1 || agent_status=$?
    test "$agent_status" = 64
    grep -qF -- '--preview-json' "$TMPDIR/agent-refused.out"
    grep -qF -- '--settings keep' "$TMPDIR/agent-refused.out"
    grep -qF -- '--settings declared' "$TMPDIR/agent-refused.out"
    grep -qF 'OMPCODE is set' "$TMPDIR/agent-refused.out"
    refute_agent_prompt "$TMPDIR/agent-refused.out"
    test ! -e "$TMPDIR/nh-args"
    test ! -e "$TMPDIR/nh-activations"
    # The previews it recommends, and an explicit choice, are not refused.
    OMPCODE=1 "''${agent_pty[@]}" ${pkgs.runtimeShell} -c 'atyrode apply --repo "$HOME/nix-dotfiles" --preview-json --settings keep' \
      </dev/null >"$TMPDIR/agent-preview.out" 2>&1
    test -s "$TMPDIR/nh-args"
    test ! -e "$TMPDIR/nh-activations"
    rm -f "$TMPDIR/nh-args"
    OMPCODE=1 "''${agent_pty[@]}" ${pkgs.runtimeShell} -c 'atyrode apply --repo "$HOME/nix-dotfiles" --settings keep' \
      </dev/null >"$TMPDIR/agent-keep.out" 2>&1
    test -s "$TMPDIR/nh-activations"
    refute_agent_prompt "$TMPDIR/agent-keep.out"
    # The supervised job is detached from the terminal an agent merely holds.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd" "$TMPDIR/nh-activations"
    _ATYRODE_TEST_SYSTEMD_AVAILABLE=1 \
      ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run" \
      ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      OMPCODE=1 "''${agent_pty[@]}" ${pkgs.runtimeShell} -c 'atyrode apply --repo "$HOME/nix-dotfiles" --settings keep' \
      </dev/null >"$TMPDIR/agent-job.out" 2>&1
    agent_job="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    jq -e '(.live | not) and .originTty == ""' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$agent_job/metadata.json" >/dev/null
    for _ in $(seq 300); do
      [[ -e "$XDG_STATE_HOME/atyrode/apply-jobs/$agent_job/result.json" ]] && break
      sleep 0.1
    done
    jq -e '.phase == "succeeded" and .exitCode == 0 and .activationCompleted == true' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$agent_job/result.json" >/dev/null
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd" "$TMPDIR/nh-activations" "$TMPDIR/nh-args"

    printf '%s\n' sentinel > "$XDG_STATE_HOME/atyrode/dotfiles-config"
    export ATYRODE_NH_FAIL=1
    rm -f "$TMPDIR/nh-activations"
    if atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/nh-fail.err"; then
      echo 'failed activation unexpectedly succeeded' >&2
      exit 1
    fi
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = sentinel
    test ! -e "$TMPDIR/nh-activations"
    unset ATYRODE_NH_FAIL

    # A file that Home Manager can neither replace nor back up stops apply
    # before anything is activated, and is named. A dry run says so as well.
    (
      export ATYRODE_TEST_CANDIDATE=${blockedCandidate}
      in_the_way="$HOME/.fixturerc ($HOME/.fixturerc.backup exists)"
      printf 'rewritten by an app\n' > "$HOME/.fixturerc"
      printf 'older\n' > "$HOME/.fixturerc.backup"
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/blocked-home.err"
      blocked_status="$?"
      set -e
      test "$blocked_status" = 69
      test ! -e "$TMPDIR/nh-activations"
      grep -qF "$in_the_way" "$TMPDIR/blocked-home.err"
      atyrode apply --repo "$HOME/nix-dotfiles" --dry-run >/dev/null 2>"$TMPDIR/blocked-home-dry.err"
      grep -qF "$in_the_way" "$TMPDIR/blocked-home-dry.err"
      # With the name free, Home Manager backs the file up itself.
      rm "$HOME/.fixturerc.backup"
      atyrode apply --repo "$HOME/nix-dotfiles" --dry-run >/dev/null 2>"$TMPDIR/free-home.err"
      if grep -qF .fixturerc "$TMPDIR/free-home.err"; then
        echo 'a file that can be backed up must not be reported' >&2
        exit 1
      fi
      rm "$HOME/.fixturerc"
    )

    atyrode apply --repo "$HOME/nix-dotfiles" --dry-run >/dev/null
    grep -F -- "home switch path:$(cat "$TMPDIR/runtime-adapter-path") --configuration development-x86_64-linux" \
      "$TMPDIR/nh-args" >/dev/null
    grep -qF "inputs.dotfiles.url = \"path:$HOME/nix-dotfiles\"" "$TMPDIR/runtime-adapter/flake.nix"
    grep -F -- '--dry' "$TMPDIR/nh-args" >/dev/null
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = sentinel

    preview="$(atyrode apply --repo "$HOME/nix-dotfiles" --preview-json --settings keep 2>"$TMPDIR/preview.err")"
    jq -e '
      .schemaVersion == 1
      and .host == "development-x86_64-linux"
      and .system == "x86_64-linux"
      and .resolvedRevision == "0123456789abcdef0123456789abcdef01234567"
      and .status == "built"
      and (.packages.added | map(.changeKind) == ["added"])
      and (.packages.updated | map(.changeKind) == ["upgraded", "downgraded", "changed"])
      and (.packages.removed | map(.changeKind) == ["removed"])
      and .storePaths == {previous:7529,resulting:7536,added:5054,removed:5047}
      and .closure == {previous:"1.50 GiB",resulting:"1.49 GiB",delta:"-5.59 MiB"}
      and .generations.previous == "/nix/store/old-home-manager-generation"
      and .generations.new == "/nix/store/new-home-manager-generation"
      and ([.technical[] | contains("Finished at") or contains("⏱")] | any | not)
    ' <<< "$preview" >/dev/null
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = sentinel
    grep -qE '^\$ env LC_ALL=C.UTF-8 .*nh home switch .* --dry$' "$TMPDIR/preview.err"

    for settings_arg in "" invalid; do
      settings_status=0
      atyrode apply --settings ''${settings_arg:+"$settings_arg"} >"$TMPDIR/settings-usage.out" 2>"$TMPDIR/settings-usage.err" ||
        settings_status=$?
      test "$settings_status" = 64
      grep -Fx 'atyrode: --settings requires declared or keep' "$TMPDIR/settings-usage.err"
    done

    # Package-version output cannot authorize a service restart. These real
    # command-boundary cases inspect different immutable generation trees.
    (
      export ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl"
      export ATYRODE_TEST_CANDIDATE=${ownerNew}
      ln -sfn ${ownerOld} "$XDG_STATE_HOME/home-manager/gcroots/current-home"
      rm -f "$TMPDIR/nh-activations"
      owner_preview="$(atyrode apply --repo "$HOME/nix-dotfiles" --preview-json)"
      jq -e '.disruption.status == "blocked" and
        any(.disruption.effects[]; .service == "docker.service" and
          .protected and (.action == "restart" or .action == "stop"))' \
        <<<"$owner_preview" >/dev/null
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>"$TMPDIR/owner-refused.err"
      refused_status="$?"
      set -e
      test "$refused_status" = 69
      test ! -e "$TMPDIR/nh-activations"
      test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = sentinel

      # An absence-based preview is stale if the owner returns before the locked apply.
      inactive_preview="$(ATYRODE_TEST_OWNER_ACTIVE=inactive atyrode apply --repo "$HOME/nix-dotfiles" --preview-json)"
      inactive_fingerprint="$(jq -er '.disruption | select(.status == "safe") | .fingerprint' <<<"$inactive_preview")"
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" --expected-disruption "$inactive_fingerprint" >/dev/null 2>&1
      returned_owner_status="$?"
      set -e
      test "$returned_owner_status" = 69
      test ! -e "$TMPDIR/nh-activations"
      ATYRODE_TEST_OWNER_ACTIVE=inactive atyrode apply --repo "$HOME/nix-dotfiles" \
        --expected-disruption "$inactive_fingerprint" >/dev/null 2>&1
      test -s "$TMPDIR/nh-activations"
      rm "$TMPDIR/nh-activations"

      export ATYRODE_TEST_CANDIDATE=${scopedNew}
      ln -sfn ${scopedOld} "$XDG_STATE_HOME/home-manager/gcroots/current-home"
      scoped_preview="$(atyrode apply --repo "$HOME/nix-dotfiles" --preview-json --scope user:caddy.service)"
      fingerprint="$(jq -er '.disruption | select(.status == "safe") | .fingerprint' <<<"$scoped_preview")"
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" --scope user:other.service >/dev/null 2>&1
      scope_status="$?"
      set -e
      test "$scope_status" = 69
      test ! -e "$TMPDIR/nh-activations"

      # A different running generation invalidates the fingerprint even when
      # the candidate and its package-version diff stayed the same.
      ln -sfn "$ATYRODE_TEST_CURRENT" "$XDG_STATE_HOME/home-manager/gcroots/current-home"
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" --expected-disruption "$fingerprint" >/dev/null 2>&1
      stale_status="$?"
      set -e
      test "$stale_status" = 65
      test ! -e "$TMPDIR/nh-activations"

      export ATYRODE_TEST_CANDIDATE=${unknownCandidate}
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>&1
      unknown_status="$?"
      set -e
      test "$unknown_status" = 69
      test ! -e "$TMPDIR/nh-activations"

      export ATYRODE_TEST_CANDIDATE=${scopedNew}
      export ATYRODE_GEN_PROFILE="$TMPDIR/guard-existing-profile"
      touch "$ATYRODE_GEN_PROFILE"
      rm "$XDG_STATE_HOME/home-manager/gcroots/current-home"
      set +e
      atyrode apply --repo "$HOME/nix-dotfiles" >/dev/null 2>&1
      unknown_current_status="$?"
      set -e
      test "$unknown_current_status" = 69
      test ! -e "$TMPDIR/nh-activations"
      ln -s "$ATYRODE_TEST_CURRENT" "$XDG_STATE_HOME/home-manager/gcroots/current-home"
    )

    # An operator at the terminal is offered the maintenance a refusal would
    # leave to them. The same blocked report that refuses an unattended run
    # (docker restart under a protected owner) is drained, activated and
    # restored here, each answer typed on a real pseudo-terminal.
    cat > "$TMPDIR/pty-run.py" <<'PY'
    import os
    import select
    import signal
    import subprocess
    import sys
    import time

    answers, transcript, command = sys.argv[1], sys.argv[2], sys.argv[4:]
    terminal, slave = os.openpty()
    # The first answers are the ones the case is about; any later prompt
    # (optional provisioning offers) is declined rather than left to hang.
    os.write(terminal, (answers.replace(",", "\n") + "\n" + "n\n" * 12).encode())
    process = subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    os.close(slave)
    captured = b""
    deadline = time.monotonic() + 240
    while True:
        ready = select.select([terminal], [], [], 0.1)[0]
        if ready:
            try:
                chunk = os.read(terminal, 65536)
            except OSError:
                chunk = b""
            captured += chunk
            # End of terminal output: every holder of the slave has exited.
            if not chunk:
                process.wait()
                break
        if process.poll() is not None and not ready:
            break
        if time.monotonic() > deadline:
            os.killpg(process.pid, signal.SIGKILL)
            captured += b"\npty-run: timed out\n"
            process.wait()
            break
    with open(transcript, "wb") as handle:
        handle.write(captured.replace(b"\r", b""))
    sys.exit(process.returncode)
    PY
    cat > "$TMPDIR/bin/maint-systemctl" <<'EOF'
    #!${pkgs.runtimeShell}
    scope=system
    clean=()
    for argument in "$@"; do
      if [[ "$argument" == --user ]]; then scope=user; else clean+=("$argument"); fi
    done
    verb="''${clean[0]:-}"
    units=()
    for argument in "''${clean[@]:1}"; do
      [[ "$argument" == -* ]] || units+=("$argument")
    done
    state="$TMPDIR/maint"
    case "$verb" in
      show-environment) exit 64 ;;
      show)
        case "$*" in
          *LoadState,ActiveState*)
            if [[ -e "$state/docker.service" ]]; then
              printf 'LoadState=loaded\nActiveState=active\n'
            else
              printf 'LoadState=loaded\nActiveState=inactive\n'
            fi
            ;;
          *TriggeredBy*) printf 'docker.socket\n' ;;
        esac
        ;;
      stop)
        printf '%s stop %s\n' "$scope" "''${units[*]}" >> "$state/log"
        for unit in "''${units[@]}"; do rm -f "$state/$unit"; done
        ;;
      start)
        printf '%s start %s\n' "$scope" "''${units[*]}" >> "$state/log"
        [[ "''${MAINT_START_FAIL:-0}" != 1 ]] || exit 1
        for unit in "''${units[@]}"; do : > "$state/$unit"; done
        ;;
      is-active)
        if [[ -e "$state/''${units[-1]}" ]]; then
          printf 'active\n'
        else
          printf 'inactive\n'
          exit 3
        fi
        ;;
      is-enabled) printf 'enabled\n' ;;
      *) exit 64 ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/maint-systemctl"
    maint_reset() {
      rm -rf "$TMPDIR/maint" "$TMPDIR/nh-activations"
      mkdir -p "$TMPDIR/maint"
      : > "$TMPDIR/maint/docker.service"
      : > "$TMPDIR/maint/docker.socket"
      : > "$TMPDIR/maint/log"
      sentinel_before="$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")"
    }
    # Negative assertions that fail the check: a bare `! grep` or the first
    # half of `test && test` is exempt from errexit.
    refute_grep() { # text file
      if grep -qF -- "$1" "$2"; then
        echo "unexpected '$1' in $2" >&2
        exit 1
      fi
    }
    assert_absent() { # path
      if [[ -e "$1" ]]; then
        echo "unexpected $1" >&2
        exit 1
      fi
    }
    (
      export ATYRODE_SYSTEMCTL="$TMPDIR/bin/maint-systemctl"
      export _ATYRODE_TEST_SYSTEMD_AVAILABLE=0
      # Transcripts are matched as text; colour escapes would split a prompt.
      export NO_COLOR=1
      export ATYRODE_TEST_CANDIDATE=${ownerNew}
      ln -sfn ${ownerOld} "$XDG_STATE_HOME/home-manager/gcroots/current-home"
      apply_argv=(atyrode apply --repo "$HOME/nix-dotfiles")
      pty=(${pkgs.python3.interpreter} "$TMPDIR/pty-run.py")

      # Yes: stopped (socket with its service), re-previewed safe, activated,
      # started again, and the operator is told what happened.
      maint_reset
      "''${pty[@]}" y "$TMPDIR/maint-yes.out" -- "''${apply_argv[@]}"
      grep -F 'user:docker.service -- it runs the development hub' "$TMPDIR/maint-yes.out"
      test "$(grep -cF 'Stop them now so the update can restart them? [y/N]' "$TMPDIR/maint-yes.out")" = 1
      test "$(cat "$TMPDIR/maint/log")" = "$(printf '%s\n' 'user stop docker.socket docker.service' 'user start docker.socket docker.service')"
      test -s "$TMPDIR/nh-activations"
      grep -F 'started again: user:docker.service' "$TMPDIR/maint-yes.out"
      test -e "$TMPDIR/maint/docker.service"
      echo '--- sample: Docker drain, answered yes ---'
      grep -E 'protected|Stop them|stopped for this update|started again|\$ ' "$TMPDIR/maint-yes.out" | sed 's/^/    /'

      # No: refused as before, nothing stopped, and the commands to run.
      maint_reset
      set +e
      "''${pty[@]}" n "$TMPDIR/maint-no.out" -- "''${apply_argv[@]}"
      status="$?"
      set -e
      test "$status" = 69
      test "$(cat "$TMPDIR/maint/log")" = ""
      test ! -e "$TMPDIR/nh-activations"
      grep -F 'systemctl --user stop docker.socket docker.service' "$TMPDIR/maint-no.out"
      grep -F 'activation refused: it would disrupt a protected service' "$TMPDIR/maint-no.out"

      # Unattended: the same refusal, no prompt, nothing stopped; hints only.
      maint_reset
      set +e
      "''${apply_argv[@]}" </dev/null >"$TMPDIR/maint-unattended.out" 2>&1
      status="$?"
      set -e
      test "$status" = 69
      test "$(cat "$TMPDIR/maint/log")" = ""
      test ! -e "$TMPDIR/nh-activations"
      refute_grep 'Stop them now' "$TMPDIR/maint-unattended.out"
      grep -F 'systemctl --user stop docker.socket docker.service' "$TMPDIR/maint-unattended.out"

      # Bound to a fingerprint or a scope, the run is automation: no offer and
      # nothing stopped, whatever the terminal holds.
      maint_reset
      set +e
      "''${pty[@]}" y "$TMPDIR/maint-bound.out" -- "''${apply_argv[@]}" --expected-disruption "$(printf '%064d' 0)"
      status="$?"
      set -e
      test "$status" = 69
      refute_grep 'Stop them now' "$TMPDIR/maint-bound.out"
      test "$(cat "$TMPDIR/maint/log")" = ""
      assert_absent "$TMPDIR/nh-activations"
      maint_reset
      set +e
      "''${pty[@]}" y "$TMPDIR/maint-scoped.out" -- "''${apply_argv[@]}" --scope user:docker.service
      status="$?"
      set -e
      test "$status" = 69
      refute_grep 'Stop them now' "$TMPDIR/maint-scoped.out"
      test "$(cat "$TMPDIR/maint/log")" = ""
      assert_absent "$TMPDIR/nh-activations"

      # Activation fails after the stop: the units are started again before exit.
      maint_reset
      set +e
      ATYRODE_NH_FAIL_SWITCH=1 "''${pty[@]}" y "$TMPDIR/maint-fail.out" -- "''${apply_argv[@]}"
      status="$?"
      set -e
      test "$status" != 0
      test "$(cat "$TMPDIR/maint/log")" = "$(printf '%s\n' 'user stop docker.socket docker.service' 'user start docker.socket docker.service')"
      grep -F 'started again: user:docker.service' "$TMPDIR/maint-fail.out"
      test -e "$TMPDIR/maint/docker.service"
      test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = "$sentinel_before"

      # ...and one that cannot be started again says so, with the command.
      maint_reset
      set +e
      MAINT_START_FAIL=1 ATYRODE_NH_FAIL_SWITCH=1 "''${pty[@]}" y "$TMPDIR/maint-startfail.out" -- "''${apply_argv[@]}"
      set -e
      grep -F 'could not be started:' "$TMPDIR/maint-startfail.out"
      grep -F 'user:docker.service' "$TMPDIR/maint-startfail.out"
      grep -F 'start it with: systemctl --user start docker.service' "$TMPDIR/maint-startfail.out"

      # A blocked report with another refusal never offers the drain.
      export ATYRODE_TEST_CANDIDATE=${ownerUnknownNew}
      maint_reset
      set +e
      "''${pty[@]}" y "$TMPDIR/maint-extra.out" -- "''${apply_argv[@]}"
      status="$?"
      set -e
      test "$status" = 69
      refute_grep 'Stop them now' "$TMPDIR/maint-extra.out"
      test "$(cat "$TMPDIR/maint/log")" = ""
      assert_absent "$TMPDIR/nh-activations"
      export ATYRODE_TEST_CANDIDATE=${ownerNew}
    )
    ln -sfn "$ATYRODE_TEST_CURRENT" "$XDG_STATE_HOME/home-manager/gcroots/current-home"
    rm -rf "$TMPDIR/maint" "$TMPDIR/nh-activations"

    # The target revision must govern the whole apply, including host
    # resolution and post-switch diagnostics, even when the launcher is old.
    cat > "$TMPDIR/bin/handoff-nix" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "$*" == 'build --no-link --print-out-paths github:atyrode/dotfiles/feedfacefeedfacefeedfacefeedfacefeedface#atyrode' ]] || exit 64
    printf '%s\n' ${targetAtyrode}
    EOF
    chmod +x "$TMPDIR/bin/handoff-nix"
    ATYRODE_NIX="$TMPDIR/bin/handoff-nix" ${launcherAtyrode}/bin/atyrode apply --json \
      > "$TMPDIR/handoff.out" 2> "$TMPDIR/handoff.err"
    grep -q 'revision feedfacefeedfacefeedfacefeedfacefeedface by' "$context_file"
    sed '/^Generated at /d' "$context_file" | diff "$TMPDIR/candidate-context-policy" -
    if grep -qE 'remaining.*agent-context|context-stale' "$TMPDIR/handoff.err"; then
      echo 'published handoff left a false context blocker' >&2
      exit 1
    fi
    rm "$TMPDIR/bin/handoff-nix"
    printf '%s\n' sentinel > "$XDG_STATE_HOME/atyrode/dotfiles-config"
    atyrode apply --plan --json | jq -e '
      .source == "remote"
      and .revision == "feedfacefeed"
      and .resolvedRevision == "feedfacefeedfacefeedfacefeedfacefeedface"
      and .installable == "github:atyrode/dotfiles/feedfacefeedfacefeedfacefeedfacefeedface#development-x86_64-linux"
      and (.dirty | not)
      and .repository == "github:atyrode/dotfiles"
    ' >/dev/null
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = sentinel

    atyrode apply >/dev/null
    # A portable profile activates through its runtime adapter flake, whose
    # dotfiles input pins the resolved revision; nh home receives the adapter
    # bare, since a #fragment form is passed to nix verbatim and fails
    # attribute resolution.
    grep -Fx -- "home switch $ATYRODE_TEST_CANDIDATE --backup-extension backup --diff always" \
      "$TMPDIR/nh-args" >/dev/null
    grep -qF 'inputs.dotfiles.url = "github:atyrode/dotfiles/feedfacefeedfacefeedfacefeedfacefeedface"' \
      "$TMPDIR/runtime-adapter/flake.nix"
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = development-x86_64-linux

    # The user manager, not the invoking terminal, owns a mutating apply. Kill
    # the waiting CLI while nh is blocked and prove the private worker still
    # publishes its result. Active apply units also reject overlap.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    rm -f "$TMPDIR/nh-started"
    export _ATYRODE_TEST_SYSTEMD_AVAILABLE=1
    export ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run"
    export ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl"
    ATYRODE_NH_DELAY=1 atyrode apply --repo "$HOME/nix-dotfiles" \
      >"$TMPDIR/detached-apply.out" 2>"$TMPDIR/detached-apply.err" &
    apply_caller="$!"
    for _ in $(seq 1 100); do
      [[ ! -e "$TMPDIR/nh-started" ]] || break
      sleep 0.05
    done
    test -e "$TMPDIR/nh-started"
    set +e
    atyrode apply --repo "$HOME/nix-dotfiles" >"$TMPDIR/overlap.out" 2>"$TMPDIR/overlap.err"
    overlap_status="$?"
    set -e
    test "$overlap_status" = 69
    kill "$apply_caller"
    wait "$apply_caller" 2>/dev/null || true
    job_id="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    # Build and switch are separate backend calls, followed by the normal convergence probes.
    for _ in $(seq 1 600); do
      [[ ! -e "$XDG_STATE_HOME/atyrode/apply-jobs/$job_id/result.json" ]] || break
      sleep 0.05
    done
    if [[ ! -e "$XDG_STATE_HOME/atyrode/apply-jobs/$job_id/result.json" ]]; then
      cat "$XDG_STATE_HOME/atyrode/apply-jobs/$job_id/output.log" >&2
      echo 'detached worker did not publish its result within 30 seconds' >&2
      exit 1
    fi
    jq -e '.phase == "succeeded" and .exitCode == 0' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$job_id/result.json" >/dev/null
    apply_status="$(atyrode apply-status "$job_id" --json)"
    jq -e '
      .jobId == $job
      and .phase == "succeeded"
      and .result.exitCode == 0
      and (.output | contains("detached activation completed"))
    ' --arg job "$job_id" <<<"$apply_status" >/dev/null
    grep -F -- '--collect' "$TMPDIR/fake-systemd/run-args" >/dev/null
    grep -F -- '--service-type=exec' "$TMPDIR/fake-systemd/run-args" >/dev/null
    if grep -F -- '--pty' "$TMPDIR/fake-systemd/run-args" >/dev/null; then
      echo 'a detached apply was handed a terminal it has no operator for' >&2
      exit 1
    fi
    jq -e '.live == false' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$job_id/metadata.json" >/dev/null
    grep -F -- '/bin/atyrode __apply-job' "$TMPDIR/fake-systemd/run-args" >/dev/null
    if grep -F -- '/bin/.atyrode-wrapped __apply-job' "$TMPDIR/fake-systemd/run-args" >/dev/null; then
      echo 'manager worker bypassed the packaged PATH wrapper' >&2
      exit 1
    fi
    test "$(wc -l < "$TMPDIR/fake-systemd/run-args")" = 1
    if grep -F -- '--scope' "$TMPDIR/fake-systemd/run-args" >/dev/null; then
      echo 'apply supervision used a caller-owned systemd scope' >&2
      exit 1
    fi
    test "$(cat "$XDG_STATE_HOME/atyrode/dotfiles-config")" = development-x86_64-linux

    # A worker that dies without publishing leaves its captured output as the
    # only account of how far the apply got. The waiting CLI must hand that
    # output to the operator instead of sending them to the journal for
    # evidence it is already holding.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    rm -f "$TMPDIR/nh-started"
    set +e
    ATYRODE_NH_DELAY=30 atyrode apply --repo "$HOME/nix-dotfiles" \
      >"$TMPDIR/killed-apply.out" 2>"$TMPDIR/killed-apply.err" &
    apply_caller="$!"
    for _ in $(seq 1 200); do
      [[ ! -e "$TMPDIR/nh-started" ]] || break
      sleep 0.05
    done
    set -e
    test -e "$TMPDIR/nh-started"
    killed_job="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    worker_pid="$(cat "$TMPDIR/fake-systemd/atyrode-apply-$killed_job.service.pid")"
    kill -9 -"$worker_pid" 2>/dev/null || kill -9 "$worker_pid" 2>/dev/null || true
    set +e
    wait "$apply_caller"
    killed_status="$?"
    set -e
    test "$killed_status" = 70
    killed_job="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    if [[ -e "$XDG_STATE_HOME/atyrode/apply-jobs/$killed_job/result.json" ]]; then
      echo 'killed worker unexpectedly published a result' >&2
      exit 1
    fi
    if ! grep -qF 'mutation boundary:' "$TMPDIR/killed-apply.out"; then
      echo 'CLI withheld the dead worker output it already had on disk' >&2
      cat "$TMPDIR/killed-apply.out" >&2
      exit 1
    fi

    # Activation restarts session infrastructure, so mid-apply the user bus
    # stops answering for a moment and a live worker reports the same status
    # as a dead one. The CLI must keep waiting for a job that is still running
    # rather than declare a successful apply lost.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    rm -f "$TMPDIR/nh-started"
    mkdir -p "$TMPDIR/fake-systemd"
    printf '20\n' > "$TMPDIR/fake-systemd/bus-unanswerable"
    set +e
    ATYRODE_NH_DELAY=3 atyrode apply --repo "$HOME/nix-dotfiles" \
      >"$TMPDIR/bus-apply.out" 2>"$TMPDIR/bus-apply.err"
    bus_apply_status="$?"
    set -e
    if [[ "$bus_apply_status" != 0 ]]; then
      echo "CLI abandoned a live apply job when the user bus could not answer (exit $bus_apply_status)" >&2
      cat "$TMPDIR/bus-apply.err" >&2
      exit 1
    fi
    # The poll rate is not a contract, so require only that the CLI actually
    # met an unanswerable bus and carried on: one refusal is what the old
    # code abandoned the job on.
    if [[ "$(cat "$TMPDIR/fake-systemd/bus-unanswerable")" -ge 20 ]]; then
      echo 'the unanswerable-bus window never opened; the scenario proves nothing' >&2
      exit 1
    fi
    bus_job="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    jq -e '.phase == "succeeded" and .exitCode == 0' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$bus_job/result.json" >/dev/null
    grep -qF 'detached activation completed' "$TMPDIR/bus-apply.out"
    unset _ATYRODE_TEST_SYSTEMD_AVAILABLE ATYRODE_SYSTEMD_RUN ATYRODE_SYSTEMCTL

    atyrode apply --ref 0123456789012345678901234567890123456789 --plan --json | jq -e '
      .source == "remote"
      and .revision == "012345678901"
      and .resolvedRevision == "0123456789012345678901234567890123456789"
    ' >/dev/null

    if atyrode apply --ref main --repo "$HOME/nix-dotfiles" --plan >/dev/null 2>&1; then
      echo '--ref with --repo unexpectedly succeeded' >&2
      exit 1
    fi

    if atyrode apply development-aarch64-linux --plan >/dev/null 2>&1; then
      echo 'cross-system host selection unexpectedly succeeded' >&2
      exit 1
    fi

    # NixOS-WSL switches the guest first; the Windows phase installs packages
    # before applying the reserved Tern tunnel. Stub only the native boundary.
    before_wsl_candidate="$ATYRODE_TEST_CANDIDATE"
    export ATYRODE_TEST_CANDIDATE=${wslCandidate}
    native_tunnel="${productionAtyrode}/libexec/atyrode/windows/tern-tunnel.exe"
    ${
      if pkgs.stdenv.hostPlatform.system == "x86_64-linux" then
        ''
          test "$(stat -c %a "$native_tunnel")" = 555
          test "$(head -c 2 "$native_tunnel")" = MZ
          jq -e --argjson key '${builtins.toJSON liveTopology.peers.windows.publicKey}' \
            'has("expectedPublicKey") and .expectedPublicKey == $key' "''${native_tunnel%.exe}.json" >/dev/null
        ''
      else
        ''
          test ! -e "$native_tunnel"
        ''
    }
    mkdir -p "$TMPDIR/winget-state"
    cat > "$TMPDIR/bin/winget.exe" <<'EOF'
    #!${pkgs.runtimeShell}
    set -eu
    printf '%s\n' "$*" >> "$WINGET_LOG"
    case "''${1:-}" in
      --version)
        printf 'v1.11.510\n'
        ;;
      list)
        [[ "''${WINGET_QUERY_ERROR:-0}" != 1 ]] || exit 45
        package_id=""
        while [[ "$#" -gt 0 ]]; do
          if [[ "$1" == --id ]]; then
            package_id="$2"
            break
          fi
          shift
        done
        case "$package_id" in
          Zen-Team.Zen-Browser.Twilight) [[ -f "$WINGET_STATE/twilight" ]] && exit 0 || exit 20 ;;
          Zen-Team.Zen-Browser) [[ -f "$WINGET_STATE/stable" ]] && exit 0 || exit 20 ;;
          DEVCOM.JetBrainsMonoNerdFont) [[ -f "$WINGET_STATE/jetbrains-nerd-font" ]] && exit 0 || exit 20 ;;
          WireGuard.WireGuard) [[ -f "$WINGET_STATE/wireguard" ]] && exit 0 || exit 20 ;;
          osquery.osquery) [[ "''${OSQUERY_FRESH:-0}" != 1 || -f "$WINGET_STATE/osquery" ]] && exit 0 || exit 20 ;;
          *) exit 64 ;;
        esac
        ;;
      install)
        case "$*" in
          *'--id Zen-Team.Zen-Browser.Twilight --exact --source winget'*)
            touch "$WINGET_STATE/twilight"
            ;;
          *'--id DEVCOM.JetBrainsMonoNerdFont --exact --source winget'*)
            touch "$WINGET_STATE/jetbrains-nerd-font"
            ;;
          *'--id WireGuard.WireGuard --exact --source winget'*)
            touch "$WINGET_STATE/wireguard"
            ;;
          *'--id osquery.osquery --exact --source winget'*)
            touch "$WINGET_STATE/osquery"
            ;;
          *) exit 64 ;;
        esac
        ;;
      *)
        exit 64
        ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/winget.exe"
    export ATYRODE_WINGET="$TMPDIR/bin/winget.exe"
    export WINGET_LOG="$TMPDIR/winget.log"
    export WINGET_STATE="$TMPDIR/winget-state"
    export _ATYRODE_TEST_WSL=1
    export TUNNEL_LOG="$TMPDIR/tunnel.log"
    export TUNNEL_STATE="$TMPDIR/tunnel-installed"
    export TUNNEL_PUBLIC_KEY='${enrolledWindowsKey}'
    export _ATYRODE_TEST_OSQUERY_SECRET="$TMPDIR/guest-osquery-secret"
    printf 'FIXTURE_ONLY_OSQUERY_SECRET_ONE\n' > "$_ATYRODE_TEST_OSQUERY_SECRET"
    # The guest has passwordless sudo but no terminal. A shim records every
    # non-interactive (-n) call, never the secret itself, and hands any other
    # caller to the next sudo on PATH, the stand-in the machine-key steps use.
    mkdir -p "$TMPDIR/sudo-bin"
    cat > "$TMPDIR/sudo-bin/sudo" <<'EOF'
    #!${pkgs.runtimeShell}
    here="$(dirname "$0")"
    if [[ "$1" == -n ]]; then
      shift
      printf 'sudo -n %s\n' "$*" >> "$here/sudo.log"
      exec "$@"
    fi
    # Drop every copy of this directory so the delegate can never be this shim.
    rest=""
    IFS=: read -ra directories <<<"$PATH"
    for directory in "''${directories[@]}"; do
      [[ "$directory" == "$here" ]] || rest="''${rest:+$rest:}$directory"
    done
    PATH="$rest" exec sudo "$@"
    EOF
    chmod +x "$TMPDIR/sudo-bin/sudo"
    : > "$TMPDIR/sudo-bin/sudo.log"
    fixture_path_before_sudo="$PATH"
    export PATH="$TMPDIR/sudo-bin:$PATH"
    cat > "$TMPDIR/tunnel-fixture" <<'EOF'
    #!${pkgs.runtimeShell}
    set -eu
    [[ $# == 2 ]]
    [[ "$2" == Plan || "$2" == Apply ]]
    if [[ "$1" == /nix/store/*/libexec/atyrode/windows/osquery-fleet.exe ]]; then
      status="''${OSQUERY_STATUS:-configured}"
      # The helper receives the guest secret over stdin, and only there.
      secret="$(cat)"
      if [[ -z "$secret" && "$status" == configured ]]; then status=missing-secret; fi
      if [[ "''${OSQUERY_FRESH:-0}" == 1 && "$status" == configured ]]; then
        if [[ ! -f "$WINGET_STATE/osquery" ]]; then
          status=missing
        elif [[ ! -f "$WINGET_STATE/osquery-configured" ||
          "$(cat "$WINGET_STATE/osquery-secret" 2>/dev/null)" != "$secret" ]]; then
          status=change
        fi
      fi
      if [[ "$2" == Apply ]]; then
        [[ "$status" == change ]]
        printf 'Apply\n' >> "$TMPDIR/osquery.log"
        printf '%s\n' "$secret" > "$WINGET_STATE/osquery-secret"
        touch "$WINGET_STATE/osquery-configured"
        status=configured
      fi
      jq -nc --arg status "$status" '{status:$status,detail:$status}'
      if [[ "$status" == permission ]]; then exit 1; fi
      exit 0
    fi
    if [[ "$1" == /nix/store/*/libexec/atyrode/windows/wsl-ci-firewall.ps1 ]]; then
      status="''${FIREWALL_STATUS:-configured}"
      if [[ "$2" == Apply ]]; then
        [[ "$status" == change ]]
        printf 'Apply\n' >> "$TMPDIR/firewall.log"
        status=configured
      fi
      jq -nc --arg status "$status" '{status:$status,detail:$status}'
      exit 0
    fi
    if [[ "$1" == /nix/store/*/libexec/atyrode/windows/wsl-config.ps1 ]]; then
      status="''${WSLCONFIG_STATUS:-configured}"
      if [[ "$2" == Apply ]]; then
        [[ "$status" == change ]]
        printf 'Apply\n' >> "$TMPDIR/wslconfig.log"
        status=configured
      fi
      jq -nc --arg status "$status" --arg modified "''${WSLCONFIG_MODIFIED:-}" \
        '{status:$status,detail:$status} + (if $modified == "" then {} else {modified:($modified | tonumber)} end)'
      exit 0
    fi
    [[ "$1" == /nix/store/*/libexec/atyrode/windows/tern-tunnel.exe ]]
    expectedKey='${builtins.toJSON ternWorkspace.peers.windows.publicKey}'
    if [[ "$1" == '${mismatchedWslLauncher}/libexec/atyrode/windows/tern-tunnel.exe' ]]; then
      expectedKey='${builtins.toJSON mismatchedWindowsKey}'
    elif [[ "$1" == '${enrolledWslLauncher}/libexec/atyrode/windows/tern-tunnel.exe' ]]; then
      expectedKey='${builtins.toJSON enrolledWindowsKey}'
    fi
    jq -e \
      --arg address '${ternWorkspace.peers.windows.address}' \
      --arg serverAddress '${ternWorkspace.serverAddress}' \
      --argjson serverPublicKey '${builtins.toJSON ternWorkspace.serverPublicKey}' \
      --argjson expectedPublicKey "$expectedKey" \
      --arg endpoint '${ternWorkspace.endpoint}' --argjson port '${toString ternWorkspace.port}' \
      '. == {$address,$serverAddress,$serverPublicKey,$expectedPublicKey,$endpoint,$port}' \
      "$(dirname -- "$1")/tern-tunnel.json" >/dev/null
    printf '%s %s\n' "$2" "$1" >> "$TUNNEL_LOG"
    status=missing
    if [[ "$2" == Plan ]]; then
      if [[ -f "$TUNNEL_STATE" ]]; then
        if [[ ! -f "$WINGET_STATE/wireguard" ]]; then
          status=client-missing
        elif [[ "$expectedKey" == null || "$expectedKey" == "\"$TUNNEL_PUBLIC_KEY\"" ]]; then
          status=configured
        else
          status=blocked
        fi
      fi
      if [[ "''${TUNNEL_NOT_ELEVATED:-0}" == 1 ]]; then status=inspect; fi
      status="''${TUNNEL_PLAN_STATUS:-$status}"
    else
      [[ -f "$WINGET_STATE/twilight" && -f "$WINGET_STATE/jetbrains-nerd-font" && -f "$WINGET_STATE/wireguard" ]]
      [[ "''${WANT_WSL_SWITCH_FIRST:-0}" == 0 || -s "$TMPDIR/nh-activations" ]]
      if [[ "''${TUNNEL_APPLY_NOT_ELEVATED:-0}" == 1 ]]; then
        status=inspect
      else
        touch "$TUNNEL_STATE"
        status=configured
      fi
    fi
    jq -nc --arg status "$status" --arg key "$TUNNEL_PUBLIC_KEY" --argjson expected "$expectedKey" '
      {status:$status,publicKey:(if $status == "configured" then $key else null end),
        enrolled:($status == "configured" and $expected == $key),detail:$status}'
    if [[ "$status" == blocked || ("$2" == Apply && "$status" == inspect) ]]; then exit 1; fi
    EOF
    chmod +x "$TMPDIR/tunnel-fixture"
    export ATYRODE_TERN_TUNNEL="$TMPDIR/tunnel-fixture"
    cat > "$TMPDIR/tern-settings-fixture" <<'EOF'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    settings='C:\Users\Fixture\AppData\Roaming\Tern\settings.json'
    if [[ "''${TERN_SETTINGS_UNREADABLE:-0}" == 1 ]]; then
      printf 'invalid JSON: %s\n' "$settings" >&2
      exit 1
    fi
    if [[ -f "$TMPDIR/native-tern-settings" ]]; then
      changes='[]'
      fingerprint=settled
    else
      changes='[{"key":"theme","live":null,"declared":"\"Dark\""}]'
      fingerprint=pending
    fi
    if [[ "$1" == apply ]]; then
      test "$*" = "apply --json --expect $fingerprint"
      test -f "$TUNNEL_STATE"
      if [[ "''${TERN_SETTINGS_NEEDS_RECOVERED_PATH:-0}" == 1 ]]; then
        test "$WSLPATH" = "$TMPDIR/recovered-windows"
        command -v tern-interop-fixture.exe >/dev/null
      fi
      if [[ "''${TERN_SETTINGS_APPLY_FAILED:-0}" == 1 ]]; then
        printf 'could not write: %s\n' "$settings" >&2
        exit 1
      fi
      touch "$TMPDIR/native-tern-settings"
    else
      test "$*" = 'plan --json'
    fi
    jq -nc --arg settings "$settings" --arg fingerprint "$fingerprint" --argjson changes "$changes" \
      '{settings:$settings,fingerprint:$fingerprint,changes:$changes}'
    EOF
    chmod +x "$TMPDIR/tern-settings-fixture"
    export ATYRODE_TERN_SETTINGS="$TMPDIR/tern-settings-fixture"
    rm -f "$WINGET_STATE/twilight" "$WINGET_STATE/stable" "$WINGET_STATE/jetbrains-nerd-font" "$WINGET_STATE/wireguard"
    export _ATYRODE_TEST_HOSTNAME=wsl
    : > "$WINGET_LOG"

    windows_plan="$(atyrode windows plan wsl --json)"
    jq -e '
      .schemaVersion == 2
      and .host == "wsl"
      and .wingetVersion == "v1.11.510"
      and .ready
      and .canApply
      and (.converged | not)
      and .changes == 3
      and (.packages | length) == 4
      and ([.packages[] | select(
        .id == "Zen-Team.Zen-Browser.Twilight"
        and .installVersion == "1.26t"
        and .status == "missing"
        and (.installed | not)
        and .detectedConflicts == []
      )] | length == 1)
      and ([.packages[] | select(
        .id == "DEVCOM.JetBrainsMonoNerdFont"
        and .status == "missing"
        and (.installed | not)
        and .detectedConflicts == []
      )] | length == 1)
      and ([.packages[] | select(
        .id == "WireGuard.WireGuard"
        and .status == "missing"
        and (.installed | not)
        and .detectedConflicts == []
      )] | length == 1)
      and any(.packages[]; .id == "osquery.osquery" and .status == "installed")
      and .osquery.status == "configured"
      and (.transactional | not)
      and (.nativeConverged | not)
      and (.enrollmentPending | not)
      and .tunnel.status == "missing"
      and (.tunnel.enrolled | not)
      and .tunnel.publicKey == null
      and .settings.status == "readable" and .settings.mode == "plan"
      and .settings.fingerprint == "pending"
      and .settings.changes == [{"key":"theme","live":null,"declared":"\"Dark\""}]
    ' <<<"$windows_plan" >/dev/null \
      || { echo "Windows plan contract is wrong: $windows_plan" >&2; exit 1; }
    test ! -e "$WINGET_STATE/twilight"
    test ! -e "$WINGET_STATE/jetbrains-nerd-font"
    test ! -e "$WINGET_STATE/wireguard"
    test ! -e "$TUNNEL_STATE"
    test ! -e "$TMPDIR/native-tern-settings"
    atyrode windows plan wsl | grep -F 'theme: (absent) -> "Dark"' >/dev/null
    native_settings="$(ATYRODE_WINGET="$TMPDIR/bin/missing-winget.exe" atyrode windows settings-plan wsl --json)"
    jq -e --argjson plan "$windows_plan" '. == $plan.settings' <<<"$native_settings" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    grep -qF 'list --id Zen-Team.Zen-Browser.Twilight --exact --accept-source-agreements --disable-interactivity' \
      "$WINGET_LOG"
    grep -qF 'list --id WireGuard.WireGuard --exact --accept-source-agreements --disable-interactivity' \
      "$WINGET_LOG"

    rm -f "$TMPDIR/nh-args"
    wsl_apply_plan="$(atyrode apply wsl --repo "$HOME/nix-dotfiles" --plan --json)"
    jq -e '
      .activation == "nixos-wsl"
      and .backend == "nh-os"
      and .windowsPlan.ready
      and (.windowsPlan.converged | not)
      and .windowsPlan.tunnel.status == "missing"
      and (has("windowsResult") | not)
    ' <<<"$wsl_apply_plan" >/dev/null \
      || { echo "WSL apply plan contract is wrong: $wsl_apply_plan" >&2; exit 1; }
    test ! -e "$TMPDIR/nh-args"
    test ! -e "$WINGET_STATE/twilight"
    test ! -e "$WINGET_STATE/wireguard"
    test ! -e "$TUNNEL_STATE"
    grep -q '^Apply ' "$TUNNEL_LOG" && false

    # Fresh Windows state is readable without elevation, but without the
    # WireGuard client the retained profile cannot be vetted, so nothing may
    # change: neither a guest switch nor a package install.
    : > "$TUNNEL_LOG"
    rm -f "$TMPDIR/nh-activations"
    unelevated_refusal='this terminal is not elevated and the WireGuard client is not installed. Open Windows Terminal as Administrator, run `wsl -d atyrode-nixos`, then run `atyrode apply wsl` again.'
    fresh_inspect="$(TUNNEL_NOT_ELEVATED=1 atyrode windows plan wsl --json)"
    jq -e '.ready and (.canApply | not) and (.nativeConverged | not) and (.converged | not)
      and .tunnel.status == "inspect"' <<<"$fresh_inspect" >/dev/null
    fresh_apply_plan="$(TUNNEL_NOT_ELEVATED=1 atyrode apply wsl --repo "$HOME/nix-dotfiles" --plan --json)"
    jq -e '.windowsPlan.ready and (.windowsPlan.canApply | not)
      and .windowsPlan.tunnel.status == "inspect"' <<<"$fresh_apply_plan" >/dev/null
    set +e
    inspect_only="$(TUNNEL_NOT_ELEVATED=1 atyrode apply wsl --candidate ${wslCandidate} --json \
      2>"$TMPDIR/wsl-inspect.err")"
    inspect_only_status="$?"
    inspect_windows="$(TUNNEL_NOT_ELEVATED=1 atyrode windows apply wsl --json \
      2>"$TMPDIR/windows-inspect.err")"
    inspect_windows_status="$?"
    atyrode apply wsl --candidate ${unknownCandidate} --json > "$TMPDIR/wsl-no-candidate-cli.out" \
      2> "$TMPDIR/wsl-no-candidate-cli.err"
    no_candidate_cli_status="$?"
    _ATYRODE_TEST_HOSTNAME=fixture-linux atyrode windows apply wsl --json \
      > "$TMPDIR/windows-wrong-host.out" 2> "$TMPDIR/windows-wrong-host.err"
    wrong_host_status="$?"
    set -e
    test "$inspect_only_status" = 69
    grep -F "failed $unelevated_refusal" "$TMPDIR/wsl-inspect.err" >/dev/null
    grep -Fx "atyrode: candidate Windows preflight refused; nothing was activated: $unelevated_refusal" \
      "$TMPDIR/wsl-inspect.err" >/dev/null
    test "$inspect_windows_status" = 69
    grep -Fx "atyrode: $unelevated_refusal" "$TMPDIR/windows-inspect.err" >/dev/null
    test "$no_candidate_cli_status" = 69
    test ! -s "$TMPDIR/wsl-no-candidate-cli.out"
    grep -qF 'has no atyrode executable to preflight native Windows' "$TMPDIR/wsl-no-candidate-cli.err"
    test "$wrong_host_status" = 65
    test ! -s "$TMPDIR/windows-wrong-host.out"
    grep -qF 'host identity does not match' "$TMPDIR/windows-wrong-host.err"
    jq -e '.source == "closure" and .windowsPlan.tunnel.status == "inspect"
      and (.windowsPlan.canApply | not) and (has("windowsResult") | not)' <<<"$inspect_only" >/dev/null
    jq -e '.tunnel.status == "inspect" and (.canApply | not)' <<<"$inspect_windows" >/dev/null
    grep -Fx "Plan ${targetAtyrode}/libexec/atyrode/windows/tern-tunnel.exe" "$TUNNEL_LOG" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    test ! -e "$TMPDIR/nh-args"
    test ! -e "$TMPDIR/nh-activations"
    test ! -e "$WINGET_STATE/wireguard"
    test ! -e "$TUNNEL_STATE"
    grep -q '^install ' "$WINGET_LOG" && false

    # The machine key is placed before the switch, so the activation that
    # follows can decrypt this machine's vars. clan is stubbed to hand out a
    # sentinel and sudo to run the announced argv as the sandbox user; the
    # root-owned path is relocated under a scratch root. What the operator
    # reads is the pipeline itself -- the key travels through it and never
    # through argv or any stream.
    cat > "$TMPDIR/bin/clan" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/clan-args"
    if [[ -n "''${SOPS_CIPHERTEXT:-}" ]]; then
      XDG_CONFIG_HOME="$TMPDIR/platform-default" ${pkgs.sops}/bin/sops decrypt \
        --input-type binary --output-type binary "$SOPS_CIPHERTEXT" >/dev/null || exit $?
    fi
    [[ "''${1:-}" == secrets && "''${2:-}" == get ]] || exit 64
    printf 'AGE-SECRET-KEY-1FIXTUREONLY\n'
    EOF
    chmod +x "$TMPDIR/bin/clan"
    export ATYRODE_CLAN="$TMPDIR/bin/clan"
    {
      printf '#!${pkgs.runtimeShell}\n'
      printf 'args=()\n'
      printf 'while [ "$#" -gt 0 ]; do\n'
      printf '  case "$1" in --) ;; -o) if [ "''${2:-}" = root ]; then shift; else args+=("$1"); fi ;; *) args+=("$1") ;; esac\n'
      printf '  shift\n'
      printf 'done\n'
      printf 'exec "''${args[@]}"\n'
    } > "$TMPDIR/bin/sudo"
    chmod +x "$TMPDIR/bin/sudo"
    machine_root="$TMPDIR/wsl-machine"
    export _ATYRODE_TEST_IDENTITY_ROOT="$machine_root"
    machine_key="$machine_root/var/lib/sops-nix/key.txt"
    mkdir -p "$HOME/nix-dotfiles/sops/secrets/wsl-age.key"
    printf '{"data":"ENC[AES256_GCM,fixture]","sops":{"age":[]}}\n' > "$HOME/nix-dotfiles/sops/secrets/wsl-age.key/secret"
    # Without a registered operator key on this device, applying must stop
    # before the switch that would ask sops-nix for the absent machine key.
    mv "$operator_key" "$operator_key.aside"
    rm -f "$TMPDIR/clan-args" "$TMPDIR/nh-args" "$TMPDIR/nh-activations"
    set +e
    atyrode apply wsl --repo "$HOME/nix-dotfiles" --json >/dev/null 2>"$TMPDIR/wsl-apply-nodevice.err"
    nodevice_status="$?"
    set -e
    test "$nodevice_status" != 0
    test ! -e "$TMPDIR/clan-args"
    test ! -e "$TMPDIR/nh-activations"
    test ! -e "$machine_key"
    mv "$operator_key.aside" "$operator_key"
    # Exercise the actual SOPS reader with a different platform default,
    # without a login exporting the identity file. Registration is covered
    # above; this disposable software identity exercises file discovery, not
    # the Darwin-only Secure Enclave hardware.
    cp "$operator_key" "$TMPDIR/operator-key.saved"
    rm "$operator_key"
    ${pkgs.age}/bin/age-keygen -o "$operator_key" 2>/dev/null
    sops_recipient="$(${pkgs.age}/bin/age-keygen -y "$operator_key")"
    sed -i "s/^# public key: .*/# public key: $device_recipient/" "$operator_key"
    export SOPS_CIPHERTEXT="$TMPDIR/discovery.enc"
    printf 'disposable machine-key test\n' |
      sops encrypt --age "$sops_recipient" --input-type binary --output-type binary /dev/stdin > "$SOPS_CIPHERTEXT"
    unset SOPS_AGE_KEY_FILE
    rm -f "$TMPDIR/nh-args"
    if ! wsl_apply="$(WANT_WSL_SWITCH_FIRST=1 ATYRODE_TEST_CANDIDATE=${wslCandidate} \
      atyrode apply wsl --repo "$HOME/nix-dotfiles" --json 2>"$TMPDIR/wsl-apply.err")"; then
      echo 'apply failed while placing the machine key; its diagnosis follows' >&2
      cat "$TMPDIR/wsl-apply.err" >&2
      exit 1
    fi
    jq -se --arg key "$TUNNEL_PUBLIC_KEY" '
      length == 1 and (.[0] |
        .activation == "nixos-wsl" and .backend == "nh-os"
        and .windowsPlan.tunnel.status == "missing"
        and .windowsResult.ready and .windowsResult.nativeConverged
        and (.windowsResult.converged | not) and .windowsResult.enrollmentPending
        and .windowsResult.tunnel.status == "configured"
        and .windowsResult.tunnel.publicKey == $key and (.windowsResult.tunnel.enrolled | not))
    ' <<<"$wsl_apply" >/dev/null
    test -f "$TUNNEL_STATE"
    grep -Fx "Apply ${targetAtyrode}/libexec/atyrode/windows/tern-tunnel.exe" \
      "$TUNNEL_LOG" >/dev/null
    ${pkgs.python3.interpreter} ${./apply-plan.py} \
      "$TMPDIR/wsl-apply.err" "$TMPDIR/wsl-apply-nodevice.err" "$TMPDIR/nh-fail.err"
    grep -qE "^  \\$ sudo -- \\S*install -D -m 0600 -o root \\S+/key\\.txt $machine_key\$" \
      "$TMPDIR/wsl-apply.err"
    # The decrypted key is staged in a mode-700 directory and the directory
    # goes with the step, whatever the step's outcome.
    staged_dir="$(sed -n "s|^  \\$ $TMPDIR/bin/clan secrets get .* > \\(.*\\)/key\\.txt\$|\\1|p" \
      "$TMPDIR/wsl-apply.err" | head -n 1)"
    test -n "$staged_dir"
    test ! -e "$staged_dir"
    grep -qF "secrets get wsl-age.key --flake $HOME/nix-dotfiles" "$TMPDIR/clan-args"
    test "$(cat "$machine_key")" = AGE-SECRET-KEY-1FIXTUREONLY
    test "$(stat -c %a "$machine_key")" = 600
    grep -qF 'AGE-SECRET-KEY' "$TMPDIR/wsl-apply.err" && false
    grep -qF 'AGE-SECRET-KEY' <<<"$wsl_apply" && false
    mv "$TMPDIR/operator-key.saved" "$operator_key"
    rm "$SOPS_CIPHERTEXT"
    unset SOPS_CIPHERTEXT

    # Both human-readable paths pass an intact settings report to the renderer.
    rm -f "$TMPDIR/native-tern-settings" "$TMPDIR/nh-activations"
    atyrode apply wsl --repo "$HOME/nix-dotfiles" --dry-run --settings declared \
      >"$TMPDIR/wsl-dry-human.out" 2>"$TMPDIR/wsl-dry-human.err"
    grep -qF 'Tern settings: 1 pending' "$TMPDIR/wsl-dry-human.out"
    grep -qF '[Windows Tern] theme: (absent) -> "Dark"' "$TMPDIR/wsl-dry-human.err"
    test ! -e "$TMPDIR/native-tern-settings"
    test ! -s "$TMPDIR/nh-activations"
    atyrode apply wsl --repo "$HOME/nix-dotfiles" \
      >"$TMPDIR/wsl-apply-human.out" 2>"$TMPDIR/wsl-apply-human.err"
    grep -qF 'Tern settings: 1 applied' "$TMPDIR/wsl-apply-human.out"
    test "$(grep -Fc '[Windows Tern] theme: (absent) -> "Dark"' "$TMPDIR/wsl-apply-human.err")" = 1
    test -f "$TMPDIR/native-tern-settings"

    # Exercise the managed-user bootstrap handoff with both real guest tools.
    rm -f "$TMPDIR/native-tern-settings"
    XDG_CONFIG_HOME="$TMPDIR/bootstrap-config" \
      ${bootstrapCandidate}/etc/profiles/per-user/alex/bin/atyrode settings-bootstrap wsl ${bootstrapCandidate} \
      >"$TMPDIR/bootstrap-settings.out" 2>"$TMPDIR/bootstrap-settings.err"
    grep -qF 'approvalMode: yolo' "$HOME/.omp/agent/config.yml"
    grep -qF 'no-veri' "$HOME/.omp/agent/config.yml"
    jq -e '.theme != null' "$TMPDIR/bootstrap-config/tern/settings.json" >/dev/null
    test -f "$TMPDIR/bootstrap-config/tern/plugins/omp-quota.path"
    test -f "$TMPDIR/native-tern-settings"
    # The installed CLI has a different expected key and cannot Plan this
    # identity. A reviewed closure with the corrected manifest can recover
    # without losing the already-placed machine key or issuing a new identity.
    old_manifest_plan_status=0
    old_manifest_plan="$(${mismatchedWslLauncher}/bin/atyrode windows plan wsl --json)" ||
      old_manifest_plan_status=$?
    test "$old_manifest_plan_status" = 69
    jq -e '.tunnel.status == "blocked" and (.canApply | not)' <<<"$old_manifest_plan" >/dev/null
    : > "$TUNNEL_LOG"
    rm -f "$TMPDIR/clan-args" "$TMPDIR/nh-activations"
    matching_apply="$(${mismatchedWslLauncher}/bin/atyrode apply wsl --repo "$HOME/nix-dotfiles" --json \
      2>"$TMPDIR/wsl-apply-placed.err")"
    jq -e --arg key "$TUNNEL_PUBLIC_KEY" '
      .windowsPlan.canApply and .windowsPlan.tunnel.status == "configured"
      and .windowsPlan.tunnel.publicKey == $key
      and .windowsResult.nativeConverged and .windowsResult.tunnel.publicKey == $key
    ' <<<"$matching_apply" >/dev/null
    grep -Fx "Plan ${targetAtyrode}/libexec/atyrode/windows/tern-tunnel.exe" "$TUNNEL_LOG" >/dev/null
    grep -qF "${mismatchedWslLauncher}/libexec/atyrode/windows/tern-tunnel.exe" "$TUNNEL_LOG" && false
    grep -Fx "os switch ${wslCandidate} --diff always" "$TMPDIR/nh-activations" >/dev/null
    test ! -e "$TMPDIR/clan-args"

    # An unreadable native Tern preference file is not a guest-switch gate.
    # The existing packages and tunnel still reconcile, then apply reports
    # its incomplete Windows phase without claiming settings convergence.
    rm -f "$TMPDIR/nh-activations" "$WINGET_STATE/twilight"
    : > "$TUNNEL_LOG"
    bad_profile_status=0
    bad_profile="$(TERN_SETTINGS_UNREADABLE=1 WANT_WSL_SWITCH_FIRST=1 \
      atyrode apply wsl --repo "$HOME/nix-dotfiles" --json)" || bad_profile_status=$?
    test "$bad_profile_status" = 70
    jq -se 'length == 1 and (.[0] |
      .windowsPlan.ready and .windowsPlan.canApply and .windowsPlan.settings.status == "unknown"
      and .windowsResult.ready and .windowsResult.canApply and .windowsResult.nativeConverged
      and .windowsResult.settings.status == "unknown" and (.windowsResult.settingsConverged | not))' \
      <<<"$bad_profile" >/dev/null
    grep -Fx "os switch ${wslCandidate} --diff always" "$TMPDIR/nh-activations" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG"
    test -f "$WINGET_STATE/twilight"

    # NixOS runs the new system before it moves the boot profile. A failure in
    # between is not an unchanged machine, and one before it still is.
    (
      export ATYRODE_NH_FAIL_SWITCH=1
      export _ATYRODE_TEST_CURRENT_SYSTEM="$TMPDIR/half-running"
      export ATYRODE_GEN_PROFILE="$TMPDIR/half-profile"
      ln -sfn "$ATYRODE_TEST_CURRENT" "$ATYRODE_GEN_PROFILE"
      for moved in 0 1; do
        ln -sfn "$ATYRODE_TEST_CURRENT" "$_ATYRODE_TEST_CURRENT_SYSTEM"
        half_link=""
        [[ "$moved" == 0 ]] || half_link="$_ATYRODE_TEST_CURRENT_SYSTEM"
        half_status=0
        ATYRODE_NH_RUNNING_LINK="$half_link" atyrode apply wsl --repo "$HOME/nix-dotfiles" \
          >"$TMPDIR/half-$moved.out" 2>&1 || half_status=$?
        test "$half_status" = 70
        test "$(readlink "$ATYRODE_GEN_PROFILE")" = "$ATYRODE_TEST_CURRENT"
      done
      grep -qF 'nothing was activated: this machine is unchanged' "$TMPDIR/half-0.out"
      grep -qF 'this machine runs the new system, but its next boot starts the previous one' "$TMPDIR/half-1.out"
      if grep -qF 'this machine is unchanged' "$TMPDIR/half-1.out"; then
        echo 'a half-switched machine was reported as unchanged' >&2
        exit 1
      fi
    )

    # A spoke applies a published revision, not a checkout: the key is read
    # from the flake's fetched tree -- the bytes nh builds -- and never from
    # whatever ~/nix-dotfiles happens to hold. Here the checkout is stale
    # (no key) while the fetched tree has one; WSL's first apply after #542
    # found it the other way round and skipped placement.
    rm -rf "$machine_root" "$HOME/nix-dotfiles/sops/secrets/wsl-age.key"
    fetched_tree="$TMPDIR/fetched-tree"
    mkdir -p "$fetched_tree/sops/secrets/wsl-age.key"
    printf '{"data":"ENC[AES256_GCM,fixture]","sops":{"age":[]}}\n' > "$fetched_tree/sops/secrets/wsl-age.key/secret"
    remote_rev=0123456789012345678901234567890123456789
    cat > "$TMPDIR/bin/nix" <<EOF
    #!${pkgs.runtimeShell}
    printf '%s\n' "\$*" >> "$TMPDIR/nix-args"
    [[ "\$*" == "flake prefetch --json github:atyrode/dotfiles/$remote_rev" ]] || exit 64
    printf '{"storePath":"%s"}\n' "$fetched_tree"
    EOF
    chmod +x "$TMPDIR/bin/nix"
    export ATYRODE_NIX="$TMPDIR/bin/nix"
    # The stub keeps only the last nh argv; the checkout run's is read below.
    mv "$TMPDIR/nh-args" "$TMPDIR/nh-args.checkout"
    rm -f "$TMPDIR/clan-args" "$TMPDIR/nix-args"
    if ! atyrode apply wsl --ref "$remote_rev" --json >/dev/null 2>"$TMPDIR/wsl-apply-remote.err"; then
      echo 'a remote apply failed while placing the machine key; its diagnosis follows' >&2
      cat "$TMPDIR/wsl-apply-remote.err" >&2
      exit 1
    fi
    grep -qF "flake prefetch --json github:atyrode/dotfiles/$remote_rev" "$TMPDIR/nix-args"
    grep -qF "secrets get wsl-age.key --flake $fetched_tree" "$TMPDIR/clan-args"
    test "$(cat "$machine_key")" = AGE-SECRET-KEY-1FIXTUREONLY
    grep -Fx -- "os switch $ATYRODE_TEST_CANDIDATE --diff always" \
      "$TMPDIR/nh-args" >/dev/null
    mv "$TMPDIR/nh-args.checkout" "$TMPDIR/nh-args"
    rm -rf "$fetched_tree" "$TMPDIR/bin/nix" "$TMPDIR/nix-args"
    unset ATYRODE_NIX

    # An update is a prompt, never a background switch. `changelog` reads what
    # main has that this machine does not, `--record` leaves that for the shell,
    # and every new shell repeats one line until the machine runs main -- a shell
    # an agent opened and closed must not be the one that dismissed it. Nothing
    # here may touch nh.
    receipt="$XDG_STATE_HOME/atyrode/update.json"
    cat > "$TMPDIR/bin/changelog-fetch" <<EOF
    #!${pkgs.runtimeShell}
    printf '%s\n' "\$*" >> "$TMPDIR/changelog-fetch-args"
    case "\$*" in
      *'/compare/1111111111111111111111111111111111111111...feedfacefeedfacefeedfacefeedfacefeedface')
        printf '%s\n' '{"status":"ahead","ahead_by":2,"commits":[{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","commit":{"message":"feat(atyrode): the shell reads main\n\nbody"}},{"sha":"feedfacefeedfacefeedfacefeedfacefeedface","commit":{"message":"fix: retain preview ingress"}}]}' ;;
      *'/commits/feedfacefeedfacefeedfacefeedfacefeedface/check-runs')
        cat "$TMPDIR/changelog-check-runs" ;;
      *'/contents/flake.lock?ref=main')
        cat "$TMPDIR/main-lock-response" ;;
      *) exit 22 ;;
    esac
    EOF
    chmod +x "$TMPDIR/bin/changelog-fetch"
    export ATYRODE_FETCH="$TMPDIR/bin/changelog-fetch"
    rm -f "$TMPDIR/nh-activations" "$TMPDIR/nh-args"
    # Current: main is what this CLI was built from; nothing is asked of GitHub.
    ${targetAtyrode}/bin/atyrode changelog > "$TMPDIR/changelog-current.out" 2> "$TMPDIR/changelog-current.err" \
      || { echo "changelog failed: $(cat "$TMPDIR/changelog-current.err")" >&2; exit 1; }
    test ! -e "$TMPDIR/changelog-fetch-args"
    ${targetAtyrode}/bin/atyrode changelog --json | jq -e '.outcome == "current" and .ahead == 0 and .commits == []' >/dev/null
    # Behind, with a green main: both commits listed oldest first as subjects
    # only, and the remedy is apply.
    printf '%s\n' '{"check_runs":[{"name":"ci-gate","status":"completed","conclusion":"success"},{"name":"classify","status":"completed","conclusion":"success"}]}' \
      > "$TMPDIR/changelog-check-runs"
    ${launcherAtyrode}/bin/atyrode changelog > "$TMPDIR/changelog-behind.out" 2> "$TMPDIR/changelog-behind.err" \
      || { echo "changelog behind failed: $(cat "$TMPDIR/changelog-behind.err")" >&2; exit 1; }
    grep -qF 'body' "$TMPDIR/changelog-behind.out" && false
    ${launcherAtyrode}/bin/atyrode changelog --json | jq -e '
      .outcome == "available" and .ahead == 2 and .green == true
      and .running == "1111111111111111111111111111111111111111"
      and .target == "feedfacefeedfacefeedfacefeedfacefeedface"
      and (.commits | map(.sha)) == ["aaaaaaaaaaaa", "feedfacefeed"]
      and (.commits | map(.subject)) == ["feat(atyrode): the shell reads main", "fix: retain preview ingress"]
    ' >/dev/null
    # A red or unfinished main is said as such, never mistaken for green.
    printf '%s\n' '{"check_runs":[{"name":"ci-gate","status":"completed","conclusion":"failure"}]}' > "$TMPDIR/changelog-check-runs"
    ${launcherAtyrode}/bin/atyrode changelog --json | jq -e '.outcome == "available" and .green == false and .ahead == 2' >/dev/null
    printf '%s\n' '{"check_runs":[{"name":"ci-gate","status":"in_progress","conclusion":null}]}' > "$TMPDIR/changelog-check-runs"
    ${launcherAtyrode}/bin/atyrode changelog --json | jq -e '.green == null' >/dev/null
    # The record is what the shell reads: nothing without one, one line with
    # one, the same line again on the next shell, and silence from a CLI that
    # already runs the recorded target even before the next hourly look.
    test -z "$(${launcherAtyrode}/bin/atyrode __update-notice)"
    printf '%s\n' '{"check_runs":[{"name":"ci-gate","status":"completed","conclusion":"success"}]}' > "$TMPDIR/changelog-check-runs"
    ${launcherAtyrode}/bin/atyrode changelog --record >/dev/null
    jq -e '.outcome == "available" and .target == "feedfacefeedfacefeedfacefeedfacefeedface" and .green == true' "$receipt" >/dev/null
    ${launcherAtyrode}/bin/atyrode __update-notice > "$TMPDIR/update-notice.out"
    test -s "$TMPDIR/update-notice.out"
    test "$(${launcherAtyrode}/bin/atyrode __update-notice)" = "$(cat "$TMPDIR/update-notice.out")"
    test -z "$(${targetAtyrode}/bin/atyrode __update-notice)"
    # doctor says the same from a live comparison, with the same two commands.
    ${launcherAtyrode}/bin/atyrode doctor provisioning --json | jq -e '
      .surfaces[] | select(.id == "convergence")
      | .status == "degraded" and .code == "behind"
        and (.summary | contains("main is feedfacefeed") and contains("runs 111111111111"))
        and .remediation == "atyrode changelog to read what changed, then atyrode apply"
    ' >/dev/null
    ${targetAtyrode}/bin/atyrode doctor provisioning --json | jq -e '
      .surfaces[] | select(.id == "convergence") | .status == "ok"
    ' >/dev/null
    # A development build has no revision to compare and says so.
    set +e
    atyrode changelog >/dev/null 2>"$TMPDIR/changelog-dev.err"
    changelog_dev_status="$?"
    set -e
    test "$changelog_dev_status" = 69
    grep -qF 'development build' "$TMPDIR/changelog-dev.err"
    test ! -e "$TMPDIR/nh-activations"
    test ! -e "$TMPDIR/nh-args"

    # The upgrade-first advisory starts after 30 UTC calendar days, not at 30.
    (
      export ATYRODE_HOST=dev-01
      export _ATYRODE_TEST_IDENTITY_ROOT="$TMPDIR/drift-root"
      mkdir -p "$_ATYRODE_TEST_IDENTITY_ROOT/etc/atyrode"
      jq -nc --arg flake ${olderFlake} '{$flake}' \
        > "$_ATYRODE_TEST_IDENTITY_ROOT/etc/atyrode/declared-inputs.json"
      for gap in 30 31; do
        jq -c --argjson gap "$gap" '
          .nodes.nixpkgs.locked |= (.rev = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            | .lastModified += ($gap * 86400))
          | {content:(tojson | @base64 | [scan(".{1,60}")] | join("\n"))}
        ' ${olderFlake}/flake.lock > "$TMPDIR/main-lock-response"
        atyrode doctor provisioning --json | jq -e --argjson gap "$gap" '
          .surfaces[] | select(.id == "nixpkgs-drift")
          | .ageGapDays == $gap and .warningThresholdDays == 30
            and (if $gap == 30 then .status == "ok" and .code == null
                 else .status == "degraded" and .code == "behind"
                   and (.remediation | contains("upgrade separately"))
                 end)
        ' >/dev/null
      done
      # Main's lock unreachable: unknown, never current.
      rm -f "$TMPDIR/main-lock-response"
      atyrode doctor provisioning --json | jq -e '
        .surfaces[] | select(.id == "nixpkgs-drift")
        | .ageGapDays == null and .main == null and .status == "degraded"
          and .code == "main-input-unknown" and (.remediation | length > 0)
      ' >/dev/null
    )
    rm -f "$receipt" "$TMPDIR/bin/changelog-fetch" "$TMPDIR/changelog-check-runs" "$TMPDIR/changelog-fetch-args"
    unset ATYRODE_FETCH
    rm -f "$TMPDIR/main-lock-response"
    # After the switch, the review names the host apply switched. The id
    # recorded under ~/.config is a Home Manager file that NixOS relinks from
    # a unit the activation only restarts; a stale one (here: the name the
    # host had before #517) must not turn the review into "unknown host".
    mv "$XDG_CONFIG_HOME/atyrode/host.json" "$TMPDIR/host.json.aside"
    printf '{"id":"alex-x86_64-linux-wsl"}\n' > "$XDG_CONFIG_HOME/atyrode/host.json"
    if ! atyrode apply wsl --repo "$HOME/nix-dotfiles" --json >/dev/null 2>"$TMPDIR/wsl-apply-stale.err"; then
      echo 'apply failed with a stale host record; its diagnosis follows' >&2
      cat "$TMPDIR/wsl-apply-stale.err" >&2
      exit 1
    fi
    mv "$TMPDIR/host.json.aside" "$XDG_CONFIG_HOME/atyrode/host.json"
    rm -f "$TMPDIR/bin/sudo" "$TMPDIR/bin/clan"
    rm -rf "$machine_root" "$HOME/nix-dotfiles/sops/secrets/wsl-age.key"
    unset ATYRODE_CLAN _ATYRODE_TEST_IDENTITY_ROOT
    grep -Fx -- "os switch $ATYRODE_TEST_CANDIDATE --diff always" \
      "$TMPDIR/nh-args" >/dev/null
    grep -F -- 'install --id Zen-Team.Zen-Browser.Twilight --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity --version 1.26t' \
      "$WINGET_LOG" >/dev/null
    grep -F -- 'install --id DEVCOM.JetBrainsMonoNerdFont --exact --source winget' \
      "$WINGET_LOG" >/dev/null
    grep -Fx -- 'install --id WireGuard.WireGuard --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity' \
      "$WINGET_LOG" >/dev/null
    test -f "$WINGET_STATE/twilight"
    test -f "$WINGET_STATE/jetbrains-nerd-font"
    test -f "$WINGET_STATE/wireguard"
    protected_plan="$(TUNNEL_NOT_ELEVATED=1 atyrode windows plan wsl --json)"
    jq -e '.ready and .canApply and (.nativeConverged | not) and (.converged | not)
      and (.enrollmentPending | not) and .tunnel.status == "inspect"
      and .changes == 0 and all(.packages[]; .status == "installed")' <<<"$protected_plan" >/dev/null
    configured_plan="$(TUNNEL_PLAN_STATUS=configured atyrode windows plan wsl --json)"
    jq -e '.ready and .nativeConverged and (.converged | not) and .enrollmentPending
      and .tunnel.status == "configured" and (.tunnel.enrolled | not)' <<<"$configured_plan" >/dev/null
    set +e
    protected_apply="$(TUNNEL_APPLY_NOT_ELEVATED=1 atyrode windows apply wsl --json)"
    protected_apply_status="$?"
    set -e
    test "$protected_apply_status" = 70
    jq -e '.tunnel.status == "inspect" and (.nativeConverged | not) and (.enrollmentPending | not)' \
      <<<"$protected_apply" >/dev/null

    # An absent secret or native admin token does not block unrelated apply,
    # but neither authorizes installing or reconciling the native osquery agent.
    for deferred in missing-secret inspect; do
      report="$(OSQUERY_FRESH=1 OSQUERY_STATUS="$deferred" atyrode windows apply wsl --json)"
      jq -e --arg status "$deferred" '
        .nativeConverged and .canApply and (.converged | not) and .osquery.status == $status
        and any(.packages[]; .id == "osquery.osquery" and .status == "deferred" and (.installed | not))
      ' <<<"$report" >/dev/null
      test ! -e "$WINGET_STATE/osquery"
      test ! -e "$TMPDIR/osquery.log"
    done
    OSQUERY_FRESH=1 OSQUERY_STATUS=missing-secret atyrode windows plan wsl | grep -F 'osquery: missing-secret'
    osquery_status=0
    report="$(OSQUERY_FRESH=1 OSQUERY_STATUS=permission atyrode windows apply wsl --json)" || osquery_status=$?
    test "$osquery_status" = 69
    jq -e '(.ready | not) and (.canApply | not) and .osquery.status == "permission"' <<<"$report" >/dev/null
    test ! -e "$WINGET_STATE/osquery"
    test ! -e "$TMPDIR/osquery.log"

    # The attestation's firewall rules are placed once by an elevated apply, an
    # unelevated terminal only reports them, and a refused change fails it.
    FIREWALL_STATUS=change atyrode windows plan wsl | grep -F 'attestation firewall rules: change'
    test ! -e "$TMPDIR/firewall.log"
    report="$(FIREWALL_STATUS=change atyrode windows apply wsl --json)"
    jq -e '.nativeConverged and .firewall.status == "configured"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/firewall.log")" -eq 1
    report="$(FIREWALL_STATUS=inspect atyrode windows apply wsl --json)"
    jq -e '.nativeConverged and (.converged | not) and .firewall.status == "inspect"' <<<"$report" >/dev/null
    firewall_status=0
    report="$(FIREWALL_STATUS=blocked atyrode windows apply wsl --json)" || firewall_status=$?
    test "$firewall_status" = 70
    jq -e '(.nativeConverged | not) and .firewall.status == "blocked"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/firewall.log")" -eq 1

    # The declared networking mode is written to .wslconfig by any apply, with no
    # elevation, and the VM only takes it at its next start: the plan says so, and
    # nothing is converged while the running mode differs from the declared one.
    WSLCONFIG_STATUS=change atyrode windows plan wsl | grep -F 'WSL networking (.wslconfig): change'
    test ! -e "$TMPDIR/wslconfig.log"
    report="$(WSLCONFIG_STATUS=change atyrode windows apply wsl --json)"
    jq -e '.nativeConverged and .wslConfig.status == "configured"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/wslconfig.log")" -eq 1
    wslconfig_status=0
    report="$(WSLCONFIG_STATUS=blocked atyrode windows apply wsl --json)" || wslconfig_status=$?
    # A blocked .wslconfig (a Hyper-V firewall open to the LAN) is known in the plan, so the apply
    # refuses before it activates anything, like a blocked tunnel or osquery.
    test "$wslconfig_status" = 69
    jq -e '(.ready | not) and (.canApply | not) and (.nativeConverged | not) and .wslConfig.status == "blocked"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/wslconfig.log")" -eq 1
    printf '#!${pkgs.runtimeShell}\nprintf "%%s\\n" "$WSLINFO_MODE"\n' > "$TMPDIR/wslinfo-stub"
    chmod +x "$TMPDIR/wslinfo-stub"
    declared='${declared}'
    mismatch='${if declared == "nat" then "mirrored" else "nat"}'
    report="$(ATYRODE_WSLINFO="$TMPDIR/wslinfo-stub" WSLINFO_MODE="$mismatch" atyrode windows plan wsl --json)"
    jq -e --arg mismatch "$mismatch" '.restartRequired and (.converged | not) and .wslConfig.runtime == $mismatch
      and (.wslConfig.detail | test("wsl --shutdown"))' <<<"$report" >/dev/null
    report="$(ATYRODE_WSLINFO="$TMPDIR/wslinfo-stub" WSLINFO_MODE="$declared" atyrode windows plan wsl --json)"
    jq -e '(.restartRequired | not) and .wslConfig.restartRequired == false' <<<"$report" >/dev/null
    # The mode already matches, but the file was written after the VM started (a corrected
    # firewall key): WSL has not read it yet. After a restart the same file is old news.
    report="$(ATYRODE_WSLINFO="$TMPDIR/wslinfo-stub" WSLINFO_MODE="$declared" ATYRODE_VM_BOOT=1000 WSLCONFIG_MODIFIED=2000 atyrode windows plan wsl --json)"
    jq -e '.restartRequired and (.converged | not) and (.wslConfig.detail | test("changed after the VM started"))' <<<"$report" >/dev/null
    report="$(ATYRODE_WSLINFO="$TMPDIR/wslinfo-stub" WSLINFO_MODE="$declared" ATYRODE_VM_BOOT=3000 WSLCONFIG_MODIFIED=2000 atyrode windows plan wsl --json)"
    jq -e '(.restartRequired | not)' <<<"$report" >/dev/null
    report="$(ATYRODE_WSLINFO="$TMPDIR/wslinfo-stub" WSLINFO_MODE="$declared" ATYRODE_VM_BOOT=2000 WSLCONFIG_MODIFIED=2000 atyrode windows plan wsl --json)"
    jq -e '.restartRequired' <<<"$report" >/dev/null
    # A Hyper-V firewall that could not be read is reported, not hidden, and is not converged.
    report="$(WSLCONFIG_STATUS=inspect atyrode windows apply wsl --json)"
    jq -e '.nativeConverged and (.converged | not) and .wslConfig.status == "inspect"' <<<"$report" >/dev/null

    report="$(OSQUERY_FRESH=1 atyrode windows plan wsl --json)"
    jq -e '.canApply and .changes == 1 and .osquery.status == "missing"' <<<"$report" >/dev/null
    for pass in first repeat; do
      report="$(OSQUERY_FRESH=1 atyrode windows apply wsl --json)"
      jq -e '.nativeConverged and .changes == 0 and .osquery.status == "configured"' <<<"$report" >/dev/null
      test "$(wc -l < "$TMPDIR/osquery.log")" -eq 1
    done
    grep -F 'install --id osquery.osquery --exact --source winget' "$WINGET_LOG"
    # An unchanged guest secret restarts nothing; a rotated one is placed once.
    report="$(OSQUERY_FRESH=1 atyrode windows plan wsl --json)"
    jq -e '.osquery.status == "configured"' <<<"$report" >/dev/null
    printf 'FIXTURE_ONLY_OSQUERY_SECRET_TWO\n' > "$_ATYRODE_TEST_OSQUERY_SECRET"
    report="$(OSQUERY_FRESH=1 atyrode windows plan wsl --json)"
    jq -e '.osquery.status == "change"' <<<"$report" >/dev/null
    report="$(OSQUERY_FRESH=1 atyrode windows apply wsl --json 2> "$TMPDIR/rotation.err")"
    jq -e '.nativeConverged and .osquery.status == "configured"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/osquery.log")" -eq 2
    grep -qx FIXTURE_ONLY_OSQUERY_SECRET_TWO "$WINGET_STATE/osquery-secret"
    # A guest without the placed secret reports it and changes nothing.
    rm "$_ATYRODE_TEST_OSQUERY_SECRET"
    report="$(OSQUERY_FRESH=1 atyrode windows apply wsl --json)"
    jq -e '.nativeConverged and .osquery.status == "missing-secret"' <<<"$report" >/dev/null
    test "$(wc -l < "$TMPDIR/osquery.log")" -eq 2
    # The secret never appears in logs, reports or stderr.
    grep -rqF FIXTURE_ONLY_OSQUERY_SECRET "$TMPDIR/osquery.log" "$WINGET_LOG" "$TUNNEL_LOG" && false
    grep -qF FIXTURE_ONLY_OSQUERY_SECRET <<<"$report" && false
    grep -qF FIXTURE_ONLY_OSQUERY_SECRET "$TMPDIR/rotation.err" && false
    printf 'FIXTURE_ONLY_OSQUERY_SECRET_ONE\n' > "$_ATYRODE_TEST_OSQUERY_SECRET"
    rm "$WINGET_STATE/osquery" "$WINGET_STATE/osquery-configured" "$WINGET_STATE/osquery-secret" "$TMPDIR/osquery.log"

    # A retained profile without its client cannot authorize guest activation
    # when the elevated plan can see it. Elevated standalone repair may install
    # WireGuard, and other packages/tunnel changes wait until the retained
    # identity can be checked.
    rm -f "$TMPDIR/nh-activations" "$WINGET_STATE/twilight" "$WINGET_STATE/wireguard"
    : > "$TUNNEL_LOG"
    : > "$WINGET_LOG"
    managed_repair_status=0
    managed_repair="$(atyrode apply wsl --candidate ${wslCandidate} --json)" || managed_repair_status=$?
    test "$managed_repair_status" = 69
    jq -e '.windowsPlan.ready and (.windowsPlan.canApply | not)
      and .windowsPlan.tunnel.status == "client-missing"' <<<"$managed_repair" >/dev/null
    # Without elevation the retained profile is unreadable, and the missing
    # client cannot be reinstalled ahead of vetting it: refuse, install nothing.
    set +e
    TUNNEL_NOT_ELEVATED=1 atyrode windows apply wsl --json >/dev/null 2>"$TMPDIR/nonelevated-repair.err"
    nonelevated_repair_status="$?"
    set -e
    test "$nonelevated_repair_status" = 69
    grep -Fx "atyrode: $unelevated_refusal" "$TMPDIR/nonelevated-repair.err" >/dev/null
    grep -q '^install ' "$WINGET_LOG" && false
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    test ! -e "$WINGET_STATE/wireguard"
    # With the client installed, the declared packages reconcile but the
    # tunnel is only reported as not checked.
    touch "$WINGET_STATE/wireguard"
    nonelevated_apply="$(TUNNEL_NOT_ELEVATED=1 atyrode windows apply wsl --json)"
    jq -e '.ready and .canApply and .nativeConverged and (.converged | not)
      and .tunnel.status == "inspect" and (.enrollmentPending | not)' <<<"$nonelevated_apply" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    grep -qF 'install --id Zen-Team.Zen-Browser.Twilight' "$WINGET_LOG"
    grep -qF 'install --id WireGuard.WireGuard' "$WINGET_LOG" && false
    rm -f "$WINGET_STATE/twilight"
    TUNNEL_NOT_ELEVATED=1 atyrode windows apply wsl 2>"$TMPDIR/nonelevated-repair-human.err" >/dev/null
    grep -F 'atyrode: Windows tunnel not checked: this terminal is not elevated. To verify or change the tunnel, open Windows Terminal as Administrator, run `wsl -d atyrode-nixos`, then `atyrode apply wsl`.' \
      "$TMPDIR/nonelevated-repair-human.err" >/dev/null
    rm -f "$WINGET_STATE/twilight" "$WINGET_STATE/wireguard"
    : > "$WINGET_LOG"
    : > "$TUNNEL_LOG"
    touch "$WINGET_STATE/stable"
    if atyrode windows apply wsl --json >/dev/null; then
      echo 'WireGuard repair with a package conflict unexpectedly succeeded' >&2
      exit 1
    fi
    rm -f "$WINGET_STATE/stable"
    test ! -e "$WINGET_STATE/wireguard"
    grep -q '^install ' "$WINGET_LOG" && false

    wrong_repair_status=0
    wrong_repair="$(${mismatchedWslLauncher}/bin/atyrode windows apply wsl --json)" ||
      wrong_repair_status=$?
    test "$wrong_repair_status" = 69
    jq -e '.tunnel.status == "blocked" and (.canApply | not)' <<<"$wrong_repair" >/dev/null
    test "$(awk '/^install / { print $3 }' "$WINGET_LOG")" = 'WireGuard.WireGuard'
    test ! -e "$WINGET_STATE/twilight"
    grep -q '^Apply ' "$TUNNEL_LOG" && false

    # A broken UI settings file cannot prevent an independently authorized
    # repair of the missing native WireGuard client or the existing tunnel.
    rm -f "$WINGET_STATE/wireguard" "$TMPDIR/native-tern-settings"
    : > "$TUNNEL_LOG"
    unreadable_plan="$(TERN_SETTINGS_UNREADABLE=1 atyrode windows plan wsl --json)"
    jq -e '.ready and (.canApply | not) and .tunnel.status == "client-missing"
      and .settings.status == "unknown" and .settings.mode == "plan"' <<<"$unreadable_plan" >/dev/null
    : > "$WINGET_LOG"
    unreadable_status=0
    unreadable="$(TERN_SETTINGS_UNREADABLE=1 atyrode windows apply wsl --json)" ||
      unreadable_status=$?
    test "$unreadable_status" = 69
    jq -e '.ready and .canApply and .nativeConverged and .tunnel.status == "configured"
      and .settings.status == "unknown" and (.settingsConverged | not)' <<<"$unreadable" >/dev/null
    test "$(awk '/^install / { print $3 }' "$WINGET_LOG")" = \
      "$(printf '%s\n' WireGuard.WireGuard Zen-Team.Zen-Browser.Twilight)"
    grep -q '^Apply ' "$TUNNEL_LOG"
    test ! -e "$TMPDIR/native-tern-settings"

    # Declining at the actual terminal prompt skips settings but still runs
    # the tunnel and leaves package/tunnel readiness and convergence intact.
    : > "$TUNNEL_LOG"
    ${pkgs.python3.interpreter} - > "$TMPDIR/windows-declined.json" <<'PY'
    import os
    import subprocess
    import sys

    terminal, slave = os.openpty()
    try:
        os.write(terminal, b"n\n")
        result = subprocess.run(
            ["atyrode", "windows", "apply", "wsl", "--json"],
            stdin=slave, stderr=slave, stdout=subprocess.PIPE, timeout=30, check=False,
        )
        os.set_blocking(terminal, False)
        transcript = os.read(terminal, 65536)
        assert result.returncode == 0, transcript
        assert transcript.count(b"Apply these declared settings?") == 1 and b"[Y/n]" in transcript, transcript
        assert transcript.count(b'theme: (absent) -> "Dark"') == 1, transcript
        sys.stdout.buffer.write(result.stdout)
    finally:
        os.close(slave)
        os.close(terminal)
    PY
    jq -e '.ready and .canApply and .nativeConverged
      and .settings.mode == "plan" and (.settingsConverged | not)' "$TMPDIR/windows-declined.json" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG"
    test ! -e "$TMPDIR/native-tern-settings"
    rm -f "$WINGET_STATE/twilight"

    rm -f "$WINGET_STATE/wireguard"
    : > "$WINGET_LOG"
    repaired="$(atyrode windows apply wsl --json)"
    jq -e --arg key "$TUNNEL_PUBLIC_KEY" '.nativeConverged and .tunnel.publicKey == $key
      and .settingsConverged and .settings.mode == "apply" and [.settings.changes[].key] == ["theme"]' \
      <<<"$repaired" >/dev/null
    test -f "$TMPDIR/native-tern-settings"
    test "$(awk '/^install / { print $3 }' "$WINGET_LOG")" = \
      "$(printf '%s\n' WireGuard.WireGuard Zen-Team.Zen-Browser.Twilight)"
    test ! -e "$TMPDIR/nh-activations"

    # Enrollment and package/tunnel convergence do not excuse a failed
    # settings step. The tunnel still reconciles and keeps its enrollment.
    : > "$TUNNEL_LOG"
    : > "$WINGET_LOG"
    rm -f "$TMPDIR/native-tern-settings"
    enrolled_status=0
    enrolled_unreadable="$(TERN_SETTINGS_APPLY_FAILED=1 \
      ${enrolledWslLauncher}/bin/atyrode windows apply wsl --json 2>"$TMPDIR/windows-settings-write.err")" ||
      enrolled_status=$?
    test "$enrolled_status" = 69
    jq -e '.ready and .canApply and .nativeConverged and .tunnel.enrolled
      and .settings.status == "unknown" and .settings.mode == "apply"
      and (.settingsConverged | not) and (.converged | not)' \
      <<<"$enrolled_unreadable" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG"
    grep -q '^install ' "$WINGET_LOG" && false
    grep -qF 'could not write: C:\Users\Fixture\AppData\Roaming\Tern\settings.json' "$TMPDIR/windows-settings-write.err"
    test ! -e "$TMPDIR/native-tern-settings"

    # A native collision (even with a valid nonzero report) or unreadable
    # native status stops before any guest or Windows mutation.
    rm -f "$TMPDIR/nh-activations" "$WINGET_STATE/wireguard"
    : > "$TUNNEL_LOG"
    : > "$WINGET_LOG"
    set +e
    native_blocked="$(TUNNEL_PLAN_STATUS=blocked atyrode apply wsl --repo "$HOME/nix-dotfiles" --json)"
    native_blocked_status="$?"
    native_unknown="$(TUNNEL_PLAN_STATUS=invalid atyrode windows apply wsl --json)"
    native_unknown_status="$?"
    set -e
    test "$native_blocked_status" = 69
    test "$native_unknown_status" = 69
    jq -e '.windowsPlan.tunnel.status == "blocked" and (.windowsPlan.ready | not)' <<<"$native_blocked" >/dev/null
    jq -e '.tunnel.status == "unknown" and (.ready | not) and (.converged | not)' <<<"$native_unknown" >/dev/null
    test ! -e "$TMPDIR/nh-activations"
    test ! -e "$WINGET_STATE/wireguard"
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    grep -q '^install ' "$WINGET_LOG" && false

    rm -f "$WINGET_STATE/twilight" "$WINGET_STATE/wireguard"
    touch "$WINGET_STATE/stable"
    : > "$WINGET_LOG"
    set +e
    blocked_plan="$(atyrode windows plan wsl --json)"
    windows_blocked_plan_status="$?"
    set -e
    test "$windows_blocked_plan_status" = 69
    jq -e '
      (.ready | not)
      and ([.packages[] | select(
        .id == "Zen-Team.Zen-Browser.Twilight"
        and .status == "blocked"
        and (.detectedConflicts | index("Zen-Team.Zen-Browser"))
        and (.remediation | contains("explicitly uninstall the stable Zen package"))
      )] | length == 1)
    ' <<<"$blocked_plan" >/dev/null \
      || { echo "stable/Twilight conflict was not reported: $blocked_plan" >&2; exit 1; }
    set +e
    atyrode windows apply wsl --json \
      > "$TMPDIR/windows-blocked.out" 2> "$TMPDIR/windows-blocked.err"
    windows_blocked_status="$?"
    TUNNEL_NOT_ELEVATED=1 atyrode apply wsl --candidate ${wslCandidate} --json \
      >"$TMPDIR/wsl-conflict-inspect.out" 2>"$TMPDIR/wsl-conflict-inspect.err"
    conflict_inspect_status="$?"
    set -e
    test "$windows_blocked_status" = 69
    test "$conflict_inspect_status" = 69
    jq -e '.windowsPlan.tunnel.status == "inspect" and (.windowsPlan.ready | not)' \
      "$TMPDIR/wsl-conflict-inspect.out" >/dev/null
    grep -F 'failed native Windows readiness was not established' "$TMPDIR/wsl-conflict-inspect.err" >/dev/null
    grep -Fx 'atyrode: candidate Windows preflight refused; nothing was activated' \
      "$TMPDIR/wsl-conflict-inspect.err" >/dev/null
    grep -qF 'install --id' "$WINGET_LOG" && false
    test ! -e "$WINGET_STATE/twilight"
    test ! -e "$WINGET_STATE/wireguard"

    set +e
    ATYRODE_WINGET="$TMPDIR/bin/missing-winget.exe" \
      atyrode windows plan wsl --json \
      > "$TMPDIR/windows-unavailable.out" 2> "$TMPDIR/windows-unavailable.err"
    windows_unavailable_status="$?"
    set -e
    test "$windows_unavailable_status" = 69
    test ! -s "$TMPDIR/windows-unavailable.out"

    # The detached apply job must fail the same way as the synchronous path.
    # apply_config's command substitutions are unguarded because it assumes
    # errexit, and the worker's `set +e` was inherited by the subshell running
    # it: windows_plan's failure then became an empty string that reached
    # `jq --argjson` as a raw parse error, and the job still published success.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    rm -f "$TMPDIR/nh-activations"
    set +e
    _ATYRODE_TEST_SYSTEMD_AVAILABLE=1 \
      ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run" \
      ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      ATYRODE_WINGET="$TMPDIR/bin/missing-winget.exe" \
      atyrode apply wsl --repo "$HOME/nix-dotfiles" \
      > "$TMPDIR/wsl-job.out" 2> "$TMPDIR/wsl-job.err"
    wsl_job_status="$?"
    set -e
    test "$wsl_job_status" = 69
    test ! -e "$TMPDIR/nh-activations"
    wsl_job_id="$(cat "$XDG_STATE_HOME/atyrode/apply-jobs/latest")"
    jq -e '.phase == "failed" and .exitCode == 69 and .activationCompleted == false' \
      "$XDG_STATE_HOME/atyrode/apply-jobs/$wsl_job_id/result.json" >/dev/null

    # Production resolves winget.exe off PATH, and WSL appends the Windows
    # entries to the session PATH only - the systemd user manager never gets
    # them. The apply worker therefore has to be handed the submitter's PATH,
    # or every Windows reconciliation fails with an unavailable winget.exe on a
    # host where the interactive shell finds it fine.
    rm -rf "$XDG_STATE_HOME/atyrode/apply-jobs" "$TMPDIR/fake-systemd"
    # The blocked-conflict scenario above left the stable Zen package present;
    # clear it so this scenario turns on interop reachability alone.
    rm -f "$WINGET_STATE/stable" "$WINGET_STATE/twilight"
    touch "$WINGET_STATE/wireguard"
    : > "$WINGET_LOG"
    : > "$TUNNEL_LOG"
    mv "$XDG_CONFIG_HOME/atyrode/host.json" "$TMPDIR/host.json.before-worker"
    printf '%s\n' '{"id":"alex-x86_64-linux-wsl"}' > "$XDG_CONFIG_HOME/atyrode/host.json"
    mkdir -p "$TMPDIR/recovered-windows"
    cat > "$TMPDIR/bin/cmd.exe" <<'EOF'
    #!${pkgs.runtimeShell}
    if [[ "$*" == "/d /u /c path" ]]; then
      ${pkgs.python3.interpreter} -c 'import sys; sys.stdout.buffer.write("PATH=C:\\Fixture\r\n".encode("utf-16-le"))'
    fi
    EOF
    cat > "$TMPDIR/bin/wslpath" <<'EOF'
    #!${pkgs.runtimeShell}
    test "$*" = '-u C:\Fixture' || exit 1
    printf '%s\n' "$TMPDIR/recovered-windows"
    EOF
    printf '#!${pkgs.runtimeShell}\nexit 0\n' > "$TMPDIR/recovered-windows/tern-interop-fixture.exe"
    chmod +x "$TMPDIR/bin/cmd.exe" "$TMPDIR/bin/wslpath" \
      "$TMPDIR/recovered-windows/tern-interop-fixture.exe"
    env -u WSLPATH -u ATYRODE_WINGET TERN_SETTINGS_NEEDS_RECOVERED_PATH=1 \
      atyrode windows apply wsl --json > "$TMPDIR/windows-recovered-path.out"
    jq -e '.nativeConverged and .settings.status == "readable" and .settings.mode == "apply"' \
      "$TMPDIR/windows-recovered-path.out" >/dev/null
    rm -f "$TMPDIR/native-tern-settings"
    : > "$TMPDIR/sudo-bin/sudo.log"
    : > "$WINGET_LOG"
    : > "$TUNNEL_LOG"
    set +e
    env -u ATYRODE_WINGET \
      WSLPATH="$TMPDIR/bin" \
      ATYRODE_NH_DELAY=0 \
      ATYRODE_HOST=alex-x86_64-linux-wsl ATYRODE_TEST_MANAGER_HOST=dev-01 \
      _ATYRODE_TEST_SYSTEMD_AVAILABLE=1 \
      ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run" \
      ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      atyrode apply --repo "$HOME/nix-dotfiles" --json --settings keep \
      > "$TMPDIR/wsl-path.out" 2> "$TMPDIR/wsl-path.err"
    wsl_path_status="$?"
    set -e
    if [[ "$wsl_path_status" != 0 ]]; then
      echo "apply through the job worker failed with $wsl_path_status" >&2
      exit 1
    fi
    grep -qF -- '--version' "$WINGET_LOG"
    grep -q '^Apply ' "$TUNNEL_LOG"
    jq -se 'length == 1 and .[0].windowsResult.nativeConverged and .[0].windowsResult.enrollmentPending' \
      "$TMPDIR/wsl-path.out" >/dev/null
    atyrode apply-status --json | jq -e '
      .result.activationCompleted and .result.exitCode == 0
      and .report.windowsResult.enrollmentPending
      and .report.windowsResult.settings.mode == "plan"
      and (.report.windowsResult.settingsConverged | not)
      and (.output | contains("[Windows Tern] theme: (absent) -> \"Dark\""))
      and (.output | contains("ok live settings kept"))
      and (.output | contains("Converge the account login shell"))
      and (.output | contains("Arm the hourly archive timer"))
      and (.output | contains("Review the provisioning surfaces"))
      and (.output | contains("Render this machine"))
    ' >/dev/null
    test ! -e "$TMPDIR/native-tern-settings"
    # The supervised job worker has no terminal and reads the guest secret
    # through passwordless sudo -n; the helper received it (configured, not
    # missing-secret) and nothing leaked into the job's output.
    grep -q '^sudo -n cat -- ' "$TMPDIR/sudo-bin/sudo.log"
    jq -se '.[0].windowsResult.osquery.status == "configured"' "$TMPDIR/wsl-path.out" >/dev/null
    grep -rqF FIXTURE_ONLY_OSQUERY_SECRET "$TMPDIR/wsl-path.out" "$TMPDIR/wsl-path.err" "$XDG_STATE_HOME/atyrode/apply-jobs" && false

    # Without elevation the apply still switches the guest and reconciles the
    # packages, and the unchecked tunnel is a skipped step, not a failure. The
    # tunnel helper is asked for a Plan only, never an Apply.
    rm -f "$WINGET_STATE/twilight"
    : > "$WINGET_LOG"
    : > "$TUNNEL_LOG"
    rm -f "$TMPDIR/nh-activations"
    set +e
    env -u ATYRODE_WINGET \
      TUNNEL_NOT_ELEVATED=1 \
      WSLPATH="$TMPDIR/bin" \
      ATYRODE_NH_DELAY=0 \
      ATYRODE_HOST=alex-x86_64-linux-wsl ATYRODE_TEST_MANAGER_HOST=dev-01 \
      _ATYRODE_TEST_SYSTEMD_AVAILABLE=1 \
      ATYRODE_SYSTEMD_RUN="$TMPDIR/bin/fake-systemd-run" \
      ATYRODE_SYSTEMCTL="$TMPDIR/bin/fake-systemctl" \
      atyrode apply --repo "$HOME/nix-dotfiles" --json \
      > "$TMPDIR/wsl-inspect-apply.out" 2> "$TMPDIR/wsl-inspect-apply.err"
    inspect_apply_status="$?"
    set -e
    test "$inspect_apply_status" = 0
    test -s "$TMPDIR/nh-activations"
    grep -Fx "Plan ${targetAtyrode}/libexec/atyrode/windows/tern-tunnel.exe" "$TUNNEL_LOG" >/dev/null
    grep -q '^Apply ' "$TUNNEL_LOG" && false
    grep -qF 'install --id Zen-Team.Zen-Browser.Twilight' "$WINGET_LOG"
    test -f "$WINGET_STATE/twilight"
    jq -se 'length == 1 and .[0].windowsPlan.canApply and .[0].windowsPlan.tunnel.status == "inspect"
      and .[0].windowsResult.nativeConverged and (.[0].windowsResult.converged | not)
      and .[0].windowsResult.tunnel.status == "inspect"' "$TMPDIR/wsl-inspect-apply.out" >/dev/null
    atyrode apply-status --json | jq -e '.result.activationCompleted and .result.exitCode == 0
      and .report.windowsResult.tunnel.status == "inspect"' >/dev/null
    skip_note='skipped Windows tunnel not checked: this terminal is not elevated. To verify or change the tunnel, open Windows Terminal as Administrator, run `wsl -d atyrode-nixos`, then `atyrode apply wsl`.'
    grep -Fc -- "$skip_note" "$TMPDIR/wsl-inspect-apply.err" | grep -Fx 1 >/dev/null
    grep -F 'ok tunnel not checked: this terminal is not elevated' "$TMPDIR/wsl-inspect-apply.err" >/dev/null
    grep -qF 'Apply incomplete for' "$TMPDIR/wsl-inspect-apply.err" && false
    grep -E 'Apply complete for|Activated with outstanding configuration for' "$TMPDIR/wsl-inspect-apply.err" >/dev/null
    mv "$TMPDIR/host.json.before-worker" "$XDG_CONFIG_HOME/atyrode/host.json"

    # A plan whose query fails installs nothing; the log is cleared so the
    # negative reads this run alone and not the apply above.
    : > "$WINGET_LOG"
    set +e
    WINGET_QUERY_ERROR=1 atyrode windows plan wsl --json \
      > "$TMPDIR/windows-query-error.out" 2> "$TMPDIR/windows-query-error.err"
    windows_query_error_status="$?"
    set -e
    test "$windows_query_error_status" = 69
    test ! -s "$TMPDIR/windows-query-error.out"
    grep -qF '(exit 45)' "$TMPDIR/windows-query-error.err"
    grep -qF 'install --id' "$WINGET_LOG" && false

    export PATH="$fixture_path_before_sudo"
    unset fixture_path_before_sudo ATYRODE_WINGET ATYRODE_TERN_TUNNEL ATYRODE_TERN_SETTINGS WINGET_LOG WINGET_STATE TUNNEL_LOG TUNNEL_STATE TUNNEL_PUBLIC_KEY _ATYRODE_TEST_WSL
    export ATYRODE_TEST_CANDIDATE="$before_wsl_candidate"
    export _ATYRODE_TEST_HOSTNAME=fixture-linux
    printf '%s\n' development-x86_64-linux > "$XDG_STATE_HOME/atyrode/dotfiles-config"

    # System diagnostics distinguish installed binaries from operational
    # readiness without touching the build host's account or services.
    linux_ready="$TMPDIR/linux-ready.json"
    jq -n --arg path "$HOME/.nix-profile/bin/zsh" '{
      loginShell: {path:$path, executable:true, listed:true},
      nix: {
        daemonReachable:true,
        trustedUsersExact:true,
        substitutersExact:true,
        trustedKeysExact:true,
        signaturesRequired:true,
        optimiserScheduled:false,
        rawSubstituter:"https://super-secret@example.invalid/cache?token=super-secret"
      },
      container: {dockerGroup:false, mode:"rootless"},
      device: {adbAvailable:true, policy:"uaccess"},
      homebrew: {available:false, drift:false}
    }' > "$linux_ready"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$linux_ready"
    system_result="$(atyrode doctor system fixture-desktop --json)"
    jq -e '
      .schemaVersion == 1
      and .command == "doctor system"
      and .ok
      and .mutationBoundary == "read-only probes"
      and (.checks | map(.id)) == [
        "login-shell",
        "nix-daemon",
        "nix-policy",
        "container-engine",
        "antivirus-data",
        "device-permissions",
        "homebrew-drift",
        "bootstrap-residue",
        "background-jobs"
      ]
      and (.checks[] | select(.id == "container-engine") | .actual.mode) == "rootless"
      and (.checks[] | select(.id == "antivirus-data") | .code) == "not-configured"
      and (.checks[] | select(.id == "homebrew-drift") | .status) == "not-applicable"
    ' <<< "$system_result" >/dev/null
    if grep -q 'super-secret' <<< "$system_result"; then
      echo 'system diagnostics exposed raw Nix configuration' >&2
      exit 1
    fi

    # A Home Manager-only Linux host whose daemon lists caches or keys beyond
    # the reviewed ones: trust and signatures are right, and the cache lists
    # alone still make the policy drift.
    linux_cache_drift="$TMPDIR/linux-cache-drift.json"
    jq '.nix.substitutersExact = false | .nix.trustedKeysExact = false' "$linux_ready" > "$linux_cache_drift"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$linux_cache_drift"
    if atyrode doctor system fixture-desktop --json > "$TMPDIR/linux-cache-drift.out"; then
      echo 'a daemon with unreviewed cache lists unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "nix-policy") | .code) == "nix-policy-drift"
    ' "$TMPDIR/linux-cache-drift.out" >/dev/null
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$linux_ready"

    minimal_result="$(atyrode doctor system development-x86_64-linux --json)"
    # development-x86_64-linux carries the containers capability but not mobile, so
    # container-engine resolves against the rootless fixture (ok) while
    # device-permissions stays not-applicable — a mixed host, unlike the desktop.
    jq -e '
      .ok
      and (.checks[] | select(.id == "container-engine") | .status) == "ok"
      and (.checks[] | select(.id == "device-permissions") | .status) == "not-applicable"
    ' <<< "$minimal_result" >/dev/null

    antivirus_present="$TMPDIR/antivirus-present.json"
    jq '.antivirus.binariesPresent = true' "$linux_ready" > "$antivirus_present"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$antivirus_present"
    if atyrode doctor system fixture-desktop --json > "$TMPDIR/antivirus-present.out"; then
      echo 'unmanaged ClamAV binaries unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "antivirus-data") | .code) == "unmanaged-antivirus-present"
    ' "$TMPDIR/antivirus-present.out" >/dev/null

    # The real Android rule parser requires one active Android/ADB-identified
    # vendor line to carry the accepted access policy. It ignores unrelated,
    # split, commented, and unreadable rules without printing filesystem errors.
    android_probe="$TMPDIR/android-probe.json"
    jq '.device = {adbAvailable:true}' "$linux_ready" > "$android_probe"
    android_rules="$TMPDIR/udev-rules"
    mkdir "$android_rules"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$android_probe"
    export _ATYRODE_TEST_UDEV_ROOT="$android_rules"
    cat > "$android_rules/51-android.rules" <<'EOF'
    SUBSYSTEM=="usb", ATTR{idVendor}=="18d1"
    SUBSYSTEM=="video4linux", TAG+="uaccess"
    EOF
    if atyrode doctor system fixture-desktop --json \
      > "$TMPDIR/android-split.out" 2> "$TMPDIR/android-split.err"; then
      echo 'unrelated Android rule lines unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    test ! -s "$TMPDIR/android-split.err"
    jq -e '
      (.checks[] | select(.id == "device-permissions") | .code) == "android-device-permissions"
    ' "$TMPDIR/android-split.out" >/dev/null

    cat > "$android_rules/51-android.rules" <<'EOF'
    SUBSYSTEM=="usb", ATTR{idVendor}=="18d1", TAG+="uaccess"
    EOF
    atyrode doctor system fixture-desktop --json | jq -e '.ok' >/dev/null

    chmod 000 "$android_rules/51-android.rules"
    if atyrode doctor system fixture-desktop --json \
      > "$TMPDIR/android-unreadable.out" 2> "$TMPDIR/android-unreadable.err"; then
      echo 'an unreadable Android rule unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    test ! -s "$TMPDIR/android-unreadable.err"
    chmod 600 "$android_rules/51-android.rules"
    unset _ATYRODE_TEST_UDEV_ROOT

    linux_incomplete="$TMPDIR/linux-incomplete.json"
    jq -n '{
      loginShell: {path:"/bin/bash", executable:true, listed:true},
      nix: {
        daemonReachable:false,
        trustedUsersExact:false,
        substitutersExact:false,
        trustedKeysExact:false,
        signaturesRequired:false,
        optimiserScheduled:false
      },
      container: {dockerGroup:true, mode:"rootful"},
      device: {adbAvailable:true, policy:"missing"},
      homebrew: {available:false, drift:true}
    }' > "$linux_incomplete"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$linux_incomplete"
    if atyrode doctor system fixture-desktop --json > "$TMPDIR/linux-incomplete.out"; then
      echo 'incomplete Linux system unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.ok | not)
      and ([.checks[] | select(.status == "incomplete") | .code] | index("login-shell-mismatch"))
      and ([.checks[] | select(.status == "incomplete") | .code] | index("nix-daemon-unreachable"))
      and ([.checks[] | select(.status == "incomplete") | .code] | index("nix-policy-drift"))
      and ([.checks[] | select(.status == "incomplete") | .code] | index("docker-group-membership"))
      and ([.checks[] | select(.status == "incomplete") | .code] | index("android-device-permissions"))
    ' "$TMPDIR/linux-incomplete.out" >/dev/null

    server_ready="$TMPDIR/server-ready.json"
    jq '.loginShell.path = "/run/current-system/sw/bin/zsh"' "$linux_ready" > "$server_ready"
    export _ATYRODE_TEST_USER=fixture
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$server_ready"
    server_result="$(atyrode doctor system fixture-nixos --json)"
    jq -e '
      .ok
      and ([.checks[] | select(.id == "login-shell" or .id == "nix-daemon" or
          .id == "nix-policy" or .id == "container-engine" or
          .id == "antivirus-data" or .id == "device-permissions") | .owner]
        | all(. == "nixos"))
      and (.checks[] | select(.id == "nix-policy") | .expected.trustedUsers) == ["fixture", "root"]
    ' <<< "$server_result" >/dev/null

    # NixOS can install a generated wrapped Zsh as the account shell. The
    # wrapper is system-owned and executable but is not itself listed in
    # /etc/shells, so diagnostics accept this NixOS-specific representation.
    server_wrapped_ready="$TMPDIR/server-wrapped-ready.json"
    jq '.loginShell = {
      path:"/nix/store/00000000000000000000000000000000-wrapped-zsh/wrapper",
      executable:true,
      listed:false
    }' "$linux_ready" > "$server_wrapped_ready"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$server_wrapped_ready"
    atyrode doctor system fixture-nixos --json | jq -e '
      .ok and (.checks[] | select(.id == "login-shell") | .status) == "ok"
    ' >/dev/null

    # NixOS-WSL is selected by its activation backend, not by adding the
    # unrelated server capability to a workstation host.
    export _ATYRODE_TEST_USER=alex
    export _ATYRODE_TEST_HOSTNAME=wsl
    wsl_result="$(atyrode doctor system wsl --json)"
    jq -e '
      .ok
      and (.checks[] | select(.id == "login-shell") | .status) == "ok"
      and ([.checks[] | select(.id == "login-shell" or .id == "nix-daemon" or
          .id == "nix-policy") | .owner] | all(. == "nixos"))
    ' <<< "$wsl_result" >/dev/null
    export _ATYRODE_TEST_USER=fixture
    export _ATYRODE_TEST_HOSTNAME=fixture-linux

    server_wrong_wrapper="$TMPDIR/server-wrong-wrapper.json"
    jq '.loginShell = {
      path:"/nix/store/00000000000000000000000000000000-wrapped-bash/wrapper",
      executable:true,
      listed:false
    }' "$linux_ready" > "$server_wrong_wrapper"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$server_wrong_wrapper"
    if atyrode doctor system fixture-nixos --json > "$TMPDIR/server-wrong-wrapper.out"; then
      echo 'a non-Zsh NixOS wrapper unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "login-shell") | .code) == "login-shell-mismatch"
    ' "$TMPDIR/server-wrong-wrapper.out" >/dev/null

    darwin_ready="$TMPDIR/darwin-ready.json"
    jq -n '{
      loginShell: {path:"/run/current-system/sw/bin/zsh", executable:true, listed:true},
      nix: {
        daemonReachable:true,
        trustedUsersExact:true,
        substitutersExact:true,
        trustedKeysExact:true,
        signaturesRequired:true,
        optimiserScheduled:true
      },
      container: {dockerGroup:false, mode:"orbstack"},
      device: {adbAvailable:true, policy:"macos-user-authorization"},
      homebrew: {available:true, drift:false},
      backgroundJobs: [
        {label:"org.nixos.activate-system", state:"loaded"},
        {label:"org.nixos.nix-daemon", state:"loaded"}
      ]
    }' > "$darwin_ready"
    export _ATYRODE_TEST_SYSTEM="aarch64-darwin"
    export _ATYRODE_TEST_USER=alex
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_ready"
    # The residue probe reads a real /etc unless a scenario relocates it, and
    # the Darwin builder has one; every reading below is about the fixture,
    # not about the machine CI happens to run on.
    mkdir -p "$TMPDIR/etc-clean"
    export _ATYRODE_TEST_ETC_ROOT="$TMPDIR/etc-clean"
    if ! darwin_result="$(atyrode doctor system macbook --json \
      2>"$TMPDIR/darwin-ready.err")"; then
      echo 'the ready Darwin fixture did not pass diagnostics' >&2
      cat "$TMPDIR/darwin-ready.err" >&2
      printf '%s\n' "$darwin_result" >&2
      exit 1
    fi
    jq -e '
      .ok
      and .platform == "darwin"
      and (.checks[] | select(.id == "container-engine") | .actual.mode) == "orbstack"
      and (.checks[] | select(.id == "device-permissions") | .status) == "ok"
      and (.checks[] | select(.id == "homebrew-drift") | .status) == "ok"
    ' <<< "$darwin_result" >/dev/null
    jq -e '(.checks[] | select(.id == "bootstrap-residue")
      | .status == "ok" and .owner == "bootstrap")' <<<"$darwin_result" >/dev/null
    jq -e '(.checks[] | select(.id == "background-jobs") | .status) == "ok"' <<<"$darwin_result" >/dev/null

    # A job that macOS blocks is named, in the summary and in the list.
    darwin_blocked_job="$TMPDIR/darwin-blocked-job.json"
    jq '.backgroundJobs[0].state = "missing"' "$darwin_ready" > "$darwin_blocked_job"
    if _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_blocked_job" atyrode doctor system macbook > "$TMPDIR/darwin-blocked-job.out"; then
      echo 'a blocked background job unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    grep -qF 'macOS does not run org.nixos.activate-system;' "$TMPDIR/darwin-blocked-job.out"
    grep -qxF '  org.nixos.activate-system: missing' "$TMPDIR/darwin-blocked-job.out"
    grep -qxF '  org.nixos.nix-daemon: loaded' "$TMPDIR/darwin-blocked-job.out"

    # Each state install.sh repairs before Nix exists, seen once Nix does.
    dirty_etc="$TMPDIR/etc-dirty"
    mkdir -p "$dirty_etc/profile.d" "$dirty_etc/ssl/certs" "$dirty_etc/nix" "$dirty_etc/zsh"
    printf 'original bashrc\n' > "$dirty_etc/bashrc.backup-before-nix"
    printf 'installer bashrc\n' > "$dirty_etc/bashrc"
    { printf 'export PATH=/nix/var/nix/profiles/default/bin\n'; printf '# End Nix\n'; } \
      > "$dirty_etc/zshrc"
    ln -s /nix/store/00000000000000000000000000000000-gone/etc/zshenv "$dirty_etc/zshenv"
    printf 'ssl-cert-file = %s\n' "$dirty_etc/ssl/certs/ca-bundle.crt" > "$dirty_etc/nix/nix.conf"
    : > "$dirty_etc/ssl/certs/ca-bundle.crt"
    printf 'UUID=DEAD-BEEF /nix apfs rw,noauto,nobrowse,nosuid,noatime\n' > "$dirty_etc/fstab"
    _ATYRODE_TEST_ETC_ROOT="$dirty_etc" atyrode doctor system macbook --json \
      > "$TMPDIR/darwin-residue.out" && {
      echo 'bootstrap residue did not fail diagnostics' >&2
      exit 1
    }
    jq -e '(.checks[] | select(.id == "bootstrap-residue")) as $c
      | $c.status == "incomplete"
      and $c.code == "bootstrap-residue"
      and ($c.actual.shellProfileBackups | index("'"$dirty_etc"'/bashrc"))
      and ($c.actual.unrecognisedProfiles | index("'"$dirty_etc"'/zshrc"))
      and ($c.actual.staleEtcLinks | index("'"$dirty_etc"'/zshenv"))
      and ($c.actual.brokenTrustAnchors | index("'"$dirty_etc"'/ssl/certs/ca-bundle.crt"))
      and ($c.actual.staleFstabEntry == "'"$dirty_etc"'/fstab")
      and ($c.remediation | contains("bootstrap/install.sh plan --config macbook"))
    ' "$TMPDIR/darwin-residue.out" >/dev/null
    # A backup a completed install left identical to its target is not residue.
    cp "$dirty_etc/bashrc.backup-before-nix" "$dirty_etc/bashrc"
    rm -f "$dirty_etc/zshrc" "$dirty_etc/zshenv" "$dirty_etc/fstab"
    : > "$dirty_etc/nix/nix.conf"
    printf 'anchors\n' > "$dirty_etc/ssl/certs/ca-certificates.crt"
    _ATYRODE_TEST_ETC_ROOT="$dirty_etc" atyrode doctor system macbook --json \
      > "$TMPDIR/darwin-residue-clean.out"
    jq -e '(.checks[] | select(.id == "bootstrap-residue") | .status) == "ok"' \
      "$TMPDIR/darwin-residue-clean.out" >/dev/null

    darwin_missing_adb="$TMPDIR/darwin-missing-adb.json"
    jq '.device.adbAvailable = false' "$darwin_ready" > "$darwin_missing_adb"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_missing_adb"
    if atyrode doctor system macbook --json > "$TMPDIR/darwin-missing-adb.out"; then
      echo 'Darwin mobile readiness ignored a missing ADB binary' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "device-permissions") | .code) == "android-tools-missing"
    ' "$TMPDIR/darwin-missing-adb.out" >/dev/null

    darwin_drift="$TMPDIR/darwin-drift.json"
    jq '.homebrew.drift = true' "$darwin_ready" > "$darwin_drift"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_drift"
    if atyrode doctor system macbook --json > "$TMPDIR/darwin-drift.out"; then
      echo 'Homebrew drift unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "homebrew-drift") | .code) == "homebrew-drift"
    ' "$TMPDIR/darwin-drift.out" >/dev/null

    darwin_probe_failure="$TMPDIR/darwin-probe-failure.json"
    jq '.homebrew.probeFailed = true' "$darwin_ready" > "$darwin_probe_failure"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_probe_failure"
    if atyrode doctor system macbook --json > "$TMPDIR/darwin-probe-failure.out"; then
      echo 'Homebrew probe failure unexpectedly passed diagnostics' >&2
      exit 1
    else
      test "$?" -eq 69
    fi
    jq -e '
      (.checks[] | select(.id == "homebrew-drift") | .code) == "homebrew-probe-failed"
    ' "$TMPDIR/darwin-probe-failure.out" >/dev/null

    export _ATYRODE_TEST_SYSTEM="x86_64-linux"
    export _ATYRODE_TEST_USER="fixture"
    export _ATYRODE_TEST_SYSTEM_FIXTURE="$linux_ready"
    security_result="$(atyrode doctor system fixture-security --json)"
    jq -e '
      (.checks[] | select(.id == "antivirus-data") | .status) == "not-applicable"
      and (.checks[] | select(.id == "antivirus-data") | .code) == "not-configured"
    ' <<< "$security_result" >/dev/null

    if atyrode doctor system fixture-security --unknown >/dev/null 2>&1; then
      echo 'unknown doctor system option unexpectedly succeeded' >&2
      exit 1
    else
      test "$?" -eq 64
    fi
    export _ATYRODE_TEST_USER="wrong-user"
    if atyrode doctor system fixture-security --json >/dev/null 2>&1; then
      echo 'system diagnostics ignored host identity mismatch' >&2
      exit 1
    else
      test "$?" -eq 65
    fi

    # Homebrew drift detection must remain read-only, even with hostile
    # caller settings. A darwin fixture with no .homebrew key falls through
    # to the live branch, so HOMEBREW_BUNDLE_FILE and HOMEBREW_NO_AUTO_UPDATE
    # must not reach it.
    cat > "$TMPDIR/bin/brew" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/brew-args"
    printf 'bundle-file=%s auto-update=%s\n' \
      "''${HOMEBREW_BUNDLE_FILE-unset}" "''${HOMEBREW_NO_AUTO_UPDATE-unset}" \
      >> "$TMPDIR/brew-env"
    if IFS= read -r stdin_line; then
      printf 'stdin=%s\n' "$stdin_line" >> "$TMPDIR/brew-stdin"
    else
      printf 'stdin=closed\n' >> "$TMPDIR/brew-stdin"
    fi
    EOF
    chmod +x "$TMPDIR/bin/brew"
    darwin_live_brew="$TMPDIR/darwin-live-brew.json"
    jq 'del(.homebrew)' "$darwin_ready" > "$darwin_live_brew"
    rm -f "$TMPDIR/brew-args" "$TMPDIR/brew-env" "$TMPDIR/brew-stdin"
    live_brew_result="$(HOMEBREW_BUNDLE_FILE="$TMPDIR/caller-Brewfile" \
      HOMEBREW_NO_AUTO_UPDATE=0 \
      _ATYRODE_TEST_SYSTEM=aarch64-darwin _ATYRODE_TEST_USER=alex \
      _ATYRODE_TEST_SYSTEM_FIXTURE="$darwin_live_brew" \
      atyrode doctor system macbook --json <<<'PROMPT-ANSWER')"
    jq -e '.checks[] | select(.id == "homebrew-drift")
      | .status == "ok" and .actual.available and (.actual.drift | not)
        and (.actual.probeFailed | not)' <<<"$live_brew_result" >/dev/null \
      || { echo "the live Homebrew probe verdict is wrong: $live_brew_result" >&2; exit 1; }
    grep -qxE 'bundle check --no-upgrade --file /nix/store/[^ ]+-atyrode-Brewfile' \
      "$TMPDIR/brew-args" \
      || { echo "drift probe must check against the immutable Brewfile: $(cat "$TMPDIR/brew-args")" >&2; exit 1; }
    grep -qxE 'bundle cleanup --file /nix/store/[^ ]+-atyrode-Brewfile' \
      "$TMPDIR/brew-args" \
      || { echo "drift probe must run a flagless bundle cleanup: $(cat "$TMPDIR/brew-args")" >&2; exit 1; }
    test "$(wc -l < "$TMPDIR/brew-args")" = 2 \
      || { echo "drift probe ran unexpected brew commands: $(cat "$TMPDIR/brew-args")" >&2; exit 1; }
    test "$(LC_ALL=C sort -u "$TMPDIR/brew-env")" = 'bundle-file=unset auto-update=1' \
      || { echo "drift probe must drop a caller Brewfile and disable auto-update: $(cat "$TMPDIR/brew-env")" >&2; exit 1; }
    test "$(LC_ALL=C sort -u "$TMPDIR/brew-stdin")" = stdin=closed \
      || { echo "drift probe must never read the caller's stdin: $(cat "$TMPDIR/brew-stdin")" >&2; exit 1; }
    mkdir "$out"
  ''
