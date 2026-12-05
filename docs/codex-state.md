# Codex configuration and the defaults seed

Codex is optional. The repository contributes a **one-time config seed** and a
**shared personal-policy adapter**. The seed targets the default `~/.codex`
unless activation has `CODEX_HOME` set; the adapter always lives at
`~/.codex/AGENTS.md` and does not require Codex installation or use.
Other state remains Codex-owned. The [session archive](agent-tools.md#session-archive)
can read selected history and sessions for backup without moving or rewriting them.

Decision record: [ADR-0006](adr/0006-managed-layering-over-profiles.md).

## What the repository manages

| Path | Owner | Behavior |
|---|---|---|
| `$CODEX_HOME/config.toml` (default `~/.codex/config.toml`) | seeded once, then user | Before installing the curated defaults (`modules/home/codex/config.toml`), the first successful seed saves any pre-existing file as `config.toml.pre-seed.<ts>` (never merged). Subsequent activations skip the seed, leaving edits such as machine-local `[projects]` trust alone. |
| `~/.codex/AGENTS.md` | agents module, CLI-rendered | Home Manager out-of-store symlink to `$XDG_CONFIG_HOME/agents/AGENTS.md` (default `~/.config/agents/AGENTS.md`). `atyrode context render` writes static personal policy from `modules/home/agents/AGENTS.md` plus minimal generation provenance, not machine/auth inventory (see [Agent context](atyrode.md#agent-context)). |
| `auth.json` and provider credentials | secret, Codex-owned | Never read, copied into derivations, or moved. Log in with `codex login`. |
| history, sessions, rollouts, plugins, caches, logs, and `config.toml` after the seed | mutable, Codex-owned | Never entered into the Nix store or rewritten by the dotfiles. |

## The seed

The seed helper (`libexec/atyrode/codex-seed`, which is not in the Home Manager profile; activation calls it by store path) runs
automatically from Home Manager activation, including the one `atyrode apply`
triggers; it is not an operator command. It prints its own lines during
activation (installed defaults, any backup path, the marker path) and records a
one-time marker, `seeded`, under `$XDG_STATE_HOME/atyrode/codex-seed/` (default
`~/.local/state/atyrode/codex-seed/`) so it never runs twice. The marker's
presence is the seeded state; `atyrode doctor` does not report it separately.
A dry run (`AGENT_TOOLS_DRY_RUN=1`) writes nothing.

To re-apply the repository defaults after they change, remove the marker at
`${XDG_STATE_HOME:-$HOME/.local/state}/atyrode/codex-seed/seeded` and
re-activate; your current `config.toml` is backed up before the fresh install.

See the [official configuration basics](https://learn.chatgpt.com/docs/config-file/config-basic#codex-configuration-file).
