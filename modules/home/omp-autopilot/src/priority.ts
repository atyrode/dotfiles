// Commands that OMP starts run behind OMP itself, so that the chat stays quick
// while agents build and test. OMP has no setting for this, and its shell runs
// inside its own process, so a command cannot be wrapped in `nice`.
import { readdirSync, readFileSync } from "node:fs";
import { getPriority, setPriority } from "node:os";

const BEHIND = 10;

/**
 * Lowers every command below `pid` on Linux; elsewhere there is no /proc and it
 * does nothing. `nice` belongs to a thread there, and a thread passes it on to
 * what it starts, so each pass visits every thread of every command.
 */
export function lowerCommands(pid = process.pid, isCommand = false): void {
  let threads: string[];
  try {
    threads = readdirSync(`/proc/${pid}/task`);
  } catch {
    return; // The process ended.
  }
  for (const thread of threads) {
    let started: string;
    try {
      if (isCommand && getPriority(Number(thread)) < BEHIND) setPriority(Number(thread), BEHIND);
      started = readFileSync(`/proc/${pid}/task/${thread}/children`, "utf8");
    } catch {
      continue; // The thread ended, or it belongs to another user.
    }
    for (const child of started.split(" ")) if (child) lowerCommands(Number(child), true);
  }
}
