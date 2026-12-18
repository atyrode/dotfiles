{ atyrode, pkgs }:

let
  fixtures = import ../lib/atyrode-fixtures.nix { inherit pkgs; };
  # A signing identity the check owns: the private key doctor git is pointed
  # at, and a signer set that reviews it. The CLI under test is built against
  # that set, so "authorized" is reachable without committing a fixture key to
  # the fleet's own allowed-signers.
  fixtureSigner = pkgs.runCommand "fixture-git-signer" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir -p "$out"
    ssh-keygen -q -t ed25519 -N "" -C "alex@tyrode.dev (fixture signing)" -f "$out/signing-key"
    ssh-keygen -q -t ed25519 -N "" -C "fixture authentication" -f "$out/auth-key"
    printf 'alex@tyrode.dev %s\n' "$(cut -d' ' -f1,2 "$out/signing-key.pub")" > "$out/allowed-signers"
  '';
  signerAtyrode = atyrode.override { gitAllowedSigners = "${fixtureSigner}/allowed-signers"; };
  githubProbe = pkgs.writeShellScript "fixture-github-keys" ''
    [[ "$1" == api ]] || exit 1
    printf '%s\n' "$*" >> "$GH_PROBE_LOG"
    case "$ATYRODE_GH_CASE" in
      denied) exit 1 ;;
      malformed) printf '{"message":"unavailable"}\n'; exit ;;
      invalid-key) printf '[{"key":"not-a-key"}]\n'; exit ;;
      unregistered) printf '[]\n'; exit ;;
    esac
    if [[ "''${*: -1}" == user/keys ]]; then
      jq -nc --arg key "$SIGNING_PUBLIC" '[{key:$key}]'
      [[ "$ATYRODE_GH_CASE" != registered ]] ||
        jq -nc --arg key "$AUTH_PUBLIC" '[{key:$key}]'
    else
      jq -nc --arg key "$AUTH_PUBLIC" '[{key:$key}]'
    fi
  '';
  # Redirect only the staging directory, never change the builder's /dev/shm.
  # Load the packaged command with --help, then restore its real probe inside
  # each isolated call. The build directory itself may or may not be tmpfs.
  stagingCli = pkgs.writeShellScript "fixture-clan-staging" ''
    source ${atyrode}/bin/.atyrode-wrapped --help >/dev/null
    fleet_clan_staging_ready() (
      # Sample a child's environment even when the directory disappeared and
      # the real probe will fail before spawning stat. Never log the match.
      if env | grep -Ff "$RELEASE_TOKEN_FILE" >/dev/null; then
        : > "$TMPDIR/release-staging-leak"
      fi
      source "$lib_dir/fleet.sh"
      if [[ "$1" == /dev/shm ]]; then
        set -- "$TMPDIR/release-stage"
        stat() { echo tmpfs; }
        case "''${STAGING_FAILURE:-}" in
          disk) stat() { echo ext4; } ;;
          create) mktemp() { return 1; } ;;
          write) trap "" XFSZ; ulimit -Sf 0 ;;
          remove) rm() { command rm "$@"; return 1; } ;;
        esac
      fi
      fleet_clan_staging_ready "$@"
    )
    main "$@"
  '';
