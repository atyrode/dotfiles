import { expect, test } from "bun:test";
import { pickQuestionText, questionText } from "./collect.ts";

test("(a) ignores trailing disclaimer in the same <p>", async () => {
  const html = `
    <p>Approve the deployment of v1.2? This does not approve deployment.</p>
  `;
  expect(await questionText(html)).toBe("Approve the deployment of v1.2?");
});

test("(a) ignores separate disclaimer <p> mentioning deployment approval", async () => {
  const html = `
    <h2>Question</h2>
    <p>Should we ship release v1.2 to staging?</p>
    <p>This does not approve deployment.</p>
  `;
  expect(await questionText(html)).toBe("Should we ship release v1.2 to staging?");

  const releaseApprovalDisclaimer = `
    <p>Should we ship v1.2 to staging?</p>
    <p>This does not grant deployment approval.</p>
  `;
  expect(await questionText(releaseApprovalDisclaimer)).toBe("Should we ship v1.2 to staging?");
});

test("(a) ignores disclaimer <p> even when it precedes a real question", async () => {
  const html = `
    <p>This does not approve deployment.</p>
    <p>Continue with the database migration?</p>
  `;
  expect(await questionText(html)).toBe("Continue with the database migration?");
});

test("(a) ignores Note:, This is not, This isn't, and This doesn't disclaimers when another sentence exists", async () => {
  expect(await questionText("<p>This is not final. Proceed with v1.2?</p>")).toBe("Proceed with v1.2?");
  expect(await questionText("<p>This isn't a deploy gate. Keep legacy mode?</p>")).toBe("Keep legacy mode?");
  expect(await questionText("<p>This doesn't approve release. Rotate the key?</p>")).toBe("Rotate the key?");
  expect(await questionText("<p>Rotate the key? Note: staging only.</p>")).toBe("Rotate the key?");
  expect(await questionText("<p>Note: staging only.</p><p>Rotate the key?</p>")).toBe("Rotate the key?");
});

test("(b) returns a question alone", async () => {
  const html = `<legend>Deploy v1.2 to production?</legend>`;
  expect(await questionText(html)).toBe("Deploy v1.2 to production?");
});

test("(c) returns the first sentence when there is no question mark", async () => {
  const html = `<p>Staging checks passed for v1.2. Rollout is ready for review.</p>`;
  expect(await questionText(html)).toBe("Staging checks passed for v1.2.");
});

test("(c) prefers a non-disclaimer heading/sentence over a disclaimer when no question mark exists", async () => {
  const html = `
    <h2>Release v1.2 readiness</h2>
    <p>This does not approve deployment.</p>
  `;
  expect(await questionText(html)).toBe("Release v1.2 readiness");
});

test("(d) keeps only the first question when several question marks appear in one text", async () => {
  const spaced = `<p>Should we deploy v1.2? Should we also notify the channel?</p>`;
  expect(await questionText(spaced)).toBe("Should we deploy v1.2?");

  const adjacent = `<p>Should we deploy v1.2?Should we also notify the channel?</p>`;
  expect(await questionText(adjacent)).toBe("Should we deploy v1.2?");

  const afterContext = `<p>Staging checks passed. Should we deploy v1.2? Notify everyone?</p>`;
  expect(await questionText(afterContext)).toBe("Should we deploy v1.2?");
});

test("(e) preserves the 200-char cap", async () => {
  const longQuestion = `Should we ${"deploy_".repeat(35)}v1.2?`;
  const result = await questionText(`<p>${longQuestion} This does not approve deployment.</p>`);
  expect(result.length).toBe(200);
  expect(result.endsWith("…")).toBe(true);
});

test("keeps generic heading filtering, numeric filtering, and Question in Tern fallback", async () => {
  const filtered = `
    <h1>Question</h1>
    <h2>Decision</h2>
    <h3>Approval</h3>
    <h4>Details</h4>
    <p>12345</p>
    <p>Use the blue-green strategy?</p>
  `;
  expect(await questionText(filtered)).toBe("Use the blue-green strategy?");
  expect(await questionText("<div>No heading or paragraph here</div>")).toBe("Question in Tern");
  expect(await questionText("<p>This does not approve deployment.</p>")).toBe("This does not approve deployment.");
});

test("pickQuestionText prefers direct questions and deploy-approval questions without selecting disclaimers", () => {
  expect(pickQuestionText(["Release approval", "Proceed with v1.2?"])).toBe("Proceed with v1.2?");
  expect(pickQuestionText(["Have you checked CI?", "Confirm deployment approval for v1.2?", "This does not approve deployment."]))
    .toBe("Confirm deployment approval for v1.2?");
});
