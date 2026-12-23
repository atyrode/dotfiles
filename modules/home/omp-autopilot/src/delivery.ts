// The one place that decides how a message reaches the main agent.
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

type Message = Parameters<ExtensionAPI["sendMessage"]>[0];

export interface Delivery {
  /** Whether a step is running that will read the queue. */
  working(): boolean;
  /**
   * Adds a message at the next step of a running turn, or to an idle session.
   * `wake` starts a turn in an idle one, for the regular check or for a command
   * the operator typed. Returns false when it cannot be sent
   * now: while OMP compacts after a finished run, a queued message would start
   * a turn nobody asked for.
   */
  send(ctx: ExtensionContext, message: Message, wake?: "check" | "operator"): boolean;
}

export function trackDelivery(pi: ExtensionAPI): Delivery {
  let working = false;
  pi.on("turn_start", () => { working = true; });
  pi.on("turn_end", () => { working = false; });
  pi.on("agent_end", () => { working = false; });
  return {
    working: () => working,
    send(ctx, message, wake) {
      if (!working && !ctx.isIdle()) return false;
      // OMP keeps an aside from starting a turn after an interrupt and in plan
      // mode. That is right for the check, not for a command he typed.
      pi.sendMessage(message, working || wake === "check" ? { deliverAs: "aside" } : { triggerTurn: wake === "operator" });
      return true;
    },
  };
}
