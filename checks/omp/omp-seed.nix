{ pkgs }:

let
  seedConfig = ../../pkgs/omp-configured/config/plain-seed.yml;
  policyConfig = ../../pkgs/omp-configured/config/policy.yml;
in
pkgs.runCommand "check-omp-seed"
  {
    nativeBuildInputs = [
      pkgs.jq
      pkgs.yq-go
      pkgs.omp-seed
    ];
  }
  ''
    set -euo pipefail

    fail() {
      echo "FAIL: $1" >&2
      exit 1
    }

    seed='${seedConfig}'
    policy='${policyConfig}'

    # The seed must parse and stay a mapping.
    yq eval '.' "$seed" >/dev/null || fail "plain-seed.yml is not valid YAML"

    # Where the seed overlaps enforced policy, the values must agree so plain
    # omp is never seeded weaker (or differently) than managed launchers are
    # forced. The shared-leaf count is asserted non-zero so this can never
    # silently become vacuous.
    seed_json="$(yq eval -o=json '.' "$seed")"
    policy_json="$(yq eval -o=json '.' "$policy")"
    overlap="$(jq -n --argjson seed "$seed_json" --argjson policy "$policy_json" '
      def haspath($doc; $p):
        $doc
        | try (reduce ($p[:-1])[] as $k (.; .[$k]) | (type == "object") and has($p[-1]))
          catch false;
      [ $policy
        | paths as $p
        | select((($p | map(type) | any(. == "number")) | not)
                 and (($policy | getpath($p) | type) != "object"))
        | $p ] as $pleaves
      | { shared: [ $pleaves[] as $p
            | if haspath($seed; $p) then ($p | join(".")) else empty end ],
          mismatched: [ $pleaves[] as $p
            | if haspath($seed; $p) and (($seed | getpath($p)) != ($policy | getpath($p)))
              then ($p | join("."))
              else empty
              end ] }')"
    [ "$(jq -r '.shared | length' <<<"$overlap")" != 0 ] \
      || fail "seed/policy overlap assertion is vacuous: no shared leaves found"
    [ "$(jq -r '.mismatched | length' <<<"$overlap")" = 0 ] \
      || fail "seed disagrees with enforced policy on: $(jq -r '.mismatched | join(", ")' <<<"$overlap")"

    # Scenario: dry run on a pristine machine writes nothing at all — not
    # even the state directory or lock file.
    export HOME="$TMPDIR/pristine"
    mkdir -p "$HOME"
    AGENT_TOOLS_DRY_RUN=1 atyrode-omp-seed apply >/dev/null
    [ ! -e "$HOME/.local/state/atyrode/omp-plain-seed" ] || fail "pristine dry run created state"
    [ ! -e "$HOME/.omp" ] || fail "pristine dry run touched ~/.omp"

    # Scenario: first boot with no config file at all.
    export HOME="$TMPDIR/firstboot"
    mkdir -p "$HOME"
    atyrode-omp-seed apply >"$TMPDIR/firstboot.log"
    config="$HOME/.omp/agent/config.yml"
    [ -f "$config" ] || fail "first boot did not create config.yml"
    [ "$(stat -c '%a' "$config")" = "600" ] || fail "first boot config mode is not 600"
    [ "$(yq eval '.secrets.enabled' "$config")" = "true" ] || fail "first boot did not seed secrets.enabled"
    [ "$(yq eval '.task.disabledAgents | length' "$config")" = "0" ] || fail "first boot did not seed empty disabledAgents"
    [ "$(yq eval 'has("inspect_image")' "$config")" = "false" ] || fail "first boot seeded inspect_image settings omp removed"
    [ "$(yq eval '(.task.isolation | has("mode")) or (.providers | has("memoryModel"))' "$config")" = "false" ] \
      || fail "first boot seeded settings omp migrates away"
    yq eval -o=json '.' "$config" | jq -e '
      (.task | has("agentModelOverrides") | not)
      and .modelRoles == {
        default: "anthropic/claude-opus-5-5:medium",
        advisor: "openai-codex/gpt-6.1-terra:low",
        smol: "anthropic/claude-haiku-5-5:medium",
        slow: "openai-codex/gpt-6.2-astra:xhigh",
        task: "openai-codex/gpt-6.2-sol:medium",
        plan: "anthropic/claude-fable-5-2:xhigh",
        tiny: "anthropic/claude-haiku-5-5:low",
        commit: "anthropic/claude-haiku-5-5:low",
        widget: "anthropic/claude-haiku-5-5:low",
        memory: "anthropic/claude-haiku-5-5:medium",
        vision: "anthropic/claude-sonnet-5-5:low"
      }
      and .retry.fallbackChains == {
        default: ["openai-codex/gpt-6.2-sol:medium", "openai-codex/gpt-6.1-terra:medium"],
        plan: ["openai-codex/gpt-6.2-astra:xhigh", "anthropic/claude-opus-5-5:xhigh", "openai-codex/gpt-6.2-sol:xhigh"],
        slow: ["anthropic/claude-opus-5-5:high", "openai-codex/gpt-6.2-sol:xhigh"],
        task: ["openai-codex/gpt-6.1-terra:medium", "anthropic/claude-sonnet-5-5:medium"],
        smol: ["openai-codex/gpt-6.1-terra:low"],
        advisor: ["anthropic/claude-haiku-5-5:low"],
        tiny: ["openai-codex/gpt-6-luna:low"],
        commit: ["openai-codex/gpt-6-luna:low"],
        widget: ["openai-codex/gpt-6-luna:low"],
        memory: ["openai-codex/gpt-6-luna:medium"],
        vision: ["openai-codex/gpt-6.2-sol:low"],
        "anthropic/claude-fable-5-2": ["openai-codex/gpt-6.2-astra", "anthropic/claude-opus-5-5", "openai-codex/gpt-6.2-sol"]
      }
      and .memory.backend == "mnemopi"
      and .mnemopi.llmMode == "smol"
      and .mnemopi.recallRelevance == "auto"
      and .bash.gitGuard == true
      and .advisor.syncBacklog == "off"
      and .autolearn.enabled == true
      and .autolearn.autoContinue == false
      and .defaultThinkingLevel == "medium"
      and .retry.usageReservePct == 5
      and .retry.usageReservePolicy == "auto"
      and .codexResets.autoRedeem5h == "no"
      and .codexResets.autoRedeemWeekly == "no"
    ' >/dev/null || fail "fresh seed lost routing or activation defaults"

    # A deliberate AUTO choice made after the fresh medium baseline is local
    # drift, not permission to reset that choice or other operator preferences.
    yq eval -i '
      .defaultThinkingLevel = "auto" |
      .theme.dark = "operator-theme" |
      .unrelatedPreference = "preserved"
    ' "$config"
    atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      .defaultThinkingLevel == "auto"
      and .theme.dark == "operator-theme"
      and .unrelatedPreference == "preserved"
    ' >/dev/null || fail "reseed reset deliberate auto effort or unrelated preferences"
    atyrode-omp-seed status --json | jq -e '
      .drift | any(.key == "defaultThinkingLevel" and .reason == "local-edit")
    ' >/dev/null || fail "deliberate auto effort was not reviewable local drift"

    # Source cutover is not permission to delete persistent routing choices.
    # Both untouched retired overrides and deliberate local edits survive;
    # owned shared-role leaves still follow a real three-way seed update.
    previous_seed="$TMPDIR/previous-routing-seed.yml"
    cp "$seed" "$previous_seed"
    yq eval -i '
      .modelRoles.default = "fixture/previous-default:medium" |
      .modelRoles.task = "fixture/previous-task:medium" |
      .modelRoles.scout = "fixture/previous-scout:medium" |
      .modelRoles.vision = "fixture/previous-vision:low" |
      .retry.fallbackChains.vision = ["fixture/previous-vision-backup:low"] |
      .retry.usageReservePolicy = "confirm" |
      .advisor.syncBacklog = "3" |
      .task.agentModelOverrides = {
        "task": "fixture/previous-task:medium",
        "scout": "fixture/previous-scout:medium"
      } |
      .retry.fallbackChains.default = ["openai-codex/gpt-6.1-sol:medium", "openai-codex/gpt-6.1-terra:medium"] |
      del(.modelRoles.widget) |
      del(.retry.fallbackChains.widget) |
      del(.modelRoles.memory) |
      del(.retry.fallbackChains.memory)
    ' "$previous_seed"
    for local_edit in untouched customized; do
      export HOME="$TMPDIR/routing-$local_edit"
      mkdir -p "$HOME"
      OMP_SEED_FILE="$previous_seed" atyrode-omp-seed apply >/dev/null
      config="$HOME/.omp/agent/config.yml"
      if [ "$local_edit" = customized ]; then
        yq eval -i '
          .modelRoles.task = "fixture/operator-task:high" |
          .retry.fallbackChains.task = ["openai-codex/gpt-6.1-sol:high", "openai-codex/gpt-6.1-terra:high"] |
          .modelRoles.widget = "fixture/operator-widget:low" |
          .retry.fallbackChains.widget = ["fixture/operator-widget-backup:low"] |
          .modelRoles.memory = "fixture/operator-memory:medium" |
          .retry.fallbackChains.memory = ["fixture/operator-memory-backup:medium"] |
          .modelRoles.vision = "fixture/operator-vision:low" |
          .retry.fallbackChains.vision = ["fixture/operator-vision-backup:low"] |
          .task.agentModelOverrides.task = "fixture/operator-child:low" |
          .advisor.enabled = false |
          .theme.dark = "operator-theme" |
          .providers.anthropic.serverSideFallback = true |
          .unrelatedPreference = "preserved"
        ' "$config"
      fi
      retired_routes="$(yq eval -o=json '.task.agentModelOverrides' "$config")"
      atyrode-omp-seed apply >/dev/null
      [ "$(yq eval -o=json '.task.agentModelOverrides' "$config")" = "$retired_routes" ] \
        || fail "source cutover implicitly rewrote persistent agent overrides"
      [ "$(yq eval '.modelRoles.scout' "$config")" = "fixture/previous-scout:medium" ] \
        || fail "source cutover removed a retired writable custom role"
      [ "$(yq eval '.modelRoles.default' "$config")" = "$(yq eval '.modelRoles.default' "$seed")" ] \
        || fail "untouched shared role did not follow the seed update"
      [ "$(yq eval -o=json '.retry.fallbackChains.default' "$config")" = \
        "$(yq eval -o=json '.retry.fallbackChains.default' "$seed")" ] \
        || fail "untouched shared fallback did not follow the seed update"
      if [ "$local_edit" = customized ]; then
        yq eval -o=json '.' "$config" | jq -e '
          .modelRoles.task == "fixture/operator-task:high"
          and .retry.fallbackChains.task == ["openai-codex/gpt-6.1-sol:high", "openai-codex/gpt-6.1-terra:high"]
          and .modelRoles.widget == "fixture/operator-widget:low"
          and .retry.fallbackChains.widget == ["fixture/operator-widget-backup:low"]
          and .modelRoles.memory == "fixture/operator-memory:medium"
          and .retry.fallbackChains.memory == ["fixture/operator-memory-backup:medium"]
          and .modelRoles.vision == "fixture/operator-vision:low"
          and .retry.fallbackChains.vision == ["fixture/operator-vision-backup:low"]
          and .advisor.enabled == false
          and .theme.dark == "operator-theme"
          and .providers.anthropic.serverSideFallback == true
          and .unrelatedPreference == "preserved"
          and .retry.usageReservePct == 5
          and .retry.usageReservePolicy == "auto"
          and .advisor.syncBacklog == "off"
          and .codexResets.autoRedeem5h == "no"
          and .codexResets.autoRedeemWeekly == "no"
        ' >/dev/null || fail "routing refresh reset operator preferences or quota boundaries"
        atyrode-omp-seed status --json | jq -e '
          (.drift | any(.key == "modelRoles.task" and .reason == "local-edit"))
          and (.drift | any(.key == "retry.fallbackChains.task" and .reason == "local-edit"))
        ' >/dev/null || fail "local shared-role choice was not reviewable drift"
      else
        [ "$(yq eval '.modelRoles.task' "$config")" = "$(yq eval '.modelRoles.task' "$seed")" ] \
          || fail "untouched task role did not follow the seed update"
        yq eval -o=json '.' "$config" | jq -e '
          .modelRoles.widget == "anthropic/claude-haiku-5-5:low"
          and .retry.fallbackChains.widget == ["openai-codex/gpt-6-luna:low"]
          and .modelRoles.memory == "anthropic/claude-haiku-5-5:medium"
          and .retry.fallbackChains.memory == ["openai-codex/gpt-6-luna:medium"]
          and .modelRoles.vision == "anthropic/claude-sonnet-5-5:low"
          and .retry.fallbackChains.vision == ["openai-codex/gpt-6.2-sol:low"]
        ' >/dev/null || fail "utility roles did not follow the seed update"
      fi
      before="$(sha256sum "$config" | sha256sum)"
      atyrode-omp-seed apply >/dev/null
      [ "$(sha256sum "$config" | sha256sum)" = "$before" ] \
        || fail "routing refresh was not idempotent"
    done

    # The real Fable selector has a slash; this fixture also has a dot.
    # Both characters belong to one mapping key, and its array is one leaf.
    export HOME="$TMPDIR/selector"
    mkdir -p "$HOME"
    config="$HOME/.omp/agent/config.yml"
    state="$HOME/.local/state/atyrode/omp-plain-seed"
    selector_seed="$TMPDIR/selector-seed.yml"
    printf '%s\n' 'retry:' '  fallbackChains:' '    fixture/model.v1: [first, second]' >"$selector_seed"
    OMP_SEED_FILE="$selector_seed" atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      .retry.fallbackChains == {"fixture/model.v1": ["first", "second"]}
    ' >/dev/null || fail "selector key or list was split on first seed"
    yq eval -i '.retry.fallbackChains["fixture/model.v1"] = ["next"]' "$selector_seed"
    OMP_SEED_FILE="$selector_seed" atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      .retry.fallbackChains == {"fixture/model.v1": ["next"]}
    ' >/dev/null || fail "untouched selector list was not replaced as a whole"
    yq eval -i '.retry.fallbackChains["fixture/model.v1"] = ["local", "local-backup"]' "$config"
    yq eval -i '.retry.fallbackChains["fixture/model.v1"] = ["new"]' "$selector_seed"
    OMP_SEED_FILE="$selector_seed" atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      .retry.fallbackChains == {"fixture/model.v1": ["local", "local-backup"]}
    ' >/dev/null || fail "reseed overwrote a locally edited selector list"
    yq eval -o=json '.' "$state/last-applied.yml" | jq -e '
      .retry.fallbackChains == {"fixture/model.v1": ["new"]}
    ' >/dev/null || fail "selector snapshot lost the new default at its literal key"
    jq -e '
      .drift == [{
        key: "retry.fallbackChains.fixture/model.v1", reason: "local-edit",
        live: ["local", "local-backup"], seed: ["new"]
      }]
    ' "$state/drift.json" >/dev/null || fail "selector list was not reported as one drifted leaf"
    printf 'k\n' | OMP_SEED_FILE="$selector_seed" atyrode-omp-seed resolve >/dev/null
    jq -e '
      map(.path) == [["retry", "fallbackChains", "fixture/model.v1"]]
    ' "$state/kept.json" >/dev/null || fail "keep decision split the selector path"
    OMP_SEED_FILE="$selector_seed" atyrode-omp-seed apply >/dev/null
    jq -e '
      .drift == [] and ([.accepted[].key] == ["retry.fallbackChains.fixture/model.v1"])
    ' "$state/drift.json" >/dev/null || fail "reseed did not honor the selector keep decision"

    # Scenario: a profile-scoped agent environment must never redirect the
    # seeder. PI_CODING_AGENT_DIR points at a decoy profile root; apply must
    # leave the decoy untouched and seed the default root anyway (issue #173:
    # `atyrode apply` run from inside an omp session leaked the session's
    # profile into the seeder).
    export HOME="$TMPDIR/envleak"
    decoy="$HOME/.omp/profiles/decoy/agent"
    mkdir -p "$HOME" "$decoy"
    printf 'setupVersion: 1\n' >"$decoy/config.yml"
    decoy_before="$(cat "$decoy/config.yml")"
    PI_CODING_AGENT_DIR="$decoy" atyrode-omp-seed apply >"$TMPDIR/envleak.log"
    [ "$(cat "$decoy/config.yml")" = "$decoy_before" ] || fail "profile env redirected seeding into the decoy root"
    [ -f "$HOME/.omp/agent/config.yml" ] || fail "profile env prevented seeding the default root"
    PI_CODING_AGENT_DIR="$decoy" atyrode-omp-seed status --json >"$TMPDIR/envleak-status.json"
    jq -e --arg cfg "$HOME/.omp/agent/config.yml" '.config == $cfg' "$TMPDIR/envleak-status.json" >/dev/null \
      || fail "status honored the profile env instead of the default root"

    # Scenario: a populated local list under a seeded empty-list key is a
    # local edit — kept and reported as drift, never overwritten.
    export HOME="$TMPDIR/listdrift"
    mkdir -p "$HOME/.omp/agent"
    config="$HOME/.omp/agent/config.yml"
    cat >"$config" <<'YAML'
    task:
      disabledAgents:
        - scout
    YAML
    atyrode-omp-seed apply >"$TMPDIR/listdrift.log"
    [ "$(yq eval '.task.disabledAgents.[0]' "$config")" = "scout" ] || fail "populated disabledAgents was overwritten by the seed"
    jq -e '.drift[] | select(.key == "task.disabledAgents")' \
      "$HOME/.local/state/atyrode/omp-plain-seed/drift.json" >/dev/null || fail "populated disabledAgents not reported as drift"

    # Scenario: a local scalar blocks seed mappings — nothing may be
    # destroyed, the blocked leaves report drift, everything else seeds.
    export HOME="$TMPDIR/blocked"
    mkdir -p "$HOME/.omp/agent"
    config="$HOME/.omp/agent/config.yml"
    state="$HOME/.local/state/atyrode/omp-plain-seed"
    cat >"$config" <<'YAML'
    task: manual-note
    dev:
      autoqa:
        consent: granted
    YAML
    atyrode-omp-seed apply >"$TMPDIR/blocked.log"
    [ "$(yq eval '.task' "$config")" = "manual-note" ] || fail "local scalar was destroyed by seeding"
    [ "$(yq eval '.dev.autoqa.consent' "$config")" = "granted" ] || fail "unmanaged key lost in blocked scenario"
    [ "$(yq eval '.secrets.enabled' "$config")" = "true" ] || fail "blocked scenario did not seed unrelated keys"
    jq -e '.drift[] | select(.key == "task.isolation.enabled" and .reason == "blocked-by-local-value")' \
      "$state/drift.json" >/dev/null || fail "blocked leaf not reported as drift"
    # resolve --reset-all may displace the blocking scalar: operator choice.
    atyrode-omp-seed resolve --reset-all >"$TMPDIR/blocked-resolve.log"
    [ "$(yq eval '.task.isolation.enabled' "$config")" = "true" ] || fail "reset did not displace the blocking scalar"

    # A native reset-window split must not turn an existing local opt-in into
    # the new repository opt-out. Migrate the prior baseline too, so defaults
    # still follow the seed while local boolean and tri-state choices drift.
    reset_seed="$TMPDIR/reset-seed.yml"
    cat >"$reset_seed" <<'YAML'
    codexResets:
      autoRedeem5h: "no"
      autoRedeemWeekly: "no"
    YAML
    reset_case=0
    for legacy in true false '"yes"' '"no"' '"unset"'; do
      reset_case=$((reset_case + 1))
      export HOME="$TMPDIR/reset-legacy-$reset_case"
      config="$HOME/.omp/agent/config.yml"
      state="$HOME/.local/state/atyrode/omp-plain-seed"
      mkdir -p "$(dirname "$config")" "$state"
      jq -n --argjson legacy "$legacy" '{codexResets: {autoRedeem: $legacy}}' >"$config"
      printf 'codexResets:\n  autoRedeem: "no"\n' >"$state/last-applied.yml"
      expected="$(jq -rn --argjson legacy "$legacy" '$legacy | if type == "boolean" then (if . then "yes" else "no" end) else . end')"
      before="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
      AGENT_TOOLS_DRY_RUN=1 OMP_SEED_FILE="$reset_seed" atyrode-omp-seed apply >/dev/null
      after="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
      [ "$before" = "$after" ] || fail "reset migration dry run modified state"
      OMP_SEED_FILE="$reset_seed" atyrode-omp-seed apply >/dev/null
      yq eval -o=json '.' "$config" | jq -e --arg expected "$expected" '
        .codexResets == {autoRedeem5h: $expected, autoRedeemWeekly: $expected}
      ' >/dev/null || fail "legacy reset preference was lost while seeding new windows"
      if [ "$expected" = no ]; then expected_drift=0; else expected_drift=2; fi
      jq -e --argjson expected "$expected_drift" '.drift | length == $expected' \
        "$state/drift.json" >/dev/null || fail "reset migration lost three-way ownership"
      before="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
      OMP_SEED_FILE="$reset_seed" atyrode-omp-seed apply >/dev/null
      after="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
      [ "$before" = "$after" ] || fail "reset migration was not idempotent"
    done

    # Explicit per-window choices beat a legacy opt-in, including dotted
    # native setting keys; unrelated configuration remains untouched.
    export HOME="$TMPDIR/reset-explicit"
    config="$HOME/.omp/agent/config.yml"
    mkdir -p "$(dirname "$config")"
    cat >"$config" <<'YAML'
    codexResets:
      autoRedeem: true
      autoRedeem5h: "no"
    unrelated: preserved
    YAML
    OMP_SEED_FILE="$reset_seed" atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      .codexResets == {autoRedeem5h: "no", autoRedeemWeekly: "yes"}
      and .unrelated == "preserved"
    ' >/dev/null || fail "explicit reset window did not beat the legacy choice"
    cat >"$config" <<'YAML'
    codexResets.autoRedeem: false
    codexResets.autoRedeem5h: "yes"
    codexResets.autoRedeemWeekly: "unset"
    unrelated: preserved
    YAML
    OMP_SEED_FILE="$reset_seed" atyrode-omp-seed apply >/dev/null
    yq eval -o=json '.' "$config" | jq -e '
      . == {codexResets: {autoRedeem5h: "yes", autoRedeemWeekly: "unset"}, unrelated: "preserved"}
    ' >/dev/null || fail "dotted explicit reset windows were shadowed by seed defaults"

    # Main flow: fresh machine with an unmanaged local key.
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME/.omp/agent"
    config="$HOME/.omp/agent/config.yml"
    state="$HOME/.local/state/atyrode/omp-plain-seed"
    cat >"$config" <<'YAML'
    setupVersion: 1
    dev:
      autoqa:
        consent: granted
    YAML

    atyrode-omp-seed apply >/dev/null
    [ "$(yq eval '.secrets.enabled' "$config")" = "true" ] || fail "fresh seed did not write secrets.enabled"
    [ "$(yq eval '.task.isolation.enabled' "$config")" = "true" ] || fail "fresh seed did not write task.isolation.enabled"
    [ "$(yq eval '.isolation.backend' "$config")" = "auto" ] || fail "fresh seed did not write isolation.backend"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "off" ] || fail "fresh seed did not write advisor.syncBacklog"
    [ "$(yq eval '.todo.eager' "$config")" = "always" ] || fail "fresh seed did not require todo creation"
    [ "$(yq eval '.todo.reminders' "$config")" = "true" ] || fail "fresh seed did not enable todo reminders"
    [ "$(yq eval '.todo.remindersMax' "$config")" = "5" ] || fail "fresh seed did not set the todo reminder limit"
    [ "$(yq eval '.dev.autoqa.consent' "$config")" = "granted" ] || fail "unmanaged key was not preserved"
    [ -f "$state/last-applied.yml" ] || fail "snapshot was not recorded"
    [ "$(jq -r '.drift | length' "$state/drift.json")" = 0 ] || fail "fresh seed reported drift"
    # Array leaves arrive intact.
    [ "$(yq eval -o=json '.retry.fallbackChains.default' "$config")" = \
      "$(yq eval -o=json '.retry.fallbackChains.default' "$seed")" ] \
      || fail "fallback chain array was not seeded verbatim"

    # Scenario: idempotent re-run leaves config and snapshot byte-identical.
    before="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
    atyrode-omp-seed apply >/dev/null
    after="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
    [ "$before" = "$after" ] || fail "re-run applied changes"

    # Scenario: local edits win and are reported, including deletions.
    yq eval -i '.advisor.syncBacklog = "5"' "$config"
    yq eval -i 'del(.branchSummary.enabled)' "$config"
    atyrode-omp-seed apply >"$TMPDIR/apply-3.log"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "5" ] || fail "local edit was overwritten"
    yq eval '.branchSummary // {} | has("enabled")' "$config" | grep -qx 'false' \
      || fail "local deletion was re-seeded"
    [ "$(jq -r '.drift | length' "$state/drift.json")" = 2 ] || fail "expected two drifted keys"
    jq -e '.drift[] | select(.key == "advisor.syncBacklog" and .reason == "local-edit")' \
      "$state/drift.json" >/dev/null || fail "edit drift not reported"
    jq -e '.drift[] | select(.key == "branchSummary.enabled" and .reason == "deleted-locally")' \
      "$state/drift.json" >/dev/null || fail "deletion drift not reported"

    # Scenario: a repository seed update follows for untouched values but
    # never for drifted ones.
    updated_seed="$TMPDIR/updated-seed.yml"
    cp "$seed" "$updated_seed"
    yq eval -i '.todo.eager = "preferred" | .advisor.syncBacklog = "1"' "$updated_seed"
    OMP_SEED_FILE="$updated_seed" atyrode-omp-seed apply >/dev/null
    [ "$(yq eval '.todo.eager' "$config")" = "preferred" ] || fail "seed update was not applied"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "5" ] || fail "seed update clobbered local edit"

    # Scenario: dry run writes nothing once state exists.
    before="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
    yq eval -i '.todo.eager = "default"' "$updated_seed"
    AGENT_TOOLS_DRY_RUN=1 OMP_SEED_FILE="$updated_seed" atyrode-omp-seed apply >/dev/null
    after="$(sha256sum "$config" "$state/last-applied.yml" | sha256sum)"
    [ "$before" = "$after" ] || fail "dry run modified state"

    # Scenario: status --json exposes the drift, resolve --reset-all clears it.
    status_json="$(atyrode-omp-seed status --json)"
    jq -e '.drift[] | select(.key == "advisor.syncBacklog")' <<<"$status_json" >/dev/null \
      || fail "status --json misses drift"
    atyrode-omp-seed resolve --reset-all >"$TMPDIR/resolve.log"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "off" ] || fail "reset-all did not restore the seed value"
    [ "$(yq eval '.branchSummary.enabled' "$config")" = "true" ] || fail "reset-all did not restore the deleted key"
    [ "$(jq -r '.drift | length' "$state/drift.json")" = 0 ] || fail "drift report not refreshed after resolve"

    # Scenario: interactive answers apply per key — reset the first drifted
    # key, keep the rest via keep-all, then quit paths stay safe.
    yq eval -i '.advisor.syncBacklog = "5" | .todo.eager = "default"' "$config"
    printf 'r\na\n' | atyrode-omp-seed resolve >"$TMPDIR/resolve-2.log"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "off" ] || fail "interactive reset did not apply"
    [ "$(yq eval '.todo.eager' "$config")" = "default" ] || fail "keep-all reset a kept value"
    yq eval -i '.advisor.syncBacklog = "5"' "$config"
    printf 'k\nq\n' | atyrode-omp-seed resolve >"$TMPDIR/resolve-3.log"
    [ "$(yq eval '.advisor.syncBacklog' "$config")" = "5" ] || fail "interactive keep reset the value"

    export HOME="$TMPDIR/review-decisions"
    export OMP_SEED_FILE="$TMPDIR/review-seed.yml"
    mkdir -p "$HOME/.omp/agent"
    config="$HOME/.omp/agent/config.yml"
    printf '%s\n' 'choice: repository' 'nested:' '  leaf: default' >"$OMP_SEED_FILE"
    printf '%s\n' 'choice: local' 'nested: null' >"$config"
    atyrode-omp-seed apply >/dev/null
    atyrode-omp-seed status --json | jq -e '
      .drift | any(.key == "nested.leaf" and .reason == "blocked-by-local-value")
    ' >/dev/null || fail "explicit null was mistaken for a missing mapping"
    printf 'a\n' | atyrode-omp-seed resolve >/dev/null
    atyrode-omp-seed apply >/dev/null
    atyrode-omp-seed status --json | jq -e '
      (.drift == []) and (.accepted | length == 2)
    ' >/dev/null || fail "kept decisions prompted again unchanged"
    [ "$(yq '.nested' "$config")" = null ] || fail "kept null blocker was overwritten"

    yq -i '.choice = "changed"' "$OMP_SEED_FILE"
    printf 'q\n' | atyrode-omp-seed resolve >/dev/null
    atyrode-omp-seed resolve </dev/null >/dev/null
    atyrode-omp-seed status --json | jq -e '
      ([.drift[].key] == ["choice"]) and (.accepted | length == 1)
    ' >/dev/null || fail "changed default was accepted by quit or EOF"
    [ "$(yq '.choice' "$config")" = local ] || fail "changed default overwrote a kept local value"

    # Agreement with an intermediate release does not surrender a local choice.
    yq -i '.choice = "local"' "$OMP_SEED_FILE"
    atyrode-omp-seed apply >/dev/null
    yq -i '.choice = "later"' "$OMP_SEED_FILE"
    atyrode-omp-seed apply >/dev/null
    [ "$(yq '.choice' "$config")" = local ] || fail "temporary agreement erased the local decision"
    printf 'k\n' | atyrode-omp-seed resolve >/dev/null
    yq -i '.choice = "another local choice"' "$config"
    atyrode-omp-seed status --json | jq -e '
      [.drift[].key] == ["choice"]
    ' >/dev/null || fail "changed local value inherited an old keep decision"
    atyrode-omp-seed resolve --reset-all >/dev/null
    [ "$(yq '.choice' "$config")" = later ] || fail "reset-all omitted an unreviewed local change"
    [ "$(yq '.nested.leaf' "$config")" = default ] || fail "reset-all omitted an accepted null blocker"

    touch "$out"
  ''
