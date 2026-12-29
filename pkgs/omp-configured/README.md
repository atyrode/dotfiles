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
shell, so whatever reaches it is an agent's call. Every call, whatever the
repository (all of them spend one hourly quota), goes through myParcelle's
quota-guarded launcher, `scripts/ci/bin/gh`, from the archived main revision
under `~/.local/share/atyrode/gh-guard/current`. Home Manager configures the
15-minute `atyrode-gh-guard-sync` user timer on dev-01 only (one run at a time,
all its git work, maintenance included, finished inside the run; a lock or
half-written pack that a run cut short left behind is cleared by the next), and
puts a marker in the user's system profile
(`/etc/profiles/per-user/<user>/libexec/atyrode/gh-guard-root`): the shim
holds the policy where the marker is, keyed on the process's account, so a
sandbox that moves `HOME` or `XDG_*` is still guarded. dev-01 builds the shim
with `ghGuardRequired`, so there a missing marker refuses too, and anywhere a
marker it cannot see (broken link, unenterable directory) refuses.

The marker names a tree holding [`agent-guard.bash`](agent-guard.bash), not the
synced guard itself. Every build of the shim reads the marker at each call,
those of sessions already open included, so that file is where a call becomes
an agent's before the guard sees it: it carries the marker on which the guard
asks for the agents' GitHub App credential, and a `gh` configuration with no
stored login (see [Agents' GitHub App](../../docs/secrets.md#agents-github-app)).
On dev-01 `omp` sets that configuration for its whole process tree too. git
transport is unchanged; `gh auth token`, `--show-token` and every other `gh auth` command
are refused. Without a usable launcher or pinned `bun` the shim refuses the
call (exit 75) rather than run the real `gh` unguarded. The guard keeps a floor
for merges, releases, production deploys and the WSL autoscaler and caps each
agent session's reads (myParcelle `docs/workflows/DELIVERY.md` § CI status
relay).

On dev-01 the user's own `gh` (`programs.gh.package`) is the routed `gh`: a
process with one of OMP's markers (`OMP_BASH_SESSION`, `OMPCODE`,
`PI_SESSION_ID`, `PI_SESSION_FILE`), with OMP's launcher directory on `PATH`,
or with `omp` among its ancestors goes through the same shim; the operator's
own shells get the real `gh`. The shim lives under `libexec/`, not in a profile
`bin`. It decides who a call is signed by for tools used as intended; it is not
a sandbox: the operator's login stays readable to the user account.

## `git` for agents

The same PATH directory provides a `git` shim. Whatever reaches it commits
under the agents' App's bot identity, unsigned, also from a process that kept
no `GIT_*` variable (OMP's Python kernel). For an agent's process, one that
carries `OMP_BASH_SESSION`, `OMPCODE` or an `eval` kernel's variables, so OMP
tool shells and what an `eval` cell starts, it refuses recognized mutating
commands when Git resolves the target as the operator's `$HOME/myParcelle`
checkout. Linked worktrees elsewhere are not protected by that checkout check.
For those processes in any repository it also refuses `--no-verify` (including
abbreviations it recognizes) on commit, push, merge, pull, rebase and am, and
commit and am with `-n` as an option. `push -n` is a dry run, not a hook bypass. These
are guards against accidents, not a sandbox or a complete enforcement of the
written hook rule; [agent security](../../docs/agent-security.md#git-hooks) says
what else covers hooks and what nothing covers.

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
