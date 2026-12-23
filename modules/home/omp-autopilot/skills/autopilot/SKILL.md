---
name: autopilot
description: How to act on an autopilot "Waiting:" message or a check for lost requests, what to do when the operator writes while away, and when to hand a project to a `lead` agent. Use when one of these arrives, or when coordinating several lines of work.
---

# Autopilot

## A "Waiting:" message

It states facts: who has waited, for how long, and on what. Each wait is named once. Act on it, then go on. If every open piece needs a result, say in one line which, and wait.

1. **An agent waits for nothing:** it has no job and no open question, so nothing ends its wait. Wake it with a message.
2. **An agent waits for an answer:** give it, or tell the agent how to go on without it.
3. **An agent waits for a result:** give it a piece that does not need that result, or let it end and start again when the result is there.
4. **You wait:** start the next piece that needs nobody. Prepare what will follow the result: the review, the next change, the question to ask.
5. **What it waits for is no longer needed:** stop it.

Do not invent work to look busy. `/waiting` shows the operator the current list, and the Agent Hub shows each agent.

## Before you wait

First the command or the agent, then `wait` in the next step. A `wait` begun in the same step starts before the job exists: it finds nothing and blocks on a message, although the command may be long done.

## A check that no request was lost

Go through every numbered item and compare it with what the list says you wrote, not with your memory. Do not call the check complete while the list says that something is missing.

## He writes while away

Writing to you, answering a form or sending a picture does not end away; only the dial does. Answer and act on what he says.

If he says that he is available, that is worth one round: send one form, once, with what frees the most work. Act on his answer, then go on as away: no other form until he offers again or types `/here`, unless something is urgent or nothing else can move without him. Why: he had a moment, not an hour, and an open form looks like an agent that waits for him.

## Leads

Start a `lead` for a line of work that needs several agents. Give it one project, its tracker issue and the limits of what it may decide. It plans, starts up to four helpers of its own and reports decisions to you. Use an ordinary `task` agent for one piece of work: it cannot start agents.
