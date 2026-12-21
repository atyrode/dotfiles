# Architecture documentation

Durable documentation for this dotfiles repository — how it is composed, where
state lives, and the conventions behind it. Each topic has one owning document;
link here rather than duplicating guidance. Implementation history lives in Git,
not in a checklist.

## Map

| Document | Covers |
| --- | --- |
| [day-to-day.md](day-to-day.md) | Running the fleet: converging a machine, adding one, adding a device, and what `doctor` is for |
| [system-boundary.md](system-boundary.md) | Home Manager, nix-darwin, NixOS and native Windows ownership; Homebrew convergence and Windows bootstrap |
| [hosts.md](hosts.md) | The host registry (`fleet/hosts.nix`), capabilities, headless NixOS installation, `dev-01` services, endpoint inventory, and operator alerts |
| [ci-hosts.md](ci-hosts.md) | Dedicated CI hosts (`ci-01`, `ci-02`, `ci-03`): runner pool, registrar, admission drain, and slot capacity |
| [wsl-ci.md](wsl-ci.md) | WSL CI burst pool apply, attestation, warm set, networking mode, and `dev-01` agent SSH access |
| [bootstrap.md](bootstrap.md) | Mac and portable Linux bootstrap: the handoff to `atyrode apply`, repairs, failure codes and recovery |
| [atyrode.md](atyrode.md) | What the `atyrode` CLI promises: the mutation boundary, what reaches the terminal, and where its identities and surfaces come from (`atyrode --help` is the syntax) |
| [secrets.md](secrets.md) | Secrets and their audience: sops-nix, the operator and machine identities, enrolment and revocation |
| [tern-workspace.md](tern-workspace.md) | Private Tern workspace and desktop settings: service ownership, device enrollment, verification and recovery |
| [agent-tools.md](agent-tools.md) | Plain OMP, declared settings, shared authentication, bundled agents, and skills |
| [`tui-visual-verification`](../modules/home/agents/skills/tui-visual-verification/SKILL.md) | Headless TUI verification — character-exact geometry, data-dependent responsive contracts, and conditional pixel inspection |
| [agent-security.md](agent-security.md) | Plain OMP's authority and precautions for untrusted repositories |
| [shell.md](shell.md) | The interactive shell surface (a launcher, not a dev environment) |
| [codex-state.md](codex-state.md) | Codex mutable configuration and the one-time defaults seed |
| [adr/](adr/README.md) | Architecture decision records — the *why* behind the conventions above |

The topic docs above describe how each area works; the [ADRs](adr/README.md)
record why the boundaries and conventions exist. When a doc explains a choice
that had real alternatives, it links to the ADR rather than re-arguing it.

## Adding a machine

[day-to-day.md](day-to-day.md#adding-a-machine) has the registration and
activation flow and points to the installer for each platform.
The documentation above is intended to be sufficient without chat history.
