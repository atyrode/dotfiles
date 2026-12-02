# ADR 0007: Explicit, policy-driven generation and store cleanup

- Status: Accepted
- Date: 2026-07-14
- Decision issue: `atyrode/dotfiles#21`

## Context

Home Manager generations, profile generations, build results, and GC roots
accumulate independently, and garbage collection only frees paths once obsolete
roots and generations are removed. Cleanup therefore needs a retention policy and
safeguards. The tempting shortcuts are dangerous: garbage-collecting on every
activation can wipe the rollback window a user depends on; raw
`nix-collect-garbage` has no policy or protection; and granting broad
trusted-user GC privileges widens the trust surface for a routine chore.

## Decision

Cleanup is **explicit and policy-driven**:

- **`nh` is the human-facing backend** for generation inspection, diffs,
  rollback, and cleanup; native `nix` commands are a fallback only for a tested
  platform gap.
- **`atyrode` owns the retention policy and safeguards**: it always keeps the
  current generation and a rollback window, which are provably not selectable for
  deletion.
- **Cleanup never runs as a side effect of `atyrode apply`** — it is a separate,
  dry-run-and-confirmation command.

The verbs and their flags are `atyrode --help`; the rollback story is in
[day-to-day.md](../day-to-day.md#keeping-the-machine-small).

## Consequences

- `atyrode clean` cannot delete the current generation or the configured rollback
  set; a test enforces this so the safety net cannot regress.
- Activation never surprises the operator by reclaiming disk; disk pressure is
  surfaced by diagnostics, not resolved by silent deletion.
- A daily look may record how much a clean would reclaim and a shell may say so
  once it is worth a decision; the notice never collects, so cleanup stays an
  explicit command.
- `atyrode clean` is `nh clean` for the profiles this machine's activation
  owns, with the retention window as arguments: nh removes the generations and
  the GC roots that pinned them and collects the store, and nh's own plan and
  confirmation are the preview. The cleanup nh cannot know about — stale macOS
  app aliases a dropped package leaves behind — is the only work atyrode adds.

## Amendment: unattended servers (2026-12-02)

The decision above stays in force for machines an operator uses: the Mac, the
WSL guest and any other workstation. It does not suit headless NixOS servers
(`dev-01`, `ci-01`), where nobody runs `atyrode clean` and the store and boot
menu otherwise grow without bound.

`modules/nixos/vps.nix` therefore enables upstream `programs.nh.clean` on those
servers: a weekly `nh clean all --keep 10 --keep-since 14d`, which is the same
backend and the same flags `atyrode clean` uses, with server values
(`atyrode clean` defaults to 5 and 30 days), so the rollback window is still
never emptied. `boot.loader.grub.configurationLimit` is 10, no more than
`--keep`, so the boot menu never lists a collected generation.
Collection still never happens as a side effect of `atyrode apply`.
