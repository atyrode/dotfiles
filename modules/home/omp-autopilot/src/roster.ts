// What OMP itself knows of every agent, also of one that started before the
// plugin: its status, the tools it is running and whether it waits for him.
import type { AgentRef, AgentRegistry } from "@oh-my-pi/pi-coding-agent";

export type Activity = "working" | "waiting" | "unknown";

export interface Roster {
  /** Every agent that still has something to do, the main session aside. */
  agents: { ref: AgentRef; activity: Activity }[];
  /** How many forms and approvals are open and wait for the operator. */
  asks: number;
}

// OMP holds an agent on this id while a dialog of it waits for the operator.
const OPERATOR = "@user";

/** What an agent does now, or undefined when it has nothing left to do. */
function activity(ref: AgentRef): Activity | undefined {
  const { status, session } = ref;
  if (status === "parked" || status === "aborted") return;
  if (!session) {
    if (status !== "running") return;
    return ref.runsElsewhere ? "unknown" : "working"; // It is being started.
  }
  // An idle agent with a job, a service or an agent of its own waits for it.
  if (status === "idle") return session.hasPendingWake ? "waiting" : undefined;
  const { pendingToolCalls, messages } = session.agent.state;
  // A run without a tool or a request in flight is paused until its background work reports.
  if (pendingToolCalls.size === 0) return session.isStreaming ? "working" : "waiting";
  let waits = 0;
  for (let i = messages.length - 1; i >= 0 && waits < pendingToolCalls.size; i--) {
    const message = messages[i]!;
    if (message.role !== "assistant") continue;
    for (const block of message.content) {
      if (block.type !== "toolCall" || !pendingToolCalls.has(block.id)) continue;
      if (block.name !== "wait") return "working";
      waits += 1;
    }
  }
  return waits === pendingToolCalls.size ? "waiting" : "working";
}

export function readRoster(registry: Pick<AgentRegistry, "list" | "awaits">): Roster {
  const roster: Roster = { agents: [], asks: 0 };
  for (const ref of registry.list()) {
    if (ref.kind === "advisor") continue;
    const asks = registry.awaits.blockedVia(ref.id, OPERATOR, 0)?.length === 0;
    if (asks) roster.asks += 1;
    if (ref.kind === "main") continue;
    const now = activity(ref);
    if (now) roster.agents.push({ ref, activity: asks ? "waiting" : now });
  }
  return roster;
}
