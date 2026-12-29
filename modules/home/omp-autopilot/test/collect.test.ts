import { expect, test } from "bun:test";
import type { SessionEntry } from "@oh-my-pi/pi-coding-agent";
import { type Checked, collect, list, older } from "../src/collect.ts";

let next = 0;
const entry = (fields: object) => ({ id: `e${next++}`, parentId: null, timestamp: "", ...fields }) as unknown as SessionEntry;
const wrote = (text: string, attribution = "user") => entry({ type: "message", message: { role: "user", attribution, content: [{ type: "text", text }] } });
const said = (text: string) => entry({ type: "message", message: { role: "assistant", content: [{ type: "text", text }] } });
const relayed = (customType: string, content: string, attribution = "agent") => entry({ type: "custom_message", customType, content, attribution });
const upTo = (through: SessionEntry, seen = through) => ({ through: through.id, seen: seen.id });
const texts = (entries: SessionEntry[], checked?: Checked) => collect(entries, checked).map((item) => item.text.replace(/^He wrote: /, ""));

test("takes what he wrote and leaves relayed messages out", () => {
  expect(texts([
    wrote("fix the map"), said("Done."), relayed("irc:incoming", "from another agent"), relayed("async-result", "a result"),
    relayed("image-attachment", "a picture", "user"), wrote("a wrapped steer", "agent"), wrote("and the legend?"),
  ])).toEqual(["fix the map", "and the legend?"]);
});

test("takes form answers with their notes, and names a form without an answer", () => {
  const asked = (id: string, html: string) => entry({ type: "message", message: { role: "assistant", content: [{ type: "toolCall", id, name: "ask", arguments: { html } }] } });
  const answered = (toolCallId: string, details: object, isError = false) => entry({ type: "message", message: { role: "toolResult", toolName: "ask", toolCallId, details, isError, content: [] } });
  expect(texts([
    asked("a", "<form>…</form>"),
    answered("a", { answers: [{ name: "c", question: "Which colour?", answer: "Blue" }], notes: [{ question: "Which colour?", option: "Blue", text: "darker" }] }),
    asked("b", "<form><p>Release  now?</p><input type='radio'></form>"),
    answered("b", {}, true),
  ])).toEqual(["[form]\nWhich colour?: Blue\nNote on \"Blue\" (Which colour?): darker", "[form without an answer] Release now?"]);
});

test("a compaction hides nothing, /clear does", () => {
  const old = wrote("before");
  expect(texts([old, entry({ type: "compaction", summary: "s" }), wrote("after")])).toEqual(["before", "after"]);
  expect(texts([old, entry({ type: "reset_boundary" }), wrote("after")])).toEqual(["after"]);
  expect(texts([old, entry({ type: "reset_boundary" }), wrote("after")], upTo(old))).toEqual(["after"]);
});

test("starts after the last entry of the previous list, not after the list itself", () => {
  const first = wrote("first");
  expect(texts([first, wrote("while it was queued"), relayed("autopilot-threads", "the list")], upTo(first))).toEqual(["while it was queued"]);
});

test("gives what the agent really wrote after each item", () => {
  const found = list(collect([said("Hello"), wrote("Why is it red?"), wrote("and make it bigger"), said("Bigger now."), said("Anything else?")]), "");
  expect(found?.text).toBe("1. He wrote: Why is it red?\n   You then wrote to him: (nothing before he wrote again)\n\n"
    + "2. He wrote: and make it bigger\n   You then wrote to him: Bigger now.\nAnything else?");
});

test("finds points for him in reports and messages of agents, and leaves the rest out", () => {
  const report = "<task-result id=\"Map\">\nAll tests pass.\nThe colour is for the operator to decide.\n</task-result>";
  const waited = entry({ type: "message", message: { role: "toolResult", toolName: "wait", content: [{ type: "text", text: report }] } });
  expect(texts([relayed("async-result", report), relayed("async-result", "Job done, does it need more?"), relayed("irc:incoming", "message from agent `Roof`:\nThis needs his yes."), waited])).toEqual([
    "Agents reported, possibly for him (whole text: agent://Map):\n- The colour is for the operator to decide.",
    "Agents reported, possibly for him (whole text: agent://Roof):\n- This needs his yes.",
    "Agents reported, possibly for him (whole text: agent://Map):\n- The colour is for the operator to decide.",
  ]);
});

test("an answer belongs to his question, also when a report comes in between", () => {
  const found = list(collect([wrote("Is it safe?"), relayed("async-result", "Needs his approval."), said("Yes, it is.")]), "");
  expect(found?.text).toBe("1. He wrote: Is it safe?\n   You then wrote to him: Yes, it is.\n\n"
    + `2. Agents reported, possibly for him (whole text: history://Main?turns=1):\n- Needs his approval.`);
});

test("gives his words whole, keeps the oldest first and says what is left", () => {
  const entries = Array.from({ length: 20 }, (_, index) => wrote(`${index} ${"x".repeat(5_000)}`));
  const first = list(collect(entries), entries[19].id);
  expect(first?.text).toContain("x".repeat(5_000));
  expect(first?.cut).toEqual([]);
  expect(first!.text.length).toBeLessThan(33_000);
  expect(first!.count + first!.left).toBe(20);
  expect(list(collect(entries, first), "")?.text).toStartWith(`1. He wrote: ${first?.count} `);
  expect(list(collect(entries, upTo(entries[19])), "")).toBeUndefined();
});

