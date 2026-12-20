import { createHash } from "node:crypto";
import { readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export type Workers = { activeSubagents?: number; subagents?: { name: string; model?: string }[] };
export const sessionKey = (file: string) => createHash("sha256").update(file).digest("hex");
const file = join(process.env.XDG_RUNTIME_DIR ?? `/run/user/${process.getuid!()}`, "orch-board-workers.json");

// The mesh excludes its reader. An absent parent is unknown, not idle.
export function projectPeers(peers: { sessionFile: string | null; agents: { id: string; status: string; model?: string }[] }[]) {
  const rows: Record<string, Workers> = {};
  for (const { sessionFile, agents } of peers) {
    if (!sessionFile || !Array.isArray(agents)) continue;
    const running = agents.filter(a => a.status === "running");
    const subagents = running.filter(a => /^[\w.-]{1,160}$/.test(a.id)).map(a => ({
      name: a.id, ...(a.model && /^[\w./:@-]{1,128}$/.test(a.model) ? { model: a.model } : {}),
    }));
    rows[sessionKey(sessionFile)] = { activeSubagents: running.length, subagents };
  }
  return rows;
}

export function readWorkers(): Record<string, Workers> {
  try {
    const { at, rows } = JSON.parse(readFileSync(file, "utf8"));
    if (at <= Date.now() && Date.now() - at < 35_000) return rows;
  } catch { /* No OMP publisher active. */ }
  return {};
}

// In an OMP tool shell: cat 'agent://peers?all&json' | bun worker-roster.ts
// Only the projection enters the private runtime directory. No transcript access.
if (import.meta.main) {
  const rows = projectPeers(await Bun.stdin.json());
  const tmp = `${file}.${process.pid}`;
  writeFileSync(tmp, JSON.stringify({ at: Date.now(), rows }), { mode: 0o600 });
  renameSync(tmp, file);
}
