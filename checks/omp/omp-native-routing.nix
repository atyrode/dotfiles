{ pkgs }:

let
  plainSeed = ../../pkgs/omp-configured/config/plain-seed.yml;
  commonConfig = ''
    enabledModels:
      - native-routing-fixture/*
    defaultThinkingLevel: low
    autolearn:
      enabled: false
    branchSummary:
      enabled: false
    checkpoint:
      enabled: false
    compaction:
      asyncEnabled: false
    recap:
      enabled: false
    memory:
      backend: off
    stt:
      enabled: false
    startup:
      checkUpdate: false
    todo:
      enabled: false
    task:
      batch: false
      structured: true
      prewalk: false
      maxRuntimeMs: 30000
      disabledAgents: []
      capEffortAtParent: false
    tools:
      approvalMode: yolo
  '';
  gridConfig = pkgs.writeText "omp-native-routing-grid.yml" (
    commonConfig
    + ''
      advisor:
        enabled: false
      retry:
        enabled: false
        usageAwareFallback: false
        fallbackChains:
          widget: []
          tiny: []
          memory: []
      modelRoles:
        default: native-routing-fixture/default:medium
        task: native-routing-fixture/task:medium
        smol: native-routing-fixture/smol:medium
        slow: native-routing-fixture/slow:high
        plan: native-routing-fixture/slow:high
        advisor: native-routing-fixture/smol:low
        tiny: native-routing-fixture/smol:low
        commit: native-routing-fixture/smol:low
        vision: native-routing-fixture/smol:low
        widget: native-routing-fixture/smol:low
        memory: native-routing-fixture/smol:medium
    ''
  );
  retryConfig = pkgs.writeText "omp-native-routing-retry.yml" (
    commonConfig
    + ''
      advisor:
        enabled: false
      modelRoles:
        default: native-routing-fixture/lead:medium
        task: native-routing-fixture/lead:medium
        slow: native-routing-fixture/lead:medium
        smol: native-routing-fixture/lead:medium
        plan: native-routing-fixture/lead:medium
        advisor: native-routing-fixture/lead:medium
        tiny: native-routing-fixture/smol:low
        commit: native-routing-fixture/lead:medium
        vision: native-routing-fixture/lead:medium
        widget: native-routing-fixture/smol:low
        memory: native-routing-fixture/smol:medium
      retry:
        enabled: true
        maxRetries: 1
        baseDelayMs: 1
        maxDelayMs: 100
        modelFallback: true
        fallbackOn: any
        fallbackRevertPolicy: never
        usageAwareFallback: false
        waitForUsageReset: false
        fallbackChains:
          default:
            - native-routing-fixture/default-fallback:medium
          task:
            - native-routing-fixture/task-fallback:medium
          slow:
            - native-routing-fixture/slow-fallback:medium
          smol: []
          plan: []
          advisor: []
          tiny: []
          commit: []
          vision: []
          widget: []
          memory: []
    ''
  );
  # Each first entry names a model the fixture provider does not register,
  # as an account whose plan lacks it would see; the second entry is served.
  adaptiveConfig = pkgs.writeText "omp-native-routing-adaptive.yml" (
    commonConfig
    + ''
      advisor:
        enabled: true
        syncBacklog: "off"
      retry:
        enabled: false
        usageAwareFallback: false
      modelRoles:
        default: native-routing-fixture/default:medium
        slow: native-routing-fixture/unserved:xhigh, native-routing-fixture/slow:medium
        advisor: native-routing-fixture/unserved:xhigh, native-routing-fixture/smol:minimal
    ''
  );
in
pkgs.runCommand "check-omp-native-routing"
  {
    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.gitMinimal
      pkgs.jq
    ];
  }
  ''
    # Use the real pinned binary. Only model inference is scripted; native
    # discovery, task, schemas, saved sessions, effort selection and retry
    # recovery remain in the runtime.
    # No agents directory, prompt replacement, model override or per-call model
    # selector is installed. agentSource below also detects same-name shadows.
    mkdir "$out"
    fixture="$TMPDIR/native-routing"
    mkdir -m 700 "$fixture"
    trap 'rm -rf "$fixture"' EXIT

    dump_evidence() {
      if [ -f "$trace" ]; then cat "$trace" >&2; fi
      for results in "$trace".*-results.json; do
        if [ -f "$results" ]; then
          printf '\nNative task results: %s\n' "$results" >&2
          cat "$results" >&2
          printf '\n' >&2
        fi
      done
    }

    assert_json() {
      local label="$1"
      shift
      if ! jq -e "$@" >/dev/null; then
        printf 'Native routing assertion failed: %s\n' "$label" >&2
        dump_evidence
        exit 1
      fi
    }

    run_omp() {
      local label="$1"
      shift
      # A clean environment and disposable HOME deny operator credentials,
      # profiles, account pools and project/user extensions. The extension's
      # fetch guard and the Nix build sandbox deny remote inference as well.
      if ! env -i \
        HOME="$home" PATH="$PATH" TMPDIR="$TMPDIR" \
        XDG_CONFIG_HOME="$home/config" XDG_CACHE_HOME="$home/cache" \
        XDG_DATA_HOME="$home/data" XDG_STATE_HOME="$home/state" \
        TERM=dumb LANG=C.UTF-8 PI_BASH_NO_LOGIN=1 \
        OMP_NATIVE_ROUTING_OBSERVATION="$trace" \
        timeout 240 ${pkgs.omp}/bin/omp \
          --cwd "$project" --no-lsp --no-title --print "$@" \
          > "$fixture/$label.out" 2> "$fixture/$label.err"; then
        cat "$fixture/$label.out" "$fixture/$label.err" >&2
        dump_evidence
        exit 1
      fi
    }

    # Declared seed as the pinned binary reads it: worker routing and the
    # roles and approvals around it. Offline; no model is called.
    seed_home="$fixture/seed-home"
    mkdir -p "$seed_home/.omp/agent"
    install -m600 ${plainSeed} "$seed_home/.omp/agent/config.yml"
    seed_get() {
      env -i \
        HOME="$seed_home" PATH="$PATH" TMPDIR="$TMPDIR" \
        XDG_CONFIG_HOME="$seed_home/config" XDG_CACHE_HOME="$seed_home/cache" \
        XDG_DATA_HOME="$seed_home/data" XDG_STATE_HOME="$seed_home/state" \
        timeout 60 ${pkgs.omp}/bin/omp config get "$1" --json
    }
    seed_get modelRoles | jq -e '
      .value
      | .task == "anthropic/claude-sonnet-5-6:high"
        and .default == "anthropic/claude-opus-5-6:medium"
        and .plan == "openai-codex/gpt-6.3-astra:xhigh, anthropic/claude-opus-5-6:high"
        and .plan == .slow
        and .advisor == "anthropic/claude-sonnet-5-6:high"
        and all(.[]; test("fable|anthropic-api") | not)
    ' >/dev/null || { echo 'seed modelRoles: plan and slow must prefer Astra xhigh then Opus High, advisor and task Sonnet 5.6 High, default unchanged, and no configured role may name Fable or an API-credit provider' >&2; exit 1; }
    seed_get retry.fallbackChains | jq -e '
      .value as $chains
      | $chains.default == []
        and $chains.task == []
        and $chains.smol == []
        and $chains.vision == ["openai-codex/gpt-6-luna:low"]
        and $chains.advisor == ["openai-codex/gpt-6-luna:low"]
        and $chains.judge == ["openai-codex/gpt-6-luna:low"]
        and $chains.plan == ["anthropic/claude-opus-5-6:high"]
        and $chains.plan == $chains.slow
        and ([$chains | keys[], $chains[][]] | all(test("gpt-6\\.[0-9]") | not))
        and ([$chains[][]] | all(test("fable|anthropic-api") | not))
        and all($chains["anthropic-api/claude-fable-5-2", "anthropic-api-2/claude-fable-5-2", "anthropic/claude-fable-5-2"];
          . == ["anthropic/claude-opus-5-6", "openai-codex/gpt-6-luna"])
    ' >/dev/null || { echo 'seed fallbacks: chain keys and entries name only baseline models (Anthropic and Codex Luna), never a plan-dependent Codex model; the primary agent, workers and small helpers have no chain and planning and review only Opus; plan matches slow; no Fable or API-credit targets; a hand-selected Fable keeps its subscription recovery chain' >&2; exit 1; }
    seed_get retry.waitForUsageReset | jq -e '.value == true' >/dev/null \
      || { echo 'seed must wait for a usage reset: the primary agent and its workers have no other model to go on with' >&2; exit 1; }
    seed_get retry.maxRetries | jq -e '.value == 64' >/dev/null \
      || { echo 'seed must keep trying through about an hour of outage: retry.maxRetries 64' >&2; exit 1; }
    seed_get retry.usageReservePct | jq -e '.value == 5' >/dev/null \
      || { echo 'seed usage reserve must stay 5' >&2; exit 1; }
    seed_get retry.usageReservePolicy | jq -e '.value == "confirm"' >/dev/null \
      || { echo 'seed usage reserve policy must stay confirm' >&2; exit 1; }
    seed_get task.perCallModelAllow | jq -e '
      .value | index("anthropic/claude-sonnet-5-6") != null
        and index("anthropic/claude-opus-5-6") != null
        and index("anthropic-api/claude-fable-5-2") != null
        and index("anthropic-api-2/claude-fable-5-2") != null
        and index("anthropic/claude-fable-5-2") != null
    ' >/dev/null || { echo 'seed per-call allowlist lost Sonnet, Opus or a Fable entry (membership is not a grant)' >&2; exit 1; }
    seed_get task.agentModelOverrides | jq -e '.value == {} or .value == null' >/dev/null \
      || { echo 'seed must not declare per-agent model overrides' >&2; exit 1; }
    seed_get task.capEffortAtParent | jq -e '.value == false' >/dev/null \
      || { echo 'seed must let helpers think at their role effort, not at the effort of the chat that starts them' >&2; exit 1; }
    seed_get mnemopi.recallRelevance | jq -e '.value == "on"' >/dev/null \
      || { echo 'seed must filter recalled memories with the judge role: auto needs a native judge no login here has' >&2; exit 1; }

    home="$fixture/home"
    project="$fixture/project"
    trace="$out/native-calls.jsonl"
    mkdir -p "$home" "$project/.omp/extensions"
    cp ${./omp-native-routing-provider.ts} "$project/.omp/extensions/native-routing-fixture.ts"
    install -m600 ${gridConfig} "$project/.omp/config.yml"
    run_omp grid \
      --model native-routing-fixture/main --thinking minimal --no-session \
      'OMP_NATIVE_ROUTING:grid:parent'

    # Compare actual provider calls, not aliases, config rendering, source
    # strings or version text. Every continuation must retain its effort.
    # The parent runs below every child's effort: a cap at the parent's effort
    # would show here. Security inherits main's active model, but a fresh
    # child's effort is the configured session default (low), not main's
    # CLI-only minimal.
    assert_json 'five native child model/effort choices' -s '
      def calls($agent): [.[] | select(.scenario == "grid" and .kind == "child" and .agent == $agent)];
      . as $all
      | {
          task: ["task", "medium"],
          scout: ["smol", "medium"],
          sonic: ["smol", "medium"],
          reviewer: ["slow", "high"],
          "security-reviewer": ["main", "low"]
        }
      | to_entries
      | all(.[]; . as $expected
          | ($all | calls($expected.key)) as $calls
          | ($calls | length > 0)
            and all($calls[];
              .provider == "native-routing-fixture"
              and [.model, .thinking] == $expected.value))
    ' "$trace"
    assert_json 'main minimal control' -s '
      any(.[]; .scenario == "grid" and .agent == "parent" and .model == "main" and .thinking == "minimal")
    ' "$trace"
    # Native task UI labels are separate tiny-role requests with no tools;
    # they are not widget requests or child turns. Native utility inference
    # forces reasoning off, so the observed effort is null, not role low.
    assert_json 'auxiliary tiny labels remain cheap with reasoning disabled' -s '
      any(.[]; .scenario == "grid" and .kind == "auxiliary")
      and all(.[] | select(.kind == "auxiliary");
        .provider == "native-routing-fixture" and .model == "smol"
        and .thinking == null and .disableReasoning == true and .tools == [])
    ' "$trace"
    assert_json 'task keeps native full tools; specialists stay read-only' -s '
      def child($name): [.[] | select(.scenario == "grid" and .kind == "child" and .agent == $name)];
      (child("task") | all(.[]; (.tools | index("write")) != null and (.tools | index("bash")) != null))
      and all(.[] | select(.scenario == "grid" and .kind == "child" and (.agent == "scout" or .agent == "security-reviewer"));
        (.tools | index("write")) == null and (.tools | index("bash")) == null)
    ' "$trace"
    assert_json 'five bundled identities complete without schema overrides' '
      length == 5
      and ([.[].agent] | sort) == ["reviewer", "scout", "security-reviewer", "sonic", "task"]
      and all(.[];
        .agentSource == "bundled" and .status == "completed" and .job.status == "completed"
        and all(.extractedToolData.yield[]?; .schemaOverridden != true))
      and all(.[] | select(.agent == "reviewer" or .agent == "scout" or .agent == "security-reviewer");
        .job.structured.source == "agent" and .job.structured.mode == "strict" and .job.structured.status == "valid")
      and any(.[]; .agent == "reviewer" and .job.structured.data.overall_correctness == "correct")
      and any(.[]; .agent == "security-reviewer" and .job.structured.data.findings == [])
    ' "$trace.grid-results.json"

    # Genuine retry oracle: task/slow/smol AND default share one lead and
    # effort. Distinct fallbacks make role loss observable at the provider;
    # an explicitly empty smol chain must fail, not borrow another role.
    install -m600 ${retryConfig} "$project/.omp/config.yml"
    run_omp retry \
      --model native-routing-fixture/lead --thinking medium --no-session \
      'OMP_NATIVE_ROUTING:retry:parent'
    assert_json 'retry uses each native role own fallback' -s '
      def calls($agent): [.[] | select(.scenario == "retry" and .kind == "child" and .agent == $agent)];
      def route($agent): calls($agent) | map(.model)
        | reduce .[] as $model ([]; if .[-1] == $model then . else . + [$model] end);
      (route("task") == ["lead", "task-fallback"])
      and (route("reviewer") == ["lead", "slow-fallback"])
      and (calls("scout") | length > 0 and all(.[]; .model == "lead"))
      and all(.[] | select(.scenario == "retry" and .kind != "auxiliary"); .thinking == "medium")
      and all(.[] | select(.scenario == "retry" and .kind == "child"); .model != "default-fallback")
      and all(.[] | select(.scenario == "retry" and .kind == "auxiliary");
        .provider == "native-routing-fixture" and .model == "smol"
        and .thinking == null and .disableReasoning == true and .tools == [])
    ' "$trace"
    assert_json 'own chains succeed; explicit empty chain surfaces failure' '
      length == 3
      and ([.[].agent] | sort) == ["reviewer", "scout", "task"]
      and all(.[]; .agentSource == "bundled")
      and all(.[] | select(.agent == "task" or .agent == "reviewer");
        .status == "completed" and .job.status == "completed" and .resolvedModelIsFallback == true)
      and any(.[]; .agent == "scout" and .status == "failed" and .job.status == "failed")
      and any(.[]; .agent == "reviewer" and .job.structured.status == "valid")
    ' "$trace.retry-results.json"

    # Role values are preference lists. The first entry names a model this
    # provider does not serve; resolution must move on to the next entry, and
    # its effort must be that entry's, for the spawned reviewer (slow) and the
    # advisor alike. Neither may reach the unserved model or fail.
    install -m600 ${adaptiveConfig} "$project/.omp/config.yml"
    run_omp adaptive \
      --model native-routing-fixture/main --thinking max --no-session \
      'OMP_NATIVE_ROUTING:adaptive:parent'
    assert_json 'reviewer resolves a comma-separated role past an unserved first entry' -s '
      [.[] | select(.scenario == "adaptive" and .kind == "child" and .agent == "reviewer")] as $calls
      | ($calls | length > 0)
        and all($calls[]; .provider == "native-routing-fixture"
          and [.model, .thinking] == ["slow", "medium"])
    ' "$trace"
    assert_json 'advisor resolves a comma-separated role past an unserved first entry' -s '
      [.[] | select(.scenario == "adaptive" and .kind == "advisor")] as $calls
      | ($calls | length > 0)
        and all($calls[]; .provider == "native-routing-fixture"
          and [.model, .thinking] == ["smol", "minimal"])
    ' "$trace"
    assert_json 'adaptive reviewer completes' '
      length == 1 and .[0].agent == "reviewer" and .[0].status == "completed"
      and .[0].job.structured.status == "valid"
    ' "$trace.adaptive-results.json"
  ''
