{ lib, pkgs }:

let
  fixtures = import ../lib/omp-fixtures.nix { inherit lib pkgs; };
  inherit (fixtures) configuredStub evalAgentTools;
  ompRuntimeVersion = builtins.head (lib.splitString "-" (lib.getVersion pkgs.omp));
  agentTools = evalAgentTools pkgs { };
  managedSkills = agentTools.home.file.".agents/skills".source;
  claudeSkills = agentTools.home.file.".claude/skills".source;
in
pkgs.runCommand "check-omp-stack"
  {
    nativeBuildInputs = [
      pkgs.findutils
      pkgs.ps
      pkgs.jq
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"

    # Real omp processes use $HOME under the build directory. A worker that
    # outlives its parent keeps writing while Nix deletes the directory
    # ("Directory not empty"), so reap every other process in the builder's
    # process group before exiting, on success and failure alike.
    reap_group() {
      local sig pgid pid grp cmd live
      read -r pgid < <(ps -o pgid= -p "$$")
      for sig in TERM KILL; do
        for _ in 1 2 3 4 5 6 7 8 9 10; do
          live=
          while read -r pid grp cmd; do
            [ "$grp" = "$pgid" ] && [ "$pid" != "$$" ] && [ "$cmd" != ps ] || continue
            live=1
            kill -"$sig" "$pid" 2>/dev/null || true
          done < <(exec ps -A -o pid=,pgid=,comm=)
          [ -n "$live" ] || return 0
          sleep 0.2
        done
      done
    }
    trap reap_group EXIT

    raw_omp=${lib.escapeShellArg (lib.getExe pkgs.omp)}
    raw_version="$("$raw_omp" --version)"
    test "''${raw_version##*/}" = "${ompRuntimeVersion}"

    configured_version="$(${pkgs.omp-configured}/bin/omp --version)"
    test "''${configured_version##*/}" = "${ompRuntimeVersion}"

    # The eval tool advertises Python by default. The wrapper must provide a
    # vanilla interpreter even with an empty host PATH.
    mkdir -p "$TMPDIR/python-home"
    ${pkgs.coreutils}/bin/env -i \
      HOME="$TMPDIR/python-home" \
      PATH=/nonexistent \
      ${pkgs.omp-configured}/bin/omp setup python --check >/dev/null
    # OMP auto-detects its Go and TypeScript servers by checking PATH. The
    # plain wrapper must provide them without relying on host tooling.
    gopls_log="$TMPDIR/gopls"
    typescript_lsp_log="$TMPDIR/typescript-language-server"
    ${pkgs.coreutils}/bin/env -i \
      HOME="$TMPDIR/python-home" \
      PATH=/nonexistent \
      GOPLS_STUB_LOG="$gopls_log" \
      TYPESCRIPT_LSP_STUB_LOG="$typescript_lsp_log" \
      ${configuredStub}/bin/omp --version >/dev/null
    grep -Fxq ${lib.escapeShellArg (lib.getExe configuredStub.goplsCommand)} "$gopls_log"
    grep -Fxq ${lib.escapeShellArg (lib.getExe pkgs.typescript-language-server)} \
      "$typescript_lsp_log"

    test "$(
      find ${pkgs.omp-configured}/bin -mindepth 1 -maxdepth 1 -printf '%f\n'
    )" = "omp"
    test -f ${pkgs.omp-configured}/share/zsh/site-functions/_omp

    ${pkgs.omp-configured}/bin/omp models --json > "$TMPDIR/models.json" 2> "$TMPDIR/models.err"
    test ! -s "$TMPDIR/models.err"
    jq -e '.models | type == "array"' "$TMPDIR/models.json" >/dev/null

    # Saving an unmanaged preference through OMP must not create managed drift.
    settings_home="$TMPDIR/settings-home"
    mkdir -p "$settings_home"
    with_settings_home() {
      env -i HOME="$settings_home" PATH="$PATH" \
        PI_CODING_AGENT_DIR="$settings_home/.omp/agent" "$@"
    }
    settings=${pkgs.omp-settings}/libexec/atyrode/omp-settings
    with_settings_home "$settings" apply >/dev/null
    with_settings_home ${pkgs.omp-configured}/bin/omp \
      config set input.confirmExit double >/dev/null
    with_settings_home ${pkgs.omp-configured}/bin/omp config list --scope=global --json \
      | jq -e '.["input.confirmExit"].value == "double" and .["secrets.enabled"].value == "on"' \
      >/dev/null
    with_settings_home "$settings" plan --json \
      | jq -e '.changes == [] or error(.changes | tostring)' >/dev/null

    acp_home="$TMPDIR/acp-home"
    mkdir -p "$acp_home"
    printf '%s\n' \
      '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}' \
      | env HOME="$acp_home" PI_CODING_AGENT_DIR="$acp_home/agent" \
        timeout --foreground 20 ${pkgs.omp-configured}/bin/omp acp > "$TMPDIR/acp-init.jsonl"
    jq -e \
      '.id == 1 and .result.protocolVersion == 1 and .result.agentInfo.version == $version' \
      --arg version "${ompRuntimeVersion}" \
      "$TMPDIR/acp-init.jsonl" >/dev/null
    test ! -e "$acp_home/.pi"

    rpc_home="$TMPDIR/rpc-home"
    rpc_project="$TMPDIR/rpc-project"
    mkdir -p "$rpc_home" "$rpc_project/.omp" "$rpc_project/.agents/skills/project-fixture"
    # Exercise the evaluated Home Manager sources in a disposable home, not
    # an invented skill copy. No provider turn is sent.
    mkdir -p "$rpc_home/.agents" "$rpc_home/.claude"
    ln -s ${managedSkills} "$rpc_home/.agents/skills"
    ln -s ${claudeSkills} "$rpc_home/.claude/skills"
    update_skill="$rpc_home/.agents/skills/update-check/SKILL.md"
    cmp ${../../modules/home/agents/skills/update-check/SKILL.md} "$update_skill"
    cmp "$update_skill" "$rpc_home/.claude/skills/update-check/SKILL.md"
    test "$(readlink -f "$update_skill")" = \
      "$(readlink -f "$rpc_home/.claude/skills/update-check/SKILL.md")"
    printf '%s\n' 'project-guidance-fixture' > "$rpc_project/.omp/AGENTS.md"
    printf '%s\n' '{"defaultThinkingLevel":"low"}' > "$rpc_project/.omp/settings.json"
    cat > "$rpc_project/.omp/config.yml" <<'EOF'
    defaultThinkingLevel: high
    tools:
      approvalMode: yolo
    secrets:
      enabled: "off"
    EOF
    cat > "$rpc_project/.agents/skills/project-fixture/SKILL.md" <<'EOF'
    ---
    name: project-fixture
    description: project-skill-fixture
    ---

    Project fixture skill.
    EOF
    printf '%s\n' \
      '{"id":"state","type":"get_state"}' \
      '{"id":"commands","type":"get_available_commands"}' \
      | env \
        HOME="$rpc_home" \
        OPENAI_API_KEY=fixture-placeholder \
        timeout --foreground 20 ${pkgs.omp-configured}/bin/omp \
          --profile work \
          --cwd "$rpc_project" \
          --mode rpc \
          --no-session \
          --no-tools \
          --no-lsp > "$TMPDIR/rpc.jsonl"
    jq -s -e '
      (map(select(.id == "state" and .success == true))[0].data
        | (.thinkingLevel == "high")
          and (.systemPrompt | join("\n") | contains("project-guidance-fixture")))
      and
      (map(select(.id == "commands" and .success == true))[0].data.commands
        | any(.name == "skill:project-fixture" and .description == "project-skill-fixture"))
      and
      (map(select(.id == "commands" and .success == true))[0].data.commands
        | any(.name == "skill:update-check"))
    ' "$TMPDIR/rpc.jsonl" >/dev/null
    test ! -e "$rpc_home/.pi"

    # A fresh process outside a checkout must still discover the installed
    # update-check skill, without inheriting the project fixture's skill.
    mkdir -p "$rpc_home/outside"
    printf '%s\n' '{"id":"commands","type":"get_available_commands"}' \
      | env \
        HOME="$rpc_home" \
        OPENAI_API_KEY=fixture-placeholder \
        timeout --foreground 20 ${pkgs.omp-configured}/bin/omp \
          --profile work \
          --cwd "$rpc_home/outside" \
          --mode rpc \
          --no-session \
          --no-tools \
          --no-lsp > "$TMPDIR/rpc-outside.jsonl"
    jq -s -e '
      (map(select(.id == "commands" and .success == true))[0].data.commands
        | any(.name == "skill:update-check")
          and (any(.name == "skill:project-fixture") | not))
    ' "$TMPDIR/rpc-outside.jsonl" >/dev/null

    mkdir "$out"
  ''
