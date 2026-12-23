// The line under the composer in Tern: the dial as a button, and the agents.
// Tern draws the nodes itself, and a press comes back here.
import { hostname } from "node:os";
import type { ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import { signal } from "@oh-my-pi/pi-tui";
import { jsx } from "@oh-my-pi/pi-tui/jsx-runtime";
import { buttonText, type Line, menuItems } from "./line.ts";

export { nativeRendering } from "@oh-my-pi/pi-tui";

const WIDGET_KEY = "autopilot";

/** `pressed` gets the id of the menu item he chose. */
export function footer(pressed: (id: string) => void) {
  const host = hostname().split(".")[0]!;
  const shown = signal<Line | undefined>(undefined);
  let last: string | undefined;
  const text = (key: string, field: "agents" | "asks", style: string) => jsx("text", {
    hidden: () => !shown()?.[field],
    spans: () => [{ t: shown()?.[field] ?? "", s: style }],
  }, key);

  return {
    /** Changes what the line says. Its nodes stay, so that an open menu stays open. */
    show(next: Line): void {
      const key = JSON.stringify(next);
      if (key === last) return;
      last = key;
      shown.set(next);
    },
    /** Puts the line into this conversation's footer. */
    place(ctx: ExtensionContext): void {
      ctx.ui.setWidget(WIDGET_KEY, () => jsx("row", {
        gap: "sm",
        align: "center",
        wrap: true, // On a phone, what does not fit goes to a second line.
        children: [
          jsx("menu", {
            text: () => { const now = shown(); return now ? buttonText(now) : ""; },
            items: () => { const now = shown(); return now ? menuItems(now, host) : []; },
            caret: true,
            size: "sm",
            onAction: pressed,
          }, "dial"),
          text("agents", "agents", "muted"),
          text("asks", "asks", "warning"),
        ],
      }), { placement: "belowEditor" });
    },
    remove(ctx: ExtensionContext): void {
      ctx.ui.setWidget(WIDGET_KEY, undefined);
    },
  };
}
