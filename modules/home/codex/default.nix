{ lib, pkgs, ... }:

{
  # Optional Codex uses ~/.codex. Curated defaults seed config.toml once
  # (then become fully user-owned). The agents module owns the shared personal
  # policy adapter at ~/.codex/AGENTS.md; Codex does not own that policy.
  # Auth, sessions, history, plugins, caches, and machine-local trust remain
  # Codex-owned.

  # Seed the curated Codex defaults into the writable config once (then yours).
  # A failure warns instead of failing the whole activation.
  home.activation.seedCodexConfig = lib.hm.dag.entryAfter [ "installPackages" "linkGeneration" ] ''
    if [[ -v DRY_RUN ]]; then
      export AGENT_TOOLS_DRY_RUN=1
    fi
    if ! ${pkgs.codex-seed}/libexec/atyrode/codex-seed apply; then
      echo "warning: codex config seeding failed; its one-time marker lives under ''${XDG_STATE_HOME:-$HOME/.local/state}/atyrode/codex-seed" >&2
    fi
  '';
}
