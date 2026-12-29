// Notes which stored account signed the latest answer of the chat on screen, so
// that Tern can show the quota of that account: OMP does not publish it. An
// extension of its own, so that sessions that are open when it is installed can
// load it.
import { randomUUID } from "node:crypto";
import { chmodSync, mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

export default function account(pi: ExtensionAPI): void {
  const pane = process.env.TERN_PANE;
  if (!pane || !/^\d+$/.test(pane)) return; // The pane names the file.
  const directory = join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "omp-quota", "panes");
  const file = join(directory, `${pane}.json`);
  let noted: string | undefined; // what this session last wrote
  let asked = false; // a turn of this conversation was prepared here

  // Helpers run in this process, and `omp -p` run by an agent inherits the pane:
  // neither is the chat on screen.
  const onScreen = (ctx: ExtensionContext) => ctx.agent.kind === "main" && ctx.mode === "tui";

  // A failure must not disturb the chat: the bar shows no account, or an old one
  // until the next answer.
  function forget(): void {
    noted = undefined;
    try {
      rmSync(file, { force: true });
    } catch {}
  }

  // Readers see the old file or the new one, never a partial write.
  function note(text: string): void {
    if (text === noted) return;
    const temporary = join(directory, `.${pane}-${randomUUID()}.tmp`);
    try {
      mkdirSync(directory, { recursive: true, mode: 0o700 });
      chmodSync(directory, 0o700);
      writeFileSync(temporary, text, { flag: "wx", mode: 0o600 });
      chmodSync(temporary, 0o600);
      renameSync(temporary, file);
      noted = text;
    } catch {
    } finally {
      try {
        rmSync(temporary, { force: true });
      } catch {}
    }
  }

  // Until its first answer, a conversation has no account, and what an earlier
  // one left for this pane is not its own.
  function reset(_event: unknown, ctx: ExtensionContext): void {
    if (!onScreen(ctx)) return;
    asked = false;
    forget();
  }
  pi.on("session_start", reset);
  pi.on("session_switch", reset);
  pi.on("session_branch", reset);
  pi.on("session_shutdown", reset);

  // A collab guest gets the host's answers, with numbers of the host's accounts,
  // which can be other accounts here. Its own OMP never prepares those turns.
  pi.on("before_agent_start", (_event, ctx) => {
    if (onScreen(ctx)) asked = true;
  });

  // The answer says itself which account signed it. Provider response events
  // would not do: titles, compaction and the advisor raise them too, with the
  // chat's own context, and can use another account. The process id lets Tern
  // ignore what a killed chat left.
  pi.on("message_end", ({ message }, ctx) => {
    if (!asked || message.role !== "assistant" || message.stopReason === "error" || !onScreen(ctx)) return;
    const { provider, credentialId } = message;
    if (credentialId !== undefined) note(`${JSON.stringify({ provider, credentialId, pid: process.pid })}\n`);
    // Answered with a key that OMP does not store, unless it was cut off before it began.
    else if (message.stopReason !== "aborted") forget();
  });
}
