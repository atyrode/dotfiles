- Private conversations stay private: never quote, paraphrase or narrate them in
  issues, PRs, commits, docs or logs.
- Never bypass Git hooks; fix what they refuse. To find the hooks folder, run
  `git rev-parse --git-path hooks`.
- Stop only jobs you started, by their `proc://` handle. Never use `pkill` or
  `killall`.
- Read the repository's `AGENTS.md` before your first edit, commit or PR.