test("names every item that is not whole", () => {
  const found = list(collect([wrote("short"), said("x".repeat(3_100)), wrote("y".repeat(24_010))]), "");
  expect(found?.cut).toEqual([1, 2]);
  expect(found?.text).toContain("[cut: 100 characters before this");
  expect(found?.text).toContain("[cut: 10 more characters; read them in history://Main?turns=2]");
});

test("his last item comes again with what the agent wrote after the list was made", () => {
  const asked = wrote("Is it safe?");
  const listed = relayed("autopilot-threads", "the list");
  const done = entry({ type: "custom", customType: "autopilot-threads-done", data: {} });
  expect(list(collect([asked]), asked.id)?.text).toContain("(nothing yet)");
  const late = [asked, said("Yes. I will send you a picture."), listed, said("Checked 1 items."), done];
  expect(list(collect(late, upTo(asked)), "")?.text).toBe("1. (again, for what you wrote since) He wrote: Is it safe?\n   You then wrote to him: Yes. I will send you a picture.");
  // An answer to him after the list arrived is new, the report about the check itself is not, a later message to him is.
  expect(collect([asked, listed, said("The picture comes tomorrow."), said("Checked 1 item."), done], upTo(asked))[0].answer).toBe("The picture comes tomorrow.");
  expect(collect([asked, listed, said("Checked 1 items."), done], upTo(asked))).toEqual([]);
  expect(collect([...late, said("The picture is ready.")], upTo(asked, late[1]))[0].answer).toBe("The picture is ready.");
});

test("a list never moves the mark back", () => {
  const asked = wrote("Is it safe?");
  const report = relayed("irc:incoming", "Needs his yes.");
  expect(list(collect([asked, report, said("Yes.")], upTo(report)), "")?.through).toBe(report.id);
});

test("takes the lines below a heading for him, and leaves job lists out", () => {
  expect(texts([relayed("async-result", "For the operator:\n- colour\n- width\n\nOther work is done.\n- `Map` [task] needs his yes")])[0])
    .toEndWith("- For the operator:\n- - colour\n- - width\n- Other work is done.");
});

test("the first check of a long chat is one list of the newest items, and says what it leaves out", () => {
  const at = (timestamp: string, text: string) => ({ ...wrote(text), timestamp }) as SessionEntry;
  const entries = [at("2026-12-01T00:00:00.000Z", "too old"), ...Array.from({ length: 20 }, (_, index) => at("2026-12-23T00:00:00.000Z", `${index} ${"x".repeat(5_000)}`))];
  const first = list(collect(entries), "", "2026-12-21T00:00:00.000Z");
  expect(first!.count + first!.omitted).toBe(21);
  expect(first?.left).toBe(0);
  expect(first?.through).toBe(entries[20].id);
  expect(first?.text).toContain("He wrote: 19 ");
  expect(list(collect(entries.slice(0, 3)), "", "2026-12-21T00:00:00.000Z")).toMatchObject({ count: 2, omitted: 1, left: 0 });
  expect(list(collect(entries.slice(0, 1)), "", "2026-12-21T00:00:00.000Z")).toBeUndefined();
});

const asks = (id: string, html: string) => entry({ type: "message", message: { role: "assistant", content: [{ type: "toolCall", id, name: "ask", arguments: { html } }] } });
const result = (toolName: string, fields: object, toolCallId = "call") => entry({ type: "message", message: { role: "toolResult", toolName, toolCallId, content: [], ...fields } });

test("finds the form and the turn of what is older than the last check", () => {
  const first = wrote("first");
  const call = asks("late", "<p>Ship it?</p>");
  expect(texts([first, call, result("ask", { details: {} }, "late")], upTo(first, call))).toEqual(["[form without an answer] Ship it?"]);
  const cancelled = result("ask", { details: {} }, "late");
  expect(texts([first, call, cancelled, said("Later.")], upTo(cancelled))).toEqual(["(again, for what you wrote since) He wrote: [form without an answer] Ship it?"]);
  const before = [wrote("one"), said("ok"), wrote("y".repeat(24_010)), said("Done.")];
  expect(texts([...before, said("More.")], upTo(before[2], before[3]))[0]).toContain("read them in history://Main?turns=2]");
});

/** The entries with a count of the message bodies that are read: OMP loads them from disk. */
function counted(entries: SessionEntry[]) {
  const reads = { bodies: 0 };
  const lazy = entries.map((item) => {
    if (item.type !== "message") return item;
    const message = new Proxy(item.message, {
      get(target, key) {
        if (key === "content" || key === "details" || key === "providerPayload") reads.bodies += 1;
        return Reflect.get(target, key);
      },
    });
    return { ...item, message } as SessionEntry;
  });
  return { entries: lazy, reads };
}

test("reads no more bodies for a longer history before the last check", () => {
  const turn = (time: string) => [wrote("do it"), asks("a", "<p>Which?</p>"), result("ask", { details: {} }, "a"),
    result("wait", { content: [{ type: "text", text: "Needs his yes." }] }), said("Done.")]
    .map((item) => ({ ...item, timestamp: time }) as SessionEntry);
  const reads = (turns: number) => {
    const past = Array.from({ length: turns }, () => turn("1")).flat();
    const fresh = turn("2");
    const checked = counted([...past, ...fresh]);
    collect(checked.entries, upTo(past.at(-2)!, past.at(-1)));
    const first = counted([...past, ...fresh]);
    collect(first.entries, undefined, "2");
    older(first.entries, "2");
    return [checked.reads.bodies, first.reads.bodies];
  };
  expect(reads(200)).toEqual(reads(2));
});
