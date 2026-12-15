#!/usr/bin/env bun
/**
 * A private org GitHub Project "<repository> lanes (prototype)".
 *
 *   bun project.ts            dry run (default): reads GitHub, prints what would be created
 *   bun project.ts --apply    creates the project, its fields and its items
 *
 * Fields: "Lane" (single select, one option per lane:* label) and "State"
 * (draft, ready, approved, changes, blocked, open). Items: every open PR and
 * issue of the repository (ORCH_REPO) that carries a lane:* label. State comes from
 * the state.json that refresh.ts and serve.ts write when it knows the item
 * (manifests add "blocked"), else from GitHub (draft / review decision; issues are "open").
 *
 * --apply needs the `project` token scope, which the agents' broker refuses
 * (createProjectV2 is not allowed for agents). Run it as the operator after
 *     gh auth refresh -s project
 * It is idempotent: it reuses the project when its title exists and skips
 * items already in it.
 *
 * GitHub's API cannot create views. After --apply, add the board by hand
 * (a minute): "+ New view" -> Board -> Group by "Lane" -> Column field "State".
 */
import { existsSync } from "node:fs";
import { join } from "node:path";
import { DEFAULT_OUT, REPO } from "../collect.ts";
import type { State } from "../refresh.ts";

const [OWNER, NAME] = REPO.split("/");
const TITLE = `${NAME} lanes (prototype)`;
const STATE_FILE = join(DEFAULT_OUT, "state.json");
const STATES = ["draft", "ready", "approved", "changes", "blocked", "open"];
const apply = process.argv.includes("--apply");

interface Label { name: string }
interface Raw { id: string; number: number; title: string; url: string; labels: Label[]; isDraft?: boolean; reviewDecision?: string }
interface Row { id: string; kind: "pr" | "issue"; number: number; title: string; url: string; lane: string; state: string }

async function gh(...args: string[]): Promise<string> {
  const p = Bun.spawn(["gh", ...args], { stdout: "pipe", stderr: "pipe" });
  const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  if (code !== 0) throw new Error(`gh ${args.slice(0, 3).join(" ")} failed: ${err.trim().slice(0, 300)}`);
  return out;
}

const snapshot = new Map<string, string>();
if (existsSync(STATE_FILE)) {
  const snap = (await Bun.file(STATE_FILE).json()) as State; // written by refresh.ts
  for (const i of snap.items) snapshot.set(`${i.kind}:${i.number}`, i.state);
}

const rows: Row[] = [];
for (const kind of ["pr", "issue"] as const) {
  const fields = kind === "pr" ? "id,number,title,url,labels,isDraft,reviewDecision" : "id,number,title,url,labels";
  const raw = JSON.parse(await gh(kind, "list", "-R", REPO, "--state", "open", "--limit", "1000", "--json", fields)) as Raw[];
  for (const r of raw) {
    const lanes = r.labels.map((l) => l.name).filter((n) => n.startsWith("lane:"));
    if (!lanes.length) continue;
    if (lanes.length > 1) console.warn(`#${r.number} has several lane labels (${lanes.join(", ")}); using ${lanes[0]}`);
    const derived =
      kind === "issue" ? "open" : r.isDraft ? "draft" : r.reviewDecision === "APPROVED" ? "approved" : r.reviewDecision === "CHANGES_REQUESTED" ? "changes" : "ready";
    const known = snapshot.get(`${kind}:${r.number}`);
    const state = known && STATES.includes(known) ? known : derived;
    rows.push({ id: r.id, kind, number: r.number, title: r.title, url: r.url, lane: lanes[0].slice(5), state });
  }
}
const lanes = [...new Set(rows.map((r) => r.lane))].sort();
console.log(`${rows.length} items with a lane:* label (${rows.filter((r) => r.kind === "pr").length} PRs, ${rows.filter((r) => r.kind === "issue").length} issues)`);
console.log("lane".padEnd(10) + STATES.map((s) => s.padStart(9)).join(""));
for (const lane of lanes) {
  console.log(lane.padEnd(10) + STATES.map((s) => String(rows.filter((r) => r.lane === lane && r.state === s).length).padStart(9)).join(""));
}
if (!apply) {
  console.log(`\ndry run: nothing created. To create "${TITLE}" (private) run, as the operator:\n  gh auth refresh -s project\n  bun ${process.argv[1]} --apply`);
  process.exit(0);
}

