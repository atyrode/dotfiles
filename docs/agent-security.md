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

## Limits

OMP task isolation is a worktree/copy-and-patch boundary, not process, kernel,
filesystem, or network isolation. Approval prompts depend on OMP correctly
classifying tool calls; a permitted shell command still has the operating-system
authority of the user running it. Neither secret obfuscation nor copy-on-write
task isolation protects credentials from an executed process with that authority.

