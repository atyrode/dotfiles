{ lib, pkgs }:

let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures)
    brokerFixtureRoot
    brokerTokenFile
    darwinAgentTools
    linuxAgentTools
    linuxClientAgentTools
    ;
  linuxBrokerService = linuxAgentTools.systemd.user.services.atyrode-omp-auth-brokers;
  linuxBrokerSupervisor = linuxBrokerService.Service.ExecStart;
  linuxClientService = linuxClientAgentTools.systemd.user.services.atyrode-omp-auth-brokers;
  darwinBrokerAgent = darwinAgentTools.launchd.agents.atyrode-omp-auth-brokers;
  clientTarget = "alex@broker.example";
  ompSettings =
    home:
    lib.findFirst (
      package: lib.getName package == "omp-settings"
    ) (throw "the home has no omp-settings") home.home.packages;
  portableAgentTools = fixtures.evalAgentTools pkgs { authBroker = { }; };

  # The role is decided in Nix and the service exists only with one: a home
  # that is not a clan machine runs neither a broker nor a tunnel. Evaluated
  # here so a regression names the missing gate rather than surfacing as a
  # stray unit in some other check's fixture.
  roleGate =
    assert lib.assertMsg (
      !(
        (fixtures.evalAgentTools pkgs { authBroker = { }; }).systemd.user.services
          ? atyrode-omp-auth-brokers
      )
    ) "a home with authBroker.role = null must define no broker service";
    # The unit and the launchd agent gate on the placed token, so a broker host
    # whose var is not yet generated stays quiet instead of restart-looping.
    assert lib.assertMsg (
      (linuxBrokerService.Unit.ConditionPathExists or null) == brokerTokenFile
    ) "the serve unit must carry ConditionPathExists on the token file";
    assert lib.assertMsg (
      darwinBrokerAgent.config.KeepAlive == { PathState.${brokerTokenFile} = true; }
    ) "the Darwin serve agent must keep alive only while the token file is present (PathState)";
    assert lib.assertMsg (
      !(linuxClientService.Unit ? ConditionPathExists)
    ) "the tunnel unit holds no token and must not condition on one";
    assert lib.assertMsg (lib.hasInfix clientTarget linuxClientService.Unit.Description)
      "the tunnel unit's description must name its target";
    true;
in
assert roleGate;
pkgs.runCommand "check-agent-auth-broker" { } ''
    raw_supervisor=${lib.escapeShellArg linuxBrokerSupervisor}
    test ${lib.escapeShellArg (toString darwinBrokerAgent.enable)} = 1
    test ${lib.escapeShellArg (builtins.head darwinBrokerAgent.config.ProgramArguments)} = "$raw_supervisor"
    # The token is a shared clan var, never minted here: the supervisor may
    # not call `auth-broker token`.
    grep -Fq 'auth-broker token' "$raw_supervisor" && false

    broker_root="$(mktemp -d "$TMPDIR/check-agent-auth-broker.XXXXXX")"
    supervisor_pid=""
    client_pid=""
    cleanup() {
      if [[ -n "$client_pid" ]]; then kill "$client_pid" 2>/dev/null || true; fi
      if [[ -n "$supervisor_pid" ]]; then kill "$supervisor_pid" 2>/dev/null || true; fi
      chmod -R u+rwx "$broker_root" 2>/dev/null || true
      rm -rf "$broker_root"
    }
    trap cleanup EXIT

    supervisor="$broker_root/omp-auth-broker"
    supervisor_text="$(<"$raw_supervisor")"
    printf '%s\n' "''${supervisor_text//${brokerFixtureRoot}/$broker_root}" > "$supervisor"
    chmod +x "$supervisor"
    export BROKER_STUB_LOG="$TMPDIR/broker-starts"
    : > "$BROKER_STUB_LOG"

    # Without the placed token the broker refuses to serve, names the path it
    # looked at, and never starts OMP.
    token_file="$broker_root/auth-broker.token"
    if "$supervisor" > "$TMPDIR/broker-refuse.out" 2> "$TMPDIR/broker-refuse.err"; then
      echo "the broker supervisor must exit non-zero without a placed token" >&2
      exit 1
    fi
    grep -Fq "$token_file" "$TMPDIR/broker-refuse.err"
    test ! -s "$BROKER_STUB_LOG"

    # With the token placed it execs OMP's serve verb on the fixed loopback bind
    # and nothing else: no `auth-broker token`, no state directory of its own.
    printf 'BROKER-TOKEN-TEST' > "$token_file"
    chmod 600 "$token_file"
    "$supervisor" > "$TMPDIR/broker-serve.out" 2> "$TMPDIR/broker-serve.err" &
    supervisor_pid=$!

    for _ in $(seq 1 50); do
      test "$(wc -l < "$BROKER_STUB_LOG")" -ge 5 && break
      sleep 0.1
    done
    test "$(wc -l < "$BROKER_STUB_LOG")" = 5
    cat > "$TMPDIR/expected-broker-start" <<'EOF'
  --profile
  default
  auth-broker
  serve
  --bind=127.0.0.1:46171
  EOF
    cmp "$TMPDIR/expected-broker-start" "$BROKER_STUB_LOG"
    test ! -e "$broker_root/xdg-state/atyrode/omp-auth-broker"
    test "$(cat "$token_file")" = BROKER-TOKEN-TEST

    kill "$supervisor_pid"

    ${lib.optionalString pkgs.stdenv.isLinux ''
        # The tunnel machine forwards the broker's loopback port to the target
        # Nix gave it; nothing is read from a file to find out where, and the
        # token never reaches ssh's argv.
        export SSH_STUB_LOG="$TMPDIR/ssh-start"
        client_supervisor=${lib.escapeShellArg linuxClientService.Service.ExecStart}
        "$client_supervisor" > "$TMPDIR/client.out" 2> "$TMPDIR/client.err" &
        client_pid=$!
        for _ in $(seq 1 50); do
          test -s "$SSH_STUB_LOG" && break
          sleep 0.1
        done
        cat > "$TMPDIR/expected-ssh-start" <<'EOF'
      -NT
      -L
      127.0.0.1:46171:127.0.0.1:46171
      -o
      ExitOnForwardFailure=yes
      -o
      ServerAliveInterval=30
      -o
      ServerAliveCountMax=3
      ${clientTarget}
      EOF
        cmp "$TMPDIR/expected-ssh-start" "$SSH_STUB_LOG"
        grep -qF BROKER-TOKEN-TEST "$SSH_STUB_LOG" && false
        kill "$client_pid"
        wait "$client_pid"
        client_pid=""
    ''}
    wait "$supervisor_pid"
    supervisor_pid=""

    # Fleet machines, broker host and tunnel alike, declare the broker's URL in
    # OMP's own settings; a home without a role declares none.
    declared_url() { # label package
      mkdir -p "$TMPDIR/settings-$1"
      HOME="$TMPDIR/settings-$1" "$2/libexec/atyrode/omp-settings" apply >/dev/null
      ${lib.getExe pkgs.yq-go} '.auth.broker.url' "$TMPDIR/settings-$1/.omp/agent/config.yml"
    }
    test "$(declared_url serve ${ompSettings linuxAgentTools})" = http://127.0.0.1:46171
    test "$(declared_url tunnel ${ompSettings linuxClientAgentTools})" = http://127.0.0.1:46171
    test "$(declared_url portable ${ompSettings portableAgentTools})" = null
    touch "$out"
''
