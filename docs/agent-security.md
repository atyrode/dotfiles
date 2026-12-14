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
instructions carry this rule. The declared OMP `bash.patterns` deny matches even
in `yolo` approval mode:

- `--no-veri` text (including `--no-verify`) following `git `.
- `-n`, `-an`, `-sn`, `-qn`, `-vn`, `-asn`, or `-san` prefixes immediately
  after `commit ` following `git `, including when `git` has global options.
- `core.hooksPath` overrides via Git's `-c` family, `git config`, or
  `GIT_CONFIG_*`, in the spellings listed in the declaration, and Git config
  matches for removing or renaming the `[core]` section.

These case-sensitive text globs collapse whitespace, including newlines, and
cannot see shell command boundaries. Short flags separated from `commit` by
other arguments are deliberately not covered: a wildcard there could match
unrelated options such as `git log -n 1` after a normal commit. Globs can still
match harmless text and cannot inspect scripts or commands assembled at runtime.
The written instruction still forbids bypassing hooks even when no glob matches;
denials are a backstop, not containment.

Accepting settings reconciliation in `atyrode apply` replaces the whole
`bash.patterns` list; add durable changes in the declaration rather than
expecting local list edits to survive apply.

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

