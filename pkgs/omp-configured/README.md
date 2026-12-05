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

The launcher prepends a `gh` shim to OMP's PATH, not the operator's login
shell. For myParcelle calls it uses that repository's quota-guarded launcher,
`scripts/ci/bin/gh`, from the archived main revision under
`$XDG_DATA_HOME/atyrode/gh-guard/current` (default
`~/.local/share/atyrode/gh-guard/current`). Home Manager configures the
15-minute `atyrode-gh-guard-sync` user timer on dev-01 only. An explicit
`-R` or `--repo` selecting another repository goes straight to the real `gh`,
as do `gh auth` and calls without a usable launcher or pinned `bun`. A
foreign `gh api repos/...` path alone does not select another repository:
without a repository override, the shim can fall back to the checkout's
origin and route the call through the guard. The shim lives under `libexec/`,
not in a profile `bin`. It provides quota routing, not myParcelle's merge
policy.

## `git` for agents

The same PATH directory provides a `git` shim. In OMP tool shells (where
`OMP_BASH_SESSION` or `OMPCODE` is set), it refuses recognized mutating commands
when Git resolves the target as the operator's `$HOME/myParcelle` checkout.
Linked worktrees elsewhere are not protected by that checkout check. In OMP
tool shells in any repository, it also refuses commit or push with `--no-verify`
(including abbreviations it recognizes) and commit with `-n` as an option.
`push -n` is a dry run, not a hook bypass. These are guards against accidents,
not a sandbox or a complete enforcement of the written hook rule.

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