in
pkgs.runCommand "check-atyrode-credentials"
  {
    nativeBuildInputs = [
      atyrode
      pkgs.gh
      pkgs.jq
    ];
  }
  ''
    ${fixtures.base}
    ${fixtures.gitNh}
    cat > "$TMPDIR/bin/age-keygen" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "''${1:-}" == -y ]] || exit 64
    printf '%s\n' 'age1pjcf90jv97whw39dxtynv99rwgdj4u7nuy7m3a4fvhgfrsrgvsespknzgm'
    EOF
    cat > "$TMPDIR/bin/fleet-clan" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/clan-args"
    case "''${1:-} ''${2:-}" in
      "vars check") [[ -z "''${ATYRODE_TEST_VARS_INCOMPLETE:-}" ]] || exit 1 ;;
      "vars upload") printf 'upload\n' >> "$TMPDIR/fleet-order" ;;
      *) exit 64 ;;
    esac
    EOF
    cat > "$TMPDIR/bin/fleet-nix" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/fleet-nix-args"
    case "''${1:-}" in
      eval)
        case "$*" in
          *targetHost*) printf '%s\n' 'alex@target.example' ;;
          *) printf '%s\n' '/nix/store/test-fixture-nixos-system.drv' ;;
        esac
        ;;
      build)
        printf 'build\n' >> "$TMPDIR/fleet-order"
        printf '%s\n' "$ATYRODE_TEST_CANDIDATE"
        ;;
      copy) printf 'copy\n' >> "$TMPDIR/fleet-order" ;;
      *) exit 64 ;;
    esac
    EOF
    cat > "$TMPDIR/bin/fleet-ssh" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/fleet-ssh-args"
    [[ -z "''${ATYRODE_TEST_SSH_UNREACHABLE:-}" ]] || exit 255
    if [[ "$*" == *'--preview-json'* ]]; then
      printf 'preview\n' >> "$TMPDIR/fleet-order"
      if [[ "''${ATYRODE_TEST_REMOTE_LEGACY:-0}" == 1 ]]; then
        printf '{"schemaVersion":1}\n'
      else
        printf '{"disruption":{"schemaVersion":1,"status":"%s","fingerprint":"%s","effects":[],"reasons":[]}}\n' \
          "''${ATYRODE_TEST_REMOTE_DISRUPTION:-safe}" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      fi
    elif [[ "$*" == *'--expected-disruption'* ]]; then
      [[ "$*" == *"--candidate $ATYRODE_TEST_CANDIDATE --expected-disruption aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"* ]] || exit 65
      printf 'activate\n' >> "$TMPDIR/fleet-order"
    fi
    if [[ "$*" == *'atyrode doctor host --json'* ]]; then
      printf '%s\n' "{\"ok\":true,\"host\":\"''${ATYRODE_TEST_REPORTED_HOST:-fixture-nixos}\"}"
    fi
    EOF
    chmod +x "$TMPDIR/bin/age-keygen" \
      "$TMPDIR/bin/fleet-clan" "$TMPDIR/bin/fleet-nix" "$TMPDIR/bin/fleet-ssh"
    mkdir -p "$TMPDIR/repo"
    touch "$TMPDIR/repo/flake.nix"
    ${pkgs.gitMinimal}/bin/git -C "$TMPDIR/repo" init -q
    ${pkgs.gitMinimal}/bin/git -C "$TMPDIR/repo" add flake.nix
    ${pkgs.gitMinimal}/bin/git -C "$TMPDIR/repo" -c user.name=Fixture \
      -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm fixture
    export PATH="$TMPDIR/bin:$PATH"
    # doctor git is read-only and reports classifications only. The identity it
    # judges is a placed private key: readable by this account, by nobody else,
    # and reviewed by the signer set the CLI was built with. No agent is
    # consulted, so none is started.
    (
      export HOME="$TMPDIR/git-doctor-home"
      export XDG_CONFIG_HOME="$HOME/.config"
      export GH_CONFIG_DIR="$XDG_CONFIG_HOME/gh"
      export GIT_CONFIG_GLOBAL="$XDG_CONFIG_HOME/git/config"
      export GIT_CONFIG_NOSYSTEM=1
      unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN SSH_AUTH_SOCK GIT_SSH GIT_SSH_COMMAND
      mkdir -p "$XDG_CONFIG_HOME/git" "$GH_CONFIG_DIR" "$TMPDIR/git-doctor-repo" "$TMPDIR/placed"

      git_doctor=${pkgs.gitMinimal}/bin/git
      doctor_git() { ${signerAtyrode}/bin/atyrode doctor git "$@"; }
      install -m 0600 ${fixtureSigner}/signing-key "$TMPDIR/placed/signing-key"
      install -m 0600 ${fixtureSigner}/auth-key "$TMPDIR/placed/auth-key"
      managed_ssh="ssh -i $TMPDIR/placed/auth-key -o IdentitiesOnly=yes"
      "$git_doctor" config --global core.sshCommand "$managed_ssh"
      cp ${fixtureSigner}/allowed-signers "$XDG_CONFIG_HOME/git/allowed_signers"
      chmod 0644 "$XDG_CONFIG_HOME/git/allowed_signers"

      "$git_doctor" config --global user.signingKey "$TMPDIR/placed/signing-key"
      "$git_doctor" config --global gpg.format ssh
      "$git_doctor" config --global gpg.ssh.allowedSignersFile "$XDG_CONFIG_HOME/git/allowed_signers"
      "$git_doctor" config --global --add credential.https://github.com.helper ""
      "$git_doctor" config --global --add credential.https://github.com.helper \
        "${pkgs.gh}/bin/gh auth git-credential"
      "$git_doctor" config --global 'url.git@github.com:.pushInsteadOf' https://github.com/
      "$git_doctor" -C "$TMPDIR/git-doctor-repo" init -q
      "$git_doctor" -C "$TMPDIR/git-doctor-repo" remote add origin \
        https://github.com/atyrode/fixture.git

      cd "$TMPDIR/git-doctor-repo"
      # A signing key without an author is #590's shape: nothing can commit, so
      # the report must fail on that alone before anything else is judged.
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-no-author.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.ok | not)
        and (.checks[] | select(.id == "author-identity") | .status == "failed" and .code == "author-unresolved")
        and (.checks[] | select(.id == "author-identity") | .actual == {name:false,email:false})
      ' "$TMPDIR/git-doctor-no-author.json" >/dev/null
      "$git_doctor" config --global user.name "Fixture Operator"
      "$git_doctor" config --global user.email fixture@example.invalid

      git_result="$(doctor_git --json)"
      jq -e '
        .schemaVersion == 1
        and .command == "doctor git"
        and .ok
        and .mutationBoundary == "read-only probes"
        and (.checks[] | select(.id == "author-identity") | .status == "ok")
        and (.checks[] | select(.id == "signing-key") | .actual.privateKey and .actual.permissionsPrivate)
        and (.checks[] | select(.id == "allowed-signers") | .actual.signingKeyAuthorized)
        and (.checks[] | select(.id == "remote-protocol") | .actual.httpsFetchUrls) == 1
        and (.checks[] | select(.id == "remote-protocol") | .actual.sshPushUrls) == 1
        and (.checks[] | select(.id == "gh-credential-helper") | .status) == "ok"
        and (.checks[] | select(.id == "gh-auth-storage") | .status) == "not-applicable"
      ' <<<"$git_result" >/dev/null
      # The report classifies; it never carries the key.
      grep -qF 'PRIVATE KEY' <<<"$git_result" && false

      export AUTH_PUBLIC="$(cat ${fixtureSigner}/auth-key.pub)"
      export SIGNING_PUBLIC="$(cat ${fixtureSigner}/signing-key.pub)"
      export ATYRODE_GH=${githubProbe}
      export ATYRODE_GH_CASE=registered
      export GH_PROBE_LOG="$TMPDIR/git-gh.log"
      auth_probe() {
        local expected_exit="$1" actual_exit
        shift
        set +e
        doctor_git "$@" --json > "$TMPDIR/git-auth.json" 2> "$TMPDIR/git-auth.err"
        actual_exit="$?"
        set -e
        test "$actual_exit" = "$expected_exit"
        grep -qF 'PRIVATE KEY' "$TMPDIR/git-auth.json" "$TMPDIR/git-auth.err" && false
        return 0
      }

      auth_probe 0
      test ! -e "$GH_PROBE_LOG"
      jq -e '.checks[] | select(.id == "authentication-registration") |
        .code == "offline" and .actual.registeredForAuthentication == null' \
        "$TMPDIR/git-auth.json" >/dev/null

      auth_probe 0 --online
      jq -e '.checks[] | select(.id == "authentication-registration") |
        .status == "ok" and .actual.registeredForAuthentication' "$TMPDIR/git-auth.json" >/dev/null

      ATYRODE_GH_CASE=signing-only auth_probe 69 --online
      jq -e '(.checks[] | select(.id == "signing-key") | .status == "ok")
        and (.checks[] | select(.id == "authentication-registration") |
          .code == "authentication-key-signing-only" and .actual.registeredAsSigningOnly
          and .actual.signingKeyRegisteredForAuthentication)' "$TMPDIR/git-auth.json" >/dev/null
      ATYRODE_GH_CASE=unregistered auth_probe 69 --online
      jq -e '.checks[] | select(.id == "authentication-registration") |
        .code == "authentication-key-unregistered" and .actual.checked' "$TMPDIR/git-auth.json" >/dev/null

      for response in denied malformed invalid-key; do
        ATYRODE_GH_CASE="$response" auth_probe 0 --online
        jq -e '.checks[] | select(.id == "authentication-registration") |
          .status == "warning" and .code == "registration-unverified"
          and (.actual.checked | not) and .actual.registeredForAuthentication == null' \
          "$TMPDIR/git-auth.json" >/dev/null
      done

      "$git_doctor" config --global --unset core.sshCommand
      auth_probe 69
      jq -e '(.checks[] | select(.id == "signing-key") | .status == "ok")
        and (.checks[] | select(.id == "authentication-key") |
          .code == "authentication-key-unselected")' "$TMPDIR/git-auth.json" >/dev/null
      "$git_doctor" config --global core.sshCommand "$managed_ssh"

      { printf '#!${pkgs.runtimeShell}\n'; printf 'touch "%s"\n' "$TMPDIR/ssh-executed"; } > "$TMPDIR/custom-ssh"
      chmod +x "$TMPDIR/custom-ssh"
      rm "$GH_PROBE_LOG"
      GIT_SSH_COMMAND="$TMPDIR/custom-ssh" auth_probe 0 --online
      jq -e '.checks[] | select(.id == "authentication-key") |
        .code == "ssh-command-unexamined"' "$TMPDIR/git-auth.json" >/dev/null
      test ! -e "$TMPDIR/ssh-executed"
      test ! -e "$GH_PROBE_LOG"
      "$git_doctor" config --local core.sshCommand "$managed_ssh"$'\n'"$TMPDIR/custom-ssh"
      auth_probe 0 --online
      jq -e '.checks[] | select(.id == "authentication-key") |
        .code == "ssh-command-unexamined"' "$TMPDIR/git-auth.json" >/dev/null
      test ! -e "$TMPDIR/ssh-executed"
      test ! -e "$GH_PROBE_LOG"
      "$git_doctor" config --local --unset core.sshCommand

      "$git_doctor" remote set-url origin git@gitlab.com:fixture/project.git
      auth_probe 0 --online
      test ! -e "$GH_PROBE_LOG"
      "$git_doctor" remote set-url origin https://github.com/atyrode/fixture.git
      unset ATYRODE_GH ATYRODE_GH_CASE

      "$git_doctor" config --global --unset-all 'url.git@github.com:.pushInsteadOf'
      "$git_doctor" config --global --unset-all credential.https://github.com.helper
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-https.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "remote-protocol") | .status) == "warning"
        and (.checks[] | select(.id == "gh-credential-helper") | .status) == "failed"
      ' "$TMPDIR/git-doctor-https.json" >/dev/null
      "$git_doctor" config --global --add credential.https://github.com.helper ""
      "$git_doctor" config --global --add credential.https://github.com.helper \
        "${pkgs.gh}/bin/gh auth git-credential"
      "$git_doctor" config --global 'url.git@github.com:.pushInsteadOf' https://github.com/

      "$git_doctor" config --global credential.helper store
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-store.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "credential-helper-plaintext") | .status) == "failed"
      ' "$TMPDIR/git-doctor-store.json" >/dev/null
      "$git_doctor" config --global --unset-all credential.helper

      printf 'https://fixture:placeholder@github.com\n' > "$HOME/.git-credentials"
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-credential-file.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "credential-file-plaintext") | .status) == "failed"
      ' "$TMPDIR/git-doctor-credential-file.json" >/dev/null
      rm "$HOME/.git-credentials"

      # Drift from the managed signer set is one failure; a managed set that
      # does not name this machine's key is another, with the review as remedy.
      printf '# drift\n' >> "$XDG_CONFIG_HOME/git/allowed_signers"
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-signers.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "allowed-signers") | .code) == "allowed-signers-drift"
      ' "$TMPDIR/git-doctor-signers.json" >/dev/null
      cp ${../../modules/home/git/allowed-signers} "$XDG_CONFIG_HOME/git/allowed_signers"
      set +e
      atyrode doctor git --json > "$TMPDIR/git-doctor-unreviewed.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "allowed-signers") | .code) == "signing-key-unreviewed"
        and (.checks[] | select(.id == "allowed-signers") | .remediation | contains("reviewed commit"))
      ' "$TMPDIR/git-doctor-unreviewed.json" >/dev/null
      cp ${fixtureSigner}/allowed-signers "$XDG_CONFIG_HOME/git/allowed_signers"

      # A private key another account can read is not private.
      chmod 0644 "$TMPDIR/placed/signing-key"
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-key-mode.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "signing-key") | .actual.permissionsPrivate) == false
      ' "$TMPDIR/git-doctor-key-mode.json" >/dev/null
      chmod 0600 "$TMPDIR/placed/signing-key"

      # A public key at user.signingKey was the vault-era shape; it is not a
      # private key and cannot sign, so it is refused rather than passed.
      "$git_doctor" config --global user.signingKey "${fixtureSigner}/signing-key.pub"
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-public.json"
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 69
      jq -e '
        (.checks[] | select(.id == "signing-key") | .code) == "signing-key-invalid"
        and (.checks[] | select(.id == "signing-key") | .actual.privateKey) == false
      ' "$TMPDIR/git-doctor-public.json" >/dev/null

      # No key at all is a portable profile, which signs nothing and is not
      # broken for it; the signer set is still judged on its own.
      "$git_doctor" config --global --unset user.signingKey
      unconfigured="$(doctor_git --json)"
      jq -e '
        .ok
        and (.checks[] | select(.id == "signing-key") | .status) == "not-applicable"
        and (.checks[] | select(.id == "allowed-signers") | .status) == "ok"
      ' <<<"$unconfigured" >/dev/null
      "$git_doctor" config --global user.signingKey "$TMPDIR/placed/signing-key"

      mkdir -p "$TMPDIR/git-doctor-bin"
    cat > "$TMPDIR/git-doctor-bin/gh" <<'EOF'
    #!${pkgs.runtimeShell}
    printf 'called\n' >> "$TMPDIR/gh-status-called"
    printf '%s\n' '{"hosts":{"github.com":[{"tokenSource":"keyring"}]}}'
    EOF
      chmod +x "$TMPDIR/git-doctor-bin/gh"
      export PATH="$TMPDIR/git-doctor-bin:$PATH"
      printf '%s\n' 'github.com:' '    users:' '        atyrode:' \
        > "$GH_CONFIG_DIR/hosts.yml"
      doctor_git --json | jq -e '.checks[] | select(.id == "gh-auth-storage") |
        .status == "warning" and .code == "gh-storage-unverified"' >/dev/null
      test ! -e "$TMPDIR/gh-status-called"
      keyring_result="$(doctor_git --json --online)"
      jq -e '
        .ok
        and (.checks[] | select(.id == "gh-auth-storage") | .status) == "ok"
        and (.checks[] | select(.id == "gh-auth-storage") | .actual.keyringAccountCount) == 1
      ' <<<"$keyring_result" >/dev/null

    cat > "$GH_CONFIG_DIR/hosts.yml" <<'EOF'
    github.com:
        oauth_token: fixture-token-must-not-appear
    EOF
      chmod 0600 "$GH_CONFIG_DIR/hosts.yml"
      set +e
      doctor_git --json > "$TMPDIR/git-doctor-gh-plaintext.json"
      git_doctor_status="$?"
      set -e
      if [ "$(uname -s)" = Darwin ]; then
        # A keyring exists here, so a plaintext token is a real failure.
        test "$git_doctor_status" = 69
        jq -e '
          (.checks[] | select(.id == "gh-auth-storage") | .status) == "failed"
          and (.checks[] | select(.id == "gh-auth-storage") | .code) == "gh-plaintext-token"
          and (.checks[] | select(.id == "gh-auth-storage") | .actual.plaintextTokenFile)
        ' "$TMPDIR/git-doctor-gh-plaintext.json" >/dev/null
      else
        # Headless Linux has no keyring: the plaintext file is an accepted
        # limitation, reported as a warning that names the file and the remedy.
        test "$git_doctor_status" = 0
        jq -e --arg file "$GH_CONFIG_DIR/hosts.yml" '
          .ok
          and (.checks[] | select(.id == "gh-auth-storage") | .status) == "warning"
          and (.checks[] | select(.id == "gh-auth-storage") | .code) == "gh-plaintext-token-accepted"
          and (.checks[] | select(.id == "gh-auth-storage") | .actual.plaintextTokenFile)
          and (.checks[] | select(.id == "gh-auth-storage") | .summary | contains($file) and contains("mode 600"))
          and (.checks[] | select(.id == "gh-auth-storage") | .remediation | contains("narrowly scoped and expiring"))
        ' "$TMPDIR/git-doctor-gh-plaintext.json" >/dev/null
        # A file other users can read is not the accepted limitation.
        chmod 0644 "$GH_CONFIG_DIR/hosts.yml"
        set +e
        doctor_git --json > "$TMPDIR/git-doctor-gh-badmode.json"
        git_doctor_status="$?"
        set -e
        test "$git_doctor_status" = 69
        jq -e '
          (.checks[] | select(.id == "gh-auth-storage") | .status) == "failed"
          and (.checks[] | select(.id == "gh-auth-storage") | .summary | contains("mode 644"))
        ' "$TMPDIR/git-doctor-gh-badmode.json" >/dev/null
        grep -qF fixture-token-must-not-appear "$TMPDIR/git-doctor-gh-badmode.json" && false
      fi
      grep -qF fixture-token-must-not-appear "$TMPDIR/git-doctor-gh-plaintext.json" && false
      rm "$GH_CONFIG_DIR/hosts.yml"

      set +e
      doctor_git --unknown >/dev/null 2>&1
      git_doctor_status="$?"
      set -e
      test "$git_doctor_status" = 64
    )

    # The vault verbs are gone with the ceremony they served (ADR 0008 step 6):
    # every secret is a clan var, and a Bitwarden session is nothing atyrode
    # asks for or knows how to open.
    for retired in 'vault status' 'vault login' 'vault get x' 'provision git'; do
      set +e
      # shellcheck disable=SC2086
      atyrode $retired >/dev/null 2>"$TMPDIR/retired.err"
      retired_status="$?"
      set -e
      test "$retired_status" = 64 || { echo "atyrode $retired must be refused as unknown (exit $retired_status)" >&2; exit 1; }
    done
    # --- fleet plan/apply: deploying a machine the operator is not sitting at -
    # The fixture host is a clan machine of this repository, so the whole
    # ceremony is this flake plus clan; no second repository, no vault, no
    # identity fetched at deploy time.
    fleet_test_env=(
      env
      ATYRODE_CLAN="$TMPDIR/bin/fleet-clan"
      ATYRODE_NIX="$TMPDIR/bin/fleet-nix"
      ATYRODE_SSH="$TMPDIR/bin/fleet-ssh"
      ATYRODE_GIT=${pkgs.gitMinimal}/bin/git
      ATYRODE_HOST=development-x86_64-linux
    )

    # A host clan cannot deploy is refused as a usage error, and the refusal
    # names the command that does converge it.
    set +e
    "''${fleet_test_env[@]}" atyrode fleet plan development-x86_64-linux \
      >"$TMPDIR/fleet-portable.out" 2>"$TMPDIR/fleet-portable.err"
    fleet_status="$?"
    set -e
    test "$fleet_status" = 64
    grep -qF 'atyrode apply' "$TMPDIR/fleet-portable.err"

    # WSL is local-only even with a valid deployment checkout.
    for action in plan apply; do
      set +e
      "''${fleet_test_env[@]}" atyrode fleet "$action" wsl --repo "$TMPDIR/repo" \
        >"$TMPDIR/fleet-wsl.out" 2>"$TMPDIR/fleet-wsl.err"
      fleet_status="$?"
      set -e
      test "$fleet_status" = 64
      grep -qF 'run atyrode apply wsl from a local WSL terminal' "$TMPDIR/fleet-wsl.err"
      test ! -e "$TMPDIR/fleet-nix-args"
      test ! -e "$TMPDIR/fleet-ssh-args"
      test ! -e "$TMPDIR/clan-args"
    done

    # A conventional checkout is not consent to select a deployment source.
    if "''${fleet_test_env[@]}" atyrode fleet plan fixture-nixos --json \
      >"$TMPDIR/fleet-implicit.out" 2>"$TMPDIR/fleet-implicit.err"; then
      echo 'fleet plan implicitly selected a checkout' >&2
      exit 1
    fi
    test ! -e "$TMPDIR/fleet-ssh-args"
    test ! -e "$TMPDIR/clan-args"

    fleet_plan="$("''${fleet_test_env[@]}" atyrode fleet plan fixture-nixos \
      --repo "$TMPDIR/repo" --json 2>"$TMPDIR/fleet-plan.err")"
    jq -e --arg repo "$TMPDIR/repo" \
      --arg revision "$(${pkgs.gitMinimal}/bin/git -C "$TMPDIR/repo" rev-parse HEAD)" \
      '.ok and .action == "plan" and .host == "fixture-nixos"
      and .repository == $repo and .resolvedRevision == $revision and .dirty == false
      and .targetHost == "alex@target.example" and .hostKeyCheck == "strict"
      and .buildHost == "localhost"
      and .drvPath == "/nix/store/test-fixture-nixos-system.drv"
      and .mutationBoundary == "read-only until fleet apply"' <<<"$fleet_plan" >/dev/null
    grep -qF 'vars check fixture-nixos' "$TMPDIR/clan-args"
    grep -qF 'BatchMode=yes -o StrictHostKeyChecking=yes' "$TMPDIR/fleet-ssh-args"
    grep -qF 'alex@target.example true' "$TMPDIR/fleet-ssh-args"
    # A plan activates nothing, whatever else it reports.
    test ! -e "$TMPDIR/fleet-order"
    printf '# changed\n' >> "$TMPDIR/repo/flake.nix"
    "''${fleet_test_env[@]}" atyrode fleet plan fixture-nixos --repo "$TMPDIR/repo" --json \
      2>"$TMPDIR/fleet-dirty.err" | jq -e '.dirty' >/dev/null

    # Vars that are not generated stop the deployment before it touches the
    # machine, and the remedy names the command that generates them.
    set +e
    "''${fleet_test_env[@]}" ATYRODE_TEST_VARS_INCOMPLETE=1 \
      atyrode fleet apply fixture-nixos --repo "$TMPDIR/repo" --yes --json \
      >"$TMPDIR/fleet-vars.out" 2>"$TMPDIR/fleet-vars.err"
    fleet_status="$?"
    set -e
    test "$fleet_status" = 70
    grep -qF 'clan vars generate fixture-nixos' "$TMPDIR/fleet-vars.err"
    test ! -e "$TMPDIR/fleet-order"

    # An unreachable machine is a preflight failure, not a half-finished
    # deployment.
    set +e
    "''${fleet_test_env[@]}" ATYRODE_TEST_SSH_UNREACHABLE=1 \
      atyrode fleet apply fixture-nixos --repo "$TMPDIR/repo" --yes --json \
      >"$TMPDIR/fleet-unreachable.out" 2>"$TMPDIR/fleet-unreachable.err"
    fleet_status="$?"
    set -e
    test "$fleet_status" = 69
    test ! -e "$TMPDIR/fleet-order"

    fleet_apply="$("''${fleet_test_env[@]}" \
      atyrode fleet apply fixture-nixos --repo "$TMPDIR/repo" --yes --json \
      2>"$TMPDIR/fleet-apply.err")"
    jq -e '.ok and .action == "apply" and .host == "fixture-nixos"
      and .targetHost == "alex@target.example" and .verified' <<<"$fleet_apply" >/dev/null
    grep -qF "vars upload fixture-nixos --flake $TMPDIR/repo" "$TMPDIR/clan-args"
    grep -qF "copy --to ssh-ng://alex@target.example --no-check-sigs $ATYRODE_TEST_CANDIDATE" \
      "$TMPDIR/fleet-nix-args"
    grep -qF 'atyrode doctor host --json' "$TMPDIR/fleet-ssh-args"
    test "$(cat "$TMPDIR/fleet-order")" = "$(printf 'build\ncopy\npreview\nupload\nactivate')"

    # --yes skips confirmation, never a missing or unsafe target report.
    for remote_state in blocked unknown legacy; do
      : > "$TMPDIR/fleet-order"
      legacy=0
      [[ "$remote_state" != legacy ]] || legacy=1
      if "''${fleet_test_env[@]}" ATYRODE_TEST_REMOTE_DISRUPTION="$remote_state" \
        ATYRODE_TEST_REMOTE_LEGACY="$legacy" atyrode fleet apply fixture-nixos \
        --repo "$TMPDIR/repo" --yes --json >/dev/null 2>"$TMPDIR/fleet-refused.err"; then
        echo "fleet activated a $remote_state report" >&2
        exit 1
      fi
      test "$(cat "$TMPDIR/fleet-order")" = "$(printf 'build\ncopy\npreview')"
    done

    # A machine that activated but answers as somebody else is a failure: the
    # deployment ran through activation and the wrong closure is live, so the
    # order shows the activation happened and the exit is the software failure
    # rather than a preflight refusal.
    : > "$TMPDIR/fleet-order"
    set +e
    "''${fleet_test_env[@]}" ATYRODE_TEST_REPORTED_HOST=someone-else \
      atyrode fleet apply fixture-nixos --repo "$TMPDIR/repo" --yes --json \
      >"$TMPDIR/fleet-mismatch.out" 2>"$TMPDIR/fleet-mismatch.err"
    fleet_status="$?"
    set -e
    test "$fleet_status" = 70
    test "$(cat "$TMPDIR/fleet-order")" = "$(printf 'build\ncopy\npreview\nupload\nactivate')"

    cat > "$TMPDIR/bin/auth-systemctl" <<'EOF'
    #!${pkgs.runtimeShell}
    case "$*" in
      '--user cat atyrode-omp-auth-brokers.service') exit 0 ;;
      '--user show -P ActiveState atyrode-omp-auth-brokers.service') printf 'active\n' ;;
      '--user restart '*) touch "$TMPDIR/auth-broker-restarted" ;;
      *) exit 64 ;;
    esac
    EOF
    cat > "$TMPDIR/bin/auth-curl" <<'EOF'
    #!${pkgs.runtimeShell}
    set -eu
    printf '%s\n' "$*" > "$TMPDIR/auth-curl-args"
    cfg="" payload="" output="" url=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --config) shift; cfg="$1" ;;
        --data-binary) shift; payload="''${1#@}" ;;
        -o) shift; output="$1" ;;
        http://*) url="$1" ;;
      esac
      shift
    done
    grep -Fx 'header = "Authorization: Bearer BROKER-TOKEN-TEST"' "$cfg" >/dev/null
    test "$url" = 'http://127.0.0.1:46171/v1/credential'
    jq -e '.provider == "deepseek"
      and .credential.type == "api_key"
      and .credential.key == "sk-deepseek-test"' "$payload" >/dev/null
    printf '{"entries":[{"provider":"deepseek","credential":{"type":"api_key","key":"redacted-in-test-response"}}]}\n' > "$output"
    EOF
    chmod +x "$TMPDIR/bin/auth-systemctl" "$TMPDIR/bin/auth-curl"

    # --- shared OMP auth broker: placed token, status, API keys --------------
    # The bearer token is a shared clan var sops-nix places and Home Manager
    # links to ~/.omp/auth-broker.token; atyrode reads the link and never
    # writes, restarts, or prints anything. Which side of the broker a host is
    # on comes from fleet/auth-broker.json: dev-01 serves, every other clan
    # machine tunnels, a portable profile has no side at all.
    client_home="$TMPDIR/auth-client"
    mkdir -p "$client_home/.omp"
    auth_client_env=(env HOME="$client_home" ATYRODE_SYSTEMCTL="$TMPDIR/bin/auth-systemctl")
    for retired in publish setup; do
      if "''${auth_client_env[@]}" atyrode auth broker "$retired" >/dev/null 2>&1; then
        echo "auth broker $retired must be gone: the token is a clan var, not a vault item" >&2
        exit 1
      fi
    done

    # Before the var is placed the link dangles: status says so without
    # inventing anything, on both sides of the broker.
    ln -s /run/secrets/vars/omp-auth-broker/token "$client_home/.omp/auth-broker.token"
    auth_status="$("''${auth_client_env[@]}" ATYRODE_HOST=wsl atyrode auth broker status --json)"
    jq -e --arg tokenPath "$client_home/.omp/auth-broker.token" '
      .mode == "tunnel" and .host == "dev-01" and .configured == false
      and .tokenPath == $tokenPath and .service == "active"' <<<"$auth_status" >/dev/null
    auth_status="$("''${auth_client_env[@]}" ATYRODE_HOST=dev-01 atyrode auth broker status --json)"
    jq -e '.mode == "serve" and .host == "dev-01" and .configured == false' <<<"$auth_status" >/dev/null
    auth_status="$("''${auth_client_env[@]}" ATYRODE_HOST=development-x86_64-linux atyrode auth broker status --json)"
    jq -e '.mode == "none" and .host == "dev-01"' <<<"$auth_status" >/dev/null

    # add-api-key needs the token to authenticate the upload; without it the
    # failure names the generate step rather than a vault or a setup verb.
    set +e
    printf 'sk-deepseek-test\n' |
      "''${auth_client_env[@]}" ATYRODE_HOST=wsl ATYRODE_FETCH="$TMPDIR/bin/auth-curl" \
        atyrode auth broker add-api-key deepseek \
        > "$TMPDIR/auth-add-key-unplaced.out" 2> "$TMPDIR/auth-add-key-unplaced.err"
    add_key_status="$?"
    set -e
    test "$add_key_status" = 66
    grep -qF 'clan vars generate wsl' "$TMPDIR/auth-add-key-unplaced.err"
    test ! -e "$TMPDIR/auth-curl-args"

    # The placed token: status reports it without printing it, in either
    # output shape, and the upload carries it only inside the 0600 curl
    # config, never in argv or stderr.
    rm "$client_home/.omp/auth-broker.token"
    printf 'BROKER-TOKEN-TEST' > "$client_home/.omp/auth-broker.token"
    chmod 600 "$client_home/.omp/auth-broker.token"
    auth_status="$("''${auth_client_env[@]}" ATYRODE_HOST=wsl atyrode auth broker status --json)"
    jq -e '.mode == "tunnel" and .configured == true' <<<"$auth_status" >/dev/null
    grep -qF 'BROKER-TOKEN-TEST' <<<"$auth_status" && false
    "''${auth_client_env[@]}" ATYRODE_HOST=wsl atyrode auth broker status > "$TMPDIR/auth-status.out"
    grep -qF 'BROKER-TOKEN-TEST' "$TMPDIR/auth-status.out" && false

    printf 'sk-deepseek-test\n' |
      "''${auth_client_env[@]}" ATYRODE_HOST=wsl ATYRODE_FETCH="$TMPDIR/bin/auth-curl" \
        atyrode auth broker add-api-key deepseek \
        > "$TMPDIR/auth-add-key.out" 2> "$TMPDIR/auth-add-key.err"
    test ! -s "$TMPDIR/auth-add-key.out"
    grep -qF 'sk-deepseek-test' "$TMPDIR/auth-curl-args" && false
    grep -qF 'BROKER-TOKEN-TEST' "$TMPDIR/auth-curl-args" && false
    grep -qF 'sk-deepseek-test' "$TMPDIR/auth-add-key.err" && false
    grep -qF 'BROKER-TOKEN-TEST' "$TMPDIR/auth-add-key.err" && false
    test ! -e "$TMPDIR/auth-broker-restarted"

    # --- fleet register-secrets: Fleet's enroll secrets follow the checkout ---
    # A fake Fleet that answers indented JSON as the real one does, a clan that
    # hands out fixed 64-hex secrets, and a ci-hosts.nix of two hosts. The
    # command runs under a pseudo-terminal, as in the operator's own shell.
    shared_secret="$(printf 'a%.0s' {1..64})"
    ci1_secret="$(printf 'b%.0s' {1..64})"
    ci2_secret="$(printf 'c%.0s' {1..64})"
    retired_secret="$(printf 'd%.0s' {1..64})"
    mkdir -p "$TMPDIR/repo/vars/shared/fleet-osquery/enroll-secret/machines/dev-01" "$TMPDIR/fleet-api"
    printf 'FLEET-ADMIN-TOKEN\n' > "$TMPDIR/fleet-token"
    chmod 600 "$TMPDIR/fleet-token"
    cat > "$TMPDIR/bin/register-clan" <<EOF
    #!${pkgs.runtimeShell}
    printf '%s\n' "\$*" >> "$TMPDIR/register-clan-args"
    case "\$3 \$4" in
      "dev-01 fleet-osquery/enroll-secret") echo $shared_secret ;;
      "ci-01 fleet-osquery-ci-01/enroll-secret") echo $ci1_secret ;;
      "ci-02 fleet-osquery-ci-02/enroll-secret") [[ -z "\''${REGISTER_CI2_MISSING:-}" ]] || exit 1; echo $ci2_secret ;;
      *) exit 64 ;;
    esac
    EOF
    cat > "$TMPDIR/bin/register-nix" <<'EOF'
    #!${pkgs.runtimeShell}
    [[ "$*" == "eval --json --file $REGISTER_REPO/fleet/ci-hosts.nix" ]] || exit 64
    printf '["ci-01","ci-02"]\n'
    EOF
    # Records every argv; answers GET with the stored list, POST with the
    # status in REGISTER_POST_STATUS and a body that echoes a secret.
    cat > "$TMPDIR/bin/register-curl" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/register-curl-args"
    out="" format="" data="" post=0 config=""
    while [[ $# -gt 1 ]]; do
      case "$1" in
        --config) config="$2"; shift ;;
        -o) out="$2"; shift ;;
        -w) format="$2"; shift ;;
        -X) post=1; shift ;;
        --data-binary) data="''${2#@}"; shift ;;
      esac
      shift
    done
    url="$1"
    grep -qxF 'header = "Authorization: Bearer FLEET-ADMIN-TOKEN"' "$config" || exit 22
    # The token's file is the operator's alone, whatever his umask.
    [[ "$(stat -c %a "$config")" == 600 ]] || exit 23
    if [[ "$post" == 0 ]]; then
      jq . "$TMPDIR/fleet-api/list.json" > "$out"
      exit 0
    fi
    status="''${REGISTER_POST_STATUS:-200}"
    case "$url" in
      *'?dry_run=true') printf 'validate\n' >> "$TMPDIR/register-order" ;;
      *) printf 'write\n' >> "$TMPDIR/register-order"
         [[ "$status" != 200 ]] || cp "$data" "$TMPDIR/fleet-api/list.json" ;;
    esac
    printf '{"errors":[{"reason":"%s"}]}' "$(jq -r '.spec.secrets[0].secret' "$data")" > "$out"
    printf '%s' "$status"
    EOF
    # A pseudo-terminal on both Linux and Darwin (util-linux's script is Linux-only).
    cat > "$TMPDIR/bin/in-terminal" <<'EOF'
    #!${pkgs.python3}/bin/python3
    import os, pty, sys
    sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))
    EOF
    chmod +x "$TMPDIR/bin/register-clan" "$TMPDIR/bin/register-nix" "$TMPDIR/bin/register-curl" \
      "$TMPDIR/bin/in-terminal"
    register_env=(
      env
      ATYRODE_CLAN="$TMPDIR/bin/register-clan"
      ATYRODE_NIX="$TMPDIR/bin/register-nix"
      ATYRODE_FETCH="$TMPDIR/bin/register-curl"
      ATYRODE_GIT=${pkgs.gitMinimal}/bin/git
      REGISTER_REPO="$TMPDIR/repo"
    )
    register() { # log [env...] -- under a terminal
      local log="$1"
      shift
      "$TMPDIR/bin/in-terminal" "''${register_env[@]}" "$@" atyrode fleet register-secrets \
        --repo "$TMPDIR/repo" --token-file "$TMPDIR/fleet-token" </dev/null > "$TMPDIR/$log" 2>&1
    }
    fleet_list() { jq -c '[.spec.secrets[].secret[0:1]] | sort' "$TMPDIR/fleet-api/list.json"; }
    jq -n --arg s "$shared_secret" --arg r "$retired_secret" \
      '{spec: {secrets: [{secret: $s, created_at: "2026-12-01T04:09:00Z"}, {secret: $r}]}}' \
      > "$TMPDIR/fleet-api/list.json"

    # Not a terminal, or launched by an agent: refused before any secret is read.
    set +e
    "''${register_env[@]}" atyrode fleet register-secrets --repo "$TMPDIR/repo" \
      --token-file "$TMPDIR/fleet-token" </dev/null >"$TMPDIR/register-pipe.out" 2>&1
    register_status="$?"
    register register-agent.out OMPCODE=1
    agent_status="$?"
    set -e
    test "$register_status" = 64
    grep -qF "runs only in the operator's own terminal" "$TMPDIR/register-pipe.out"
    test "$agent_status" = 64
    grep -qF 'refuses to run from an agent (OMPCODE is set)' "$TMPDIR/register-agent.out"
    test ! -e "$TMPDIR/register-clan-args"
    test ! -e "$TMPDIR/register-curl-args"

    # Validation then write; the retired value stays, the shared one is not
    # duplicated, and both CI hosts are added.
    register register-first.out
    test "$(fleet_list)" = '["a","b","c","d"]'
    test "$(cat "$TMPDIR/register-order")" = "$(printf 'validate\nwrite')"
    grep -qF 'fleet-osquery: ok (already registered)' "$TMPDIR/register-first.out"
    grep -qF 'fleet-osquery-ci-01: ok' "$TMPDIR/register-first.out"
    grep -qF 'fleet-osquery-ci-02: ok' "$TMPDIR/register-first.out"

    # A second run finds everything registered and sends nothing.
    : > "$TMPDIR/register-order"
    register register-again.out
    test ! -s "$TMPDIR/register-order"
    test "$(fleet_list)" = '["a","b","c","d"]'

    # Fleet refusing the validation pass: nothing is written, the answer's
    # body is not shown, and the exit names the service as unavailable.
    jq -n --arg s "$shared_secret" '{spec: {secrets: [{secret: $s}]}}' > "$TMPDIR/fleet-api/list.json"
    : > "$TMPDIR/register-order"
    set +e
    register register-refused.out REGISTER_POST_STATUS=422
    register_status="$?"
    set -e
    test "$register_status" = 69
    test "$(cat "$TMPDIR/register-order")" = validate
    test "$(fleet_list)" = '["a"]'
    grep -qF 'Fleet answered HTTP 422' "$TMPDIR/register-refused.out"

    # An unreadable CI secret fails that host alone; the others are still added.
    : > "$TMPDIR/register-order"
    set +e
    register register-missing.out REGISTER_CI2_MISSING=1
    register_status="$?"
    set -e
    test "$register_status" = 70
    test "$(fleet_list)" = '["a","b"]'
    grep -qF 'fleet-osquery-ci-02: fail (clan vars get ci-02 fleet-osquery-ci-02/enroll-secret' \
      "$TMPDIR/register-missing.out"

    # An empty list on the server is never overwritten.
    jq -n '{spec: {secrets: []}}' > "$TMPDIR/fleet-api/list.json"
    : > "$TMPDIR/register-order"
    set +e
    register register-empty.out
    register_status="$?"
    set -e
    test "$register_status" = 69
    test ! -s "$TMPDIR/register-order"

    # Neither the token nor any secret reached an argument or the terminal.
    for leaked in FLEET-ADMIN-TOKEN "$shared_secret" "$ci1_secret" "$ci2_secret" "$retired_secret"; do
      if grep -qF "$leaked" "$TMPDIR"/register-*.out "$TMPDIR/register-curl-args" "$TMPDIR/register-clan-args"; then
        echo 'fleet register-secrets exposed a secret or the token' >&2
        exit 1
      fi
    done

    # --- fleet ci-release-token: the release-first signal token, hidden, on stdin only ---
    # A fake clan that records its argv and environment, scans every process's
    # argv and environment for the token while it runs, keeps only the hash of
    # what arrives on stdin, and says whether stdin was a terminal. The command
    # runs under a pseudo-terminal that types the token once the terminal's echo
    # is off, as an operator would.
    token_value="github_pat_$(printf 'A%.0s' {1..82})"
    mkdir -p "$TMPDIR/driver-secret"
    cp -a "$TMPDIR/repo" "$TMPDIR/other-repo"
    mkdir -p "$TMPDIR/repo/fleet" "$TMPDIR/repo/modules/nixos"
    printf '{ ci-01 = { mode = "off"; signalToken = true; }; }\n' > "$TMPDIR/repo/fleet/ci-release-first.nix"
    : > "$TMPDIR/repo/modules/nixos/myparcelle-ci-release-signal.nix"
    printf '%s' "$token_value" > "$TMPDIR/driver-secret/token"
    printf 'github_pat_short' > "$TMPDIR/driver-secret/short"
    cat > "$TMPDIR/bin/release-clan" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/release-clan-args"
    env > "$TMPDIR/release-clan-env"
    [[ -t 0 ]] && echo tty >> "$TMPDIR/release-clan-stdin" || echo pipe >> "$TMPDIR/release-clan-stdin"
    cat | sha256sum | cut -d' ' -f1 >> "$TMPDIR/release-clan-stdin"
    for f in /proc/[0-9]*/cmdline /proc/[0-9]*/environ; do
      ! grep -aqFf "$RELEASE_TOKEN_FILE" "$f" 2>/dev/null || echo "$f" >> "$TMPDIR/release-clan-leaks"
    done
    EOF
    cat > "$TMPDIR/bin/release-nix" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$*" >> "$TMPDIR/release-nix-args"
    [[ "$1 $2 $3" == "eval --json --file" && "$4" == "$REGISTER_REPO/fleet/ci-release-first.nix" ]] || exit 64
    if [[ -n "''${RELEASE_TWO_HOSTS:-}" ]]; then printf '["ci-01","ci-02"]\n'; else printf '["ci-01"]\n'; fi
    EOF
    # Type the contents of a file into the child's terminal only once echo is off.
    # A "-" instead forbids the prompt. Bound the whole exchange, including waitpid.
    cat > "$TMPDIR/bin/type-into-terminal" <<'EOF'
    #!${pkgs.python3}/bin/python3
    import errno, os, pty, select, signal, sys, termios
    typed, transcript, *command = sys.argv[1:]
    drop_staging = os.environ.pop("RELEASE_DROP_STAGING", None)
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(command[0], command)
    shown = b""
    sent = False
    status = None
    def timeout(*_):
        sys.exit(f"{transcript}: timed out waiting for the CLI")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(10)
    try:
        while True:
            if not sent and b"input is hidden" in shown:
                if typed == "-":
                    sys.exit(f"{transcript}: unexpected token prompt")
                if not termios.tcgetattr(fd)[3] & termios.ECHO:
                    if drop_staging:
                        os.rmdir(drop_staging)
                    os.write(fd, open(typed, "rb").read() + b"\n")
                    sent = True
            if not select.select([fd], [], [], 0.05)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError as error:
                if error.errno != errno.EIO:  # Linux PTY hangup
                    raise
                break
            if not chunk:
                break
            shown += chunk
        _, status = os.waitpid(pid, 0)
    finally:
        signal.alarm(0)
        if status is None:
            os.killpg(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        open(transcript, "wb").write(shown)
    if typed != "-" and not sent:
        sys.exit(f"{transcript}: no echo-off token prompt")
    sys.exit(os.waitstatus_to_exitcode(status))
    EOF
    chmod +x "$TMPDIR/bin/release-clan" "$TMPDIR/bin/release-nix" "$TMPDIR/bin/type-into-terminal"
    # A caller's exported name must not make the pasted value inheritable by
    # either the second staging probe or clan.
    release_env=(
      env
      entered=benign-caller-value
      ATYRODE_CLAN="$TMPDIR/bin/release-clan"
      ATYRODE_NIX="$TMPDIR/bin/release-nix"
      ATYRODE_GIT=${pkgs.gitMinimal}/bin/git
      REGISTER_REPO="$TMPDIR/repo"
      RELEASE_TOKEN_FILE="$TMPDIR/driver-secret/token"
    )
    release_cli=atyrode
    release_token() { # typed-file transcript [env...] -- under a terminal
      local typed="$1" log="$2"
      shift 2
      "$TMPDIR/bin/type-into-terminal" "$typed" "$TMPDIR/$log" "''${release_env[@]}" "$@" \
        "$release_cli" fleet ci-release-token --repo "$TMPDIR/repo"
    }

    # Not a terminal, launched by an agent (marker or ancestor), another checkout,
    # no clan: each refuses before anything is read or stored.
    set +e
    "''${release_env[@]}" atyrode fleet ci-release-token --repo "$TMPDIR/repo" \
      </dev/null >"$TMPDIR/release-pipe.out" 2>&1
    pipe_status="$?"
    release_token - release-agent.out OMPCODE=1
    agent_status="$?"
    "$TMPDIR/bin/type-into-terminal" - "$TMPDIR/release-other.out" "''${release_env[@]}" \
      atyrode fleet ci-release-token --repo "$TMPDIR/other-repo"
    other_status="$?"
    release_token - release-noclan.out ATYRODE_CLAN="$TMPDIR/bin/no-such-clan"
    noclan_status="$?"
    release_token - release-two.out RELEASE_TWO_HOSTS=1
    two_status="$?"
    set -e
    test "$pipe_status" = 64
    grep -qF "runs only in the operator's own terminal" "$TMPDIR/release-pipe.out"
    test "$agent_status" = 64
    grep -qF 'refuses to run from an agent (OMPCODE is set)' "$TMPDIR/release-agent.out"
    test "$other_status" = 65
    grep -qF 'does not declare the release-first signal token' "$TMPDIR/release-other.out"
    test "$noclan_status" = 69
    grep -qF 'clan is not on PATH' "$TMPDIR/release-noclan.out"
    test "$two_status" = 64
    grep -qF 'choose one with --host' "$TMPDIR/release-two.out"
    test ! -e "$TMPDIR/release-clan-args"

    staging_refusal() {
      local log="$2" status=0
      release_token "$@" || status="$?"
      test "$status" = 69
      grep -qF 'writable tmpfs at /dev/shm' "$TMPDIR/$log"
      test ! -e "$TMPDIR/release-clan-args"
    }

    if [[ "$(uname -s)" == Darwin ]]; then
      # The real CLI cannot stage on this platform, even with a valid checkout and clan.
      staging_refusal - release-darwin.out
    else
      # Only Linux exposes /proc/PID/comm and stat for the ancestor walk.
      cp "$(command -v bash)" "$TMPDIR/bin/omp"
      chmod +x "$TMPDIR/bin/omp"
      ancestor_status=0
      "$TMPDIR/bin/type-into-terminal" - "$TMPDIR/release-ancestor.out" "$TMPDIR/bin/omp" -c \
        "\"\$@\"; exit \$?" omp "''${release_env[@]}" atyrode fleet ci-release-token --repo "$TMPDIR/repo" \
        || ancestor_status="$?"
      test "$ancestor_status" = 64
      grep -qF 'refuses to run from an agent (agent process omp)' "$TMPDIR/release-ancestor.out"
      test ! -e "$TMPDIR/release-clan-args"

      short_refusal() {
        local log="$1" status=0
        release_token "$TMPDIR/driver-secret/short" "$log" || status="$?"
        test "$status" = 65
        grep -qF 'is not a fine-grained GitHub token' "$TMPDIR/$log"
        if grep -qF 'github_pat_short' "$TMPDIR/$log"; then
          echo 'fleet ci-release-token echoed an invalid paste' >&2
          exit 1
        fi
        test ! -e "$TMPDIR/release-clan-args"
      }

      (
        release_cli=${stagingCli}
        stage="$TMPDIR/release-stage"
        staging_refusal - release-missing.out
        mkdir -m 700 "$stage"
        for failure in disk create write remove; do
          staging_refusal - "release-$failure.out" STAGING_FAILURE="$failure"
        done

        # Remove the empty directory only once echo is off, before the paste.
        # Invalid input still fails validation first. Valid input requires a new
        # check: two probes before the prompt would send the token to clan.
        RELEASE_DROP_STAGING="$stage" short_refusal release-short-lost.out
        mkdir -m 700 "$stage"
        RELEASE_DROP_STAGING="$stage" staging_refusal "$TMPDIR/driver-secret/token" release-lost.out
        test ! -e "$stage"
        test ! -e "$TMPDIR/release-staging-leak"
      )

      # Exercise the unmodified CLI and the real Linux /dev/shm for both pastes.
      short_refusal release-short.out

      # The token: typed with echo off, then given to clan on stdin alone.
      release_token "$TMPDIR/driver-secret/token" release-ok.out
      test "$(cat "$TMPDIR/release-clan-args")" = \
        "vars set ci-01 myparcelle-ci-release-signal-token/token --flake $TMPDIR/repo"
      test "$(sed -n 1p "$TMPDIR/release-clan-stdin")" = pipe
      test "$(sed -n 2p "$TMPDIR/release-clan-stdin")" = "$(printf '%s' "$token_value" | sha256sum | cut -d' ' -f1)"
      test ! -e "$TMPDIR/release-clan-leaks"
      grep -qF 'stored myparcelle-ci-release-signal-token/token for ci-01' "$TMPDIR/release-ok.out"
    fi
    # Not in clan's arguments or environment, any terminal transcript (including
    # a refusal after the paste), any file the run left, or any other output.
    if grep -rqF "$token_value" "$TMPDIR" --exclude-dir=driver-secret; then
      echo 'fleet ci-release-token exposed the token' >&2
      exit 1
    fi

    mkdir "$out"
  ''
