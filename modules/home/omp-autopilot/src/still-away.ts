// Writing while away does not end away: only the dial does. The agent hears so
// with each of his messages and answers. An extension of its own, so that
// sessions that are open when it is installed can load it.
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import { readDial } from "./dial.ts";

const STILL_AWAY = "He is still away: writing to you does not end it. Answer and act on what he says. "
  + "If he says that he is available, send one form, once, with what frees the most work. Then go on as away: no other form until he offers again, unless something is urgent or nothing else can move without him.";

export default function stillAway(pi: ExtensionAPI): void {
  let wrote = false; // he sent a message that the agent has not got yet

  // Only what he submits comes here, not notices, results or messages of agents.
  pi.on("input", (event) => {
    const text = event.text.trim();
    // Other commands do not reach the agent. A path at the start is not a command.
    if (text.startsWith("/skill:") || !/^(?:!|\/[^\s/]+(?:\s|$))/.test(text)) wrote = true;
  });
  pi.on("before_agent_start", (_event, ctx) => {
    if (!wrote || ctx.agent.kind !== "main") return;
    wrote = false;
    if (readDial(ctx) === "away") return { message: { customType: "autopilot-still-away", content: STILL_AWAY, display: false } };
  });
  pi.on("tool_result", (event, ctx) => {
    if (event.toolName === "ask" && !event.isError && ctx.agent.kind === "main" && readDial(ctx) === "away") return { additionalContext: STILL_AWAY };
  });
}
