# Agent security

Plain `omp` uses native OMP discovery and the operator's writable configuration.
`atyrode apply` reconciles declared trusted-machine settings, not an enforced
security boundary. The plain launcher does not sanitize the launch environment,
limit which integrations load, or prevent local and project configuration from
changing the effective settings. The shared auth broker is for trusted clients;
its token and connected accounts should not be exposed to untrusted code.

See [Agent tools](agent-tools.md#security-boundaries) for credential custody and
[ADR 0009](adr/0009-plain-omp-only.md) for the changed boundary.

## Untrusted projects

Do not launch plain `omp` with an unreviewed repository under an account whose
credentials or other state that repository must not reach. Inspect its
instructions, settings, and executable content as data. If an agent must run
against it before it is trusted, use a separately secured environment, such as
a disposable VM, without host credentials, the auth broker token, or sensitive
mounts. Restrict network access to what the work requires. Review patches before
merging them back into the trusted environment.

## Git hooks

Fix what a hook refuses rather than bypassing it. Home Manager's personal
instructions carry this rule. Three layers back it up, none of them complete.

**The agents' `git`.** The `git` that OMP puts first on its agents' `PATH` reads
the actual arguments. It refuses `--no-verify` on `commit`, `push`, `merge`,
`pull`, `rebase` and `am`, and `-n` on `commit`, bundled or not, and it keeps
agents from changing the operator's `~/myParcelle` checkout. It acts for a
process that carries OMP's shell markers or an `eval` kernel's variables, so for
the `bash` tool and for what an `eval` cell starts. It does not look at
`core.hooksPath`.

**Denies in `bash.patterns`.** These match the text of a `bash` command, even in
`yolo` approval mode, and a project's settings cannot loosen them:

- `--no-veri` text (including `--no-verify`) following `git `.
- `-n`, `-an`, `-sn`, `-qn`, `-vn`, `-asn`, or `-san` prefixes immediately
  after `commit ` following `git `, including when `git` has global options.
- `git -c core.hooksPath=…`, `GIT_CONFIG_*` naming it (reads with such a
  variable in front included), and removing or renaming the `[core]` section
  through `git config`.

The globs are case-sensitive, collapse whitespace including newlines, and cannot
see shell command boundaries. Short flags separated from `commit` by other
arguments are deliberately not covered: a wildcard there could match unrelated
options such as `git log -n 1` after a normal commit.

**The `toolInterceptor` rule.** One regular expression over the text of a `bash`
command or an `eval` cell, whatever stands before `git`, argument lists in
Python and JavaScript included. It refuses a `-c`, `--config-env` or
`clone -c` override of `core.hooksPath`, a `git config` that writes or unsets
it, removing or renaming `[core]`, and `GIT_CONFIG_*` naming it. Reading it
passes: `--get`, `get`, `--list`, `git config core.hooksPath`, `git grep` and
`git rev-parse --git-path hooks`. The rule needs no judge model, and declaring it
replaces OMP's judge-backed default rules.

A project's settings can switch the interceptor off. A plain
`git config core.hooksPath <value>` or `--unset`, and every write typed in an
`eval` cell, depend on it.

The text layers can refuse harmless text, also text that quotes a read, such as a
message saying that `git config core.hooksPath` now passes. Write such text with
the `write` or `edit` tool.

Not covered:

- What a script file or a command assembled at runtime does, its
  `core.hooksPath` writes and overrides included.
- A key name broken by quotes (`core."hooksPath"`), or a `$(…)` holding `;`,
  `&` or `|` between `config` and the key.
- A `git` reached around the agents' `PATH`, and a process started by a
  JavaScript worker thread inside a cell, which carries none of the markers.
- `git am -n`.
- OMP's `commit` helper in `eval`: it commits without running `git commit`, so
  `no_verify=True` skips the hooks unrefused.

The written instruction forbids bypassing hooks in all of these too; denials are
a backstop, not containment.

Accepting settings reconciliation in `atyrode apply` replaces the whole
`bash.patterns` and `toolInterceptor.rules` lists; add durable changes in the
declaration rather than expecting local list edits to survive apply.

## Stop-by-name utilities

On a shared machine, `pkill` and `killall` signal every process with a given
name, including jobs owned by unrelated sessions. The same declared
`bash.patterns` list denies them, also in `yolo` mode, whether bare, with
arguments, by an absolute path, or in any shell segment of a larger command
line. A rule matches from the first word of the command or segment, so text
that only mentions the names, such as `echo pkill` or a search for them,
usually still runs. The absolute-path rules are broader than that: `*` spans
spaces, so a command that itself starts with an absolute path and merely
names `/…/pkill` or `/…/killall` (for example `/usr/bin/echo /usr/bin/pkill`)
is refused too. Stop your own job by its exact handle (in OMP,
`proc://<id>/kill`, which is not a `bash` command), never by name or process
ID.

Wrappers that hide the first word (`sudo`, `env`, `bash -c`, `xargs`), other
kill-by-name tools and scripts are not covered: matching them would need
unbounded globs that also match harmless text, and `eval` is outside
`bash.patterns`. Plain `kill` is not matched by these rules, but that does not
make a process ID a way to stop work. The written instruction remains the rule;
the denial is a backstop.

## Limits

OMP task isolation is a worktree/copy-and-patch boundary, not process, kernel,
filesystem, or network isolation. Approval prompts depend on OMP correctly
classifying tool calls; a permitted shell command still has the operating-system
authority of the user running it. Neither secret obfuscation nor copy-on-write
task isolation protects credentials from an executed process with that authority.

