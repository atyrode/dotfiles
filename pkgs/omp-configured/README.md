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
shell. Every call, whatever the repository (all of them spend the one token's
hourly quota), goes through myParcelle's quota-guarded launcher,
`scripts/ci/bin/gh`, from the archived main revision under
`~/.local/share/atyrode/gh-guard/current`. Home Manager configures the
15-minute `atyrode-gh-guard-sync` user timer on dev-01 only (one run at a time,
all its git work, maintenance included, finished inside the run; a lock or
half-written pack that a run cut short left behind is cleared by the next), and puts a marker
naming that root in the user's system profile
(`/etc/profiles/per-user/<user>/libexec/atyrode/gh-guard-root`): the shim
holds the policy where the marker is, keyed on the process's account, so a
sandbox that moves `HOME` or `XDG_*` is still guarded. dev-01 builds the shim
with `ghGuardRequired`, so there a missing marker refuses too, and anywhere a
marker it cannot see (broken link, unenterable directory) refuses. This is
quota tooling, not isolation: the guard tree is the user's to write, and a
process that runs the real `gh` itself is not stopped. The guard keeps a
floor for merges, releases, production deploys and the WSL autoscaler and caps
each agent session's reads (myParcelle `docs/workflows/DELIVERY.md` § CI status
relay). Without a usable launcher or pinned `bun` the shim refuses the call
(exit 75) rather than run the real `gh` unguarded. `gh auth git-credential`
always reaches the real `gh`; `gh auth token` and `--show-token` are refused.

On dev-01 the user's own `gh` (`programs.gh.package`) is the routed `gh`: a
process carrying one of OMP's agent markers (`OMP_BASH_SESSION`, `OMPCODE`,
`PI_SESSION_ID`, `PI_SESSION_FILE`) goes through the same shim whatever PATH
its session started with, so an older session or a script resolving `gh`
itself is guarded too; the operator's shells get the real `gh`. The shim lives
under `libexec/`, not in a profile `bin`. It provides quota routing, not
myParcelle's merge policy, and it is not a sandbox: the token stays readable to
the user account.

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
