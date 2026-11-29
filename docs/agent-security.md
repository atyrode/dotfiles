# Agent security

Plain `omp` uses native OMP discovery and the operator's writable configuration.
The activation seed supplies trusted-machine defaults, not an enforced security
boundary. It does not sanitize the launch environment, limit which integrations
load, or prevent local and project configuration from changing the effective
settings. The shared auth broker is for trusted clients; its token and connected
accounts should not be exposed to untrusted code.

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

Fix what a hook refuses rather than bypassing it. This is an operator rule,
not a shell-command denylist shipped with plain OMP.

## Limits

OMP task isolation is a worktree/copy-and-patch boundary, not process, kernel,
filesystem, or network isolation. Approval prompts depend on OMP correctly
classifying tool calls; a permitted shell command still has the operating-system
authority of the user running it. Neither secret obfuscation nor copy-on-write
task isolation protects credentials from an executed process with that authority.

