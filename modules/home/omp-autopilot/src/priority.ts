// Commands that OMP starts run behind OMP itself, so that the chat stays quick
// while agents build and test. OMP has no setting for this, and its shell runs
// inside its own process, so a command cannot be wrapped in `nice`.
import { readdirSync, readFileSync } from "node:fs";
import { getPriority, setPriority } from "node:os";

const BEHIND = 10;

/** The processes that the threads of `pid` started, on Linux. */
function children(pid: number): number[] {
  const found: number[] = [];
  try {
    for (const thread of readdirSync(`/proc/${pid}/task`)) {
      try {
        const listed = readFileSync(`/proc/${pid}/task/${thread}/children`, "utf8");
        for (const child of listed.split(" ")) if (child) found.push(Number(child));
      } catch {
        // The thread ended.
      }
    }
  } catch {
    // The process ended, or this is not Linux.
  }
  return found;
}

/** Lowers every command that is not yet behind `pid`. What such a command starts later inherits it. */
export function lowerCommands(pid = process.pid): void {
  for (const child of children(pid)) {
    try {
      if (getPriority(child) >= BEHIND) continue;
      setPriority(child, BEHIND);
    } catch {
      continue; // It ended, or it belongs to another user.
    }
    lowerCommands(child);
  }
}
