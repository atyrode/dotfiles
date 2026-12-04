# omp-configured — pinned OMP with a plain launcher

`omp-configured` packages [oh-my-pi](https://github.com/can1357/oh-my-pi) (`omp`)
with one `omp` executable and its generated Zsh completion.

## What you get

`omp` runs upstream OMP against its own writable configuration, without
injecting extensions or configuration overlays. The wrapper blocks `omp update`
because Nix owns the binary and otherwise forwards its arguments unchanged.

Agent prompts and routing come from the pinned OMP bundle: task uses `task`,
scout/sonic use `smol`, reviewer uses `slow`, and security-reviewer retains native
inheritance. The launcher does not emit per-agent model overrides.
Existing writable overrides are not owned by settings reconciliation;
review and remove those separately before expecting native routing.

Use `omp --help` and `omp <command> --help` for the pinned upstream command surface.

## `gh` for agents

`omp` puts a `gh` first on the `PATH` of the processes it starts, so agent
shells (never the operator's login shell) reach myParcelle through that
repository's quota-guarded launcher, `scripts/ci/bin/gh`, while every other
repository runs the real `gh` unchanged. The launcher comes from
`~/.local/share/atyrode/gh-guard/current`, an immutable copy of `origin/main`
that the `atyrode-gh-guard-sync` user timer refreshes every 15 minutes (Home
Manager, `agentTools`). Without that copy, without the pinned `bun`, or for
`gh auth`, the real `gh` runs: the guard never costs a call it could not serve.
The shim lives under `libexec/` and is not linked into any profile `bin`.

## `git` for agents

The same agent-only PATH directory carries a `git` (`agent-git.bash`) that, in a shell omp's bash tool started
(`OMP_BASH_SESSION`/`OMPCODE` set), refuses with one line any mutating command (`commit`, `reset`, `checkout`, `switch`,
`stash`, `add`, `rm`, `mv`, `restore`, `clean`, `rebase`, `merge`, `pull`, `push`, `apply`, `cherry-pick`, `revert`, `am`,
`worktree remove|prune|move`, branch renames, and mutating bisect, sparse-checkout and submodule operations) when Git
resolves the target as `$HOME/myParcelle`, the operator's checkout; worktrees elsewhere
(`~/myParcelle-wt/*`) are ordinary repositories. Everywhere it refuses a commit or push that skips the hooks (the long flag, any
unambiguous abbreviation, and `commit -n`, bundled or not; `push -n` is a dry run and stays allowed). Everything else runs the
real `git`. It is a guard against accidents on the agent's PATH, not a sandbox.

## Install it standalone (Nix)

This package is a **flake output**, so it does **not** require the rest of these dotfiles. On
any machine that has Nix and uses `omp`:

```sh
nix profile install github:atyrode/dotfiles#omp-configured
```

This installs `omp` without the dotfiles settings helper or auth broker setup.

Home Manager supervises the shared OMP auth broker on managed machines.
Its supported commands and credential custody remain OMP's.

## In these dotfiles

Normally consumed via the Home-Manager module in
[`../../modules/home/agent-tools/contract.nix`](../../modules/home/agent-tools/contract.nix), which installs the
package. `atyrode apply` separately reconciles declared keys in the writable
machine profile. See [Agent tools](../../docs/agent-tools.md#declared-plain-omp-settings)
for the ownership boundary and standalone commands.
