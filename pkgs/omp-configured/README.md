# omp-configured — pinned OMP with a plain launcher

`omp-configured` packages [oh-my-pi](https://github.com/can1357/oh-my-pi) (`omp`)
with one `omp` executable and its generated Zsh completion.

## What you get

`omp` runs upstream OMP against its own writable configuration, without
injecting extensions or configuration overlays. The wrapper blocks `omp update`
because Nix owns the binary. For `--resume` or `--restore` with a session UUID
or prefix, it selects a unique named profile when no state root is explicit;
ambiguous matches require `--profile`. Bare interactive launches (including
`omp --no-session`) supply the current directory to avoid an upstream startup
race.

Agent prompts and routing come from the pinned OMP bundle: task uses `task`,
scout/sonic use `smol`, reviewer uses `slow`, and security-reviewer retains native
inheritance. The launcher does not emit per-agent model overrides.
Existing writable overrides are preserved, not silently migrated by seeding;
review and remove those separately before expecting native routing.

Use `omp --help` and `omp <command> --help` for the pinned upstream command surface.

## Install it standalone (Nix)

This package is a **flake output**, so it does **not** require the rest of these dotfiles. On
any machine that has Nix and uses `omp`:

```sh
nix profile install github:atyrode/dotfiles#omp-configured
```

This installs `omp` without the Home Manager defaults seed or auth broker setup.

Home Manager supervises the shared OMP auth broker on managed machines.
Its supported commands and credential custody remain OMP's.

## In these dotfiles

Normally consumed via the Home-Manager module in
[`../../modules/home/agent-tools/contract.nix`](../../modules/home/agent-tools/contract.nix), which installs the
package and separately seeds the default profile's writable configuration. See
[Agent tools](../../docs/agent-tools.md#seeded-plain-omp-defaults) for the seed's
ownership and review rules.
