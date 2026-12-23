---
name: autopilot
description: How to act on an autopilot "Waiting:" message and when to hand a project to a `lead` agent. Use when such a message arrives, or when coordinating several lines of work.
---

# Autopilot

## A "Waiting:" message

It states facts: who has waited, for how long, and on what. Each wait is named once. Act on it, then go on. If every open piece needs a result, say in one line which, and wait.

1. **An agent waits for an answer:** give it, or tell the agent how to go on without it.
2. **An agent waits for a result:** give it a piece that does not need that result, or let it end and start again when the result is there.
3. **You wait:** start the next piece that needs nobody. Prepare what will follow the result: the review, the next change, the question to ask.
4. **What it waits for is no longer needed:** stop it.

Do not invent work to look busy. `/waiting` shows the operator the current list, and the Agent Hub shows each agent.

## Leads

Start a `lead` for a line of work that needs several agents. Give it one project, its tracker issue and the limits of what it may decide. It plans, starts up to four helpers of its own and reports decisions to you. Use an ordinary `task` agent for one piece of work: it cannot start agents.
