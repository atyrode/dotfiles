---
name: tyrode-notify
description: Centralize Discord alerts, monitoring notifications, and webhooks across tyrode-dev projects through admin.tyrode.dev using notify:plug and deploy the admin service with admin:deploy. Use whenever adding alerts, pings, error/deployment webhooks, monitoring DMs, or updating tyrode-admin.
---

# Centralized Notifications (`admin.tyrode.dev`)

All operator DMs and alerts across `tyrode-dev` projects route through one centralized transport hosted on `tyrode-admin` (`https://admin.tyrode.dev`) in `tyrode-dev/website` (`admin/`).

Never create a separate Discord bot, Discord webhook, or parallel alerting channel for a project. Plug each producer into the shared ingest API instead.

## 1. Plugging a Project Into Ingest (`bun run notify:plug`)

Run from a clean clone of `tyrode-dev/website` (`admin/`) after checking permissions for the target environment:

```sh
# Always preview first (no keys minted, no remote or file writes):
bun run notify:plug --key-id <id> --host <host> --target <target> --dry-run

# Apply, restart tyrode-admin, provision target secrets, and send one test DM:
bun run notify:plug --key-id <id> --host <host> --target <target>
```

Supported `--target` destinations:

- `clever:<app-id-name-or-alias>` — Reads the target app's existing Clever Cloud env, merges `TYRODE_NOTIFY_*` safely, and pushes via `clever env import --json` over `stdin` (never passes private keys in `argv`; does not restart the target app).
- `gh:<owner/repo>` or `gh:<owner/repo>:<env>` — Writes `TYRODE_NOTIFY_*` via `gh secret set` `stdin`.
- `file:<path>` — Creates any missing parent subdirectories with mode `0700` and atomically writes a `0600` env file (`O_EXCL` + rename) without touching permissions of pre-existing ancestors such as `/tmp` or `$HOME`.

Useful options:

- `--replace` — Rotate an existing `--key-id` in place instead of failing on duplicate IDs.
- `--no-restart` — Skip restarting `tyrode-admin` (and polling `/api/health`) after updating `NOTIFY_INGEST_PUBLIC_KEYS`.
- `--no-test` — Skip sending the signed one-shot `notify.plug-verify` confirmation DM.
- `--min-schema <n>` — Minimum payload schema for the registered key (default `1`).

## 2. Producer Signing & Payload Contract (`socle.ingest/v1`)

Target environments receive three variables:

- `TYRODE_NOTIFY_URL` (`https://admin.tyrode.dev/api/notify/ingest`)
- `TYRODE_NOTIFY_KEY_ID` (`^[a-z0-9-]{1,32}$`)
- `TYRODE_NOTIFY_PRIVATE_KEY` (base64 Ed25519 PKCS#8 DER; never log or print)

Request format:

- Method: `POST` with `content-type: application/json` and exact `content-length` (avoid chunked transfer encoding).
- Signature input: `socle.ingest/v1\n<url>\n<keyId>\n<unixTimestampSeconds>\n` concatenated with the raw UTF-8 JSON body bytes, signed with Ed25519 and base64-encoded.
- Headers:
  - `x-socle-key`: `<keyId>`
  - `x-socle-timestamp`: `<unixTimestampSeconds>` (strictly increasing per key on retries to avoid `409` replay rejection)
  - `x-socle-signature`: `<base64Ed25519Signature>`
- JSON body:

```json
{
  "schema": 1,
  "messages": [
    {
      "kind": "notify.example",
      "dedupeKey": "unique-idempotent-key",
      "class": "immediate",
      "severity": "info",
      "title": "Short title",
      "lines": ["Line 1", "Line 2"],
      "link": { "label": "Inspect", "url": "https://example.invalid/path" }
    }
  ]
}
```

Payload constraints enforced by the server:

- `class`: `"immediate"` or `"digest"`.
- `severity`: `"info"`, `"warning"`, or `"critical"`.
- `title` (`<= 80` code points) and up to 3 `lines` (`<= 200` code points each) must be non-empty, trimmed, NFC-normalized plain text with **no** `<`, `>`, or Unicode control/format/line-separator characters (`422` otherwise).
- `link.url` (optional) must be `https://` without embedded credentials, `<= 512` characters.

## 3. Deploying `tyrode-admin` (`bun run admin:deploy`)

When deploying changes to `tyrode-admin` (with explicit operator authorization, from a clean `main` clone of `tyrode-dev/website` in `admin/`):

```sh
# Preview preflight and deploy plan:
bun run admin:deploy --dry-run

# Full install, stage:landing, typecheck, build, test, socle check, package, deploy, and edge health check:
bun run admin:deploy
```

Options:

- `--browser-checks` — Run Chromium suites during `bun run check` (`FLEET_BROWSER=1 LANDING_EDITOR_BROWSER=1`).
- `--with-discord-diagnostic` — Bundle the commit-named Discord diagnostic helper (requires a clean tracked tree).
- `--skip-install`, `--allow-branch`, `--allow-dirty` — Escape hatches for local/non-standard runs (`--allow-dirty` is refused with `--with-discord-diagnostic`).

See `admin/RUNBOOK.md` (§2, §16, §17) and `admin/README.md` in `tyrode-dev/website` for the full operator runbook and boundary rules.
