// Limits on agents that start agents. `task.maxRecursionDepth: 2` gives every
// subagent the task tool, and `task.maxConcurrency` counts per session.
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export const LEAD = "lead";
export const HELPERS_PER_LEAD = 4;

export function limitSpawns(pi: ExtensionAPI): void {
  const helpers = new Set<string>();
  let starting = 0;

  pi.events.on("task:subagent:lifecycle", (data) => {
    const { id, status } = data as { id: string; status: string };
    if (status !== "started") helpers.delete(id);
    else if (!helpers.has(id)) {
      helpers.add(id);
      starting = Math.max(0, starting - 1);
    }
  });
  // A helper refused or failed before it started must not hold a place for good.
  pi.on("agent_end", () => { starting = 0; });

  pi.on("before_subagent_spawn", (_event, ctx) => {
    if (ctx.agent.kind === "main") return;
    if (ctx.agent.name !== LEAD) {
      return { block: true, reason: "Only the main agent and a lead start agents. Do the work yourself, or tell your orchestrator what could run in parallel." };
    }
    if (helpers.size + starting >= HELPERS_PER_LEAD) {
      return { block: true, reason: `A lead has at most ${HELPERS_PER_LEAD} helpers at once. Start this one when another has finished.` };
    }
    starting += 1;
  });
}