// ── apply ──
interface ProjectRef { number: number; id: string; title: string }
const listed = JSON.parse(await gh("project", "list", "--owner", OWNER, "--format", "json", "--limit", "100")) as { projects: ProjectRef[] };
let project = listed.projects.find((p) => p.title === TITLE);
if (!project) {
  project = JSON.parse(await gh("project", "create", "--owner", OWNER, "--title", TITLE, "--format", "json")) as ProjectRef;
  console.log(`created project #${project.number}`);
}
const n = String(project.number);
await gh("project", "edit", n, "--owner", OWNER, "--visibility", "PRIVATE");
await gh("project", "edit", n, "--owner", OWNER, "--description", `Prototype: lanes of the ${NAME} orchestration (lane:* labels). Generated, safe to delete.`);

interface FieldDef { id: string; name: string; options?: { id: string; name: string }[] }
const readFields = async () => (JSON.parse(await gh("project", "field-list", n, "--owner", OWNER, "--format", "json")) as { fields: FieldDef[] }).fields;
let fields = await readFields();
for (const [name, options] of [["Lane", lanes], ["State", STATES]] as [string, string[]][]) {
  if (!fields.some((f) => f.name === name)) {
    await gh("project", "field-create", n, "--owner", OWNER, "--name", name, "--data-type", "SINGLE_SELECT", "--single-select-options", options.join(","));
  }
}
fields = await readFields();
const field = (name: string) => {
  const f = fields.find((x) => x.name === name);
  if (!f?.options) throw new Error(`field ${name} missing`);
  return f as Required<FieldDef>;
};
const laneField = field("Lane"), stateField = field("State");
const option = (f: Required<FieldDef>, name: string) => {
  const o = f.options.find((x) => x.name === name);
  if (!o) throw new Error(`option ${name} missing on ${f.name}`);
  return o.id;
};

// items already in the project (by content id), so a second run only adds what is new
interface ItemsReply { data: { node: { items: { nodes: { id: string; content: { id: string } | null }[]; pageInfo: { hasNextPage: boolean; endCursor: string } } } } }
const present = new Map<string, string>();
for (let after = ""; ; ) {
  const q = `query($p:ID!,$a:String){node(id:$p){...on ProjectV2{items(first:100,after:$a){nodes{id content{...on PullRequest{id} ...on Issue{id}}} pageInfo{hasNextPage endCursor}}}}}`;
  const r = JSON.parse(await gh("api", "graphql", "-f", `query=${q}`, "-F", `p=${project.id}`, ...(after ? ["-f", `a=${after}`] : []))) as ItemsReply;
  for (const it of r.data.node.items.nodes) if (it.content) present.set(it.content.id, it.id);
  if (!r.data.node.items.pageInfo.hasNextPage) break;
  after = r.data.node.items.pageInfo.endCursor;
}

const BATCH = 20;
const itemIds = new Map<string, string>(); // content id -> project item id
for (const r of rows) if (present.has(r.id)) itemIds.set(r.id, present.get(r.id)!);
const todo = rows.filter((r) => !itemIds.has(r.id));
for (let i = 0; i < todo.length; i += BATCH) {
  const chunk = todo.slice(i, i + BATCH);
  const q = `mutation{${chunk.map((r, k) => `a${k}:addProjectV2ItemById(input:{projectId:"${project!.id}",contentId:"${r.id}"}){item{id}}`).join(" ")}}`;
  const out = JSON.parse(await gh("api", "graphql", "-f", `query=${q}`)) as { data: Record<string, { item: { id: string } }> };
  chunk.forEach((r, k) => itemIds.set(r.id, out.data[`a${k}`].item.id));
  console.log(`added ${Math.min(i + BATCH, todo.length)}/${todo.length}`);
}
for (let i = 0; i < rows.length; i += BATCH / 2) {
  const chunk = rows.slice(i, i + BATCH / 2);
  const set = (k: string, r: Row, f: Required<FieldDef>, v: string) =>
    `${k}:updateProjectV2ItemFieldValue(input:{projectId:"${project!.id}",itemId:"${itemIds.get(r.id)}",fieldId:"${f.id}",value:{singleSelectOptionId:"${option(f, v)}"}}){projectV2Item{id}}`;
  const q = `mutation{${chunk.map((r, k) => `${set(`l${k}`, r, laneField, r.lane)} ${set(`s${k}`, r, stateField, r.state)}`).join(" ")}}`;
  await gh("api", "graphql", "-f", `query=${q}`);
}
console.log(`done: https://github.com/orgs/${OWNER}/projects/${project.number}\nnext: + New view -> Board -> Group by Lane, Column field State`);
