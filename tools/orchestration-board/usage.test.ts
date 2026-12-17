import { expect, test } from "bun:test";
import { googleProvider, statusFromRemaining } from "./usage.ts";

// Shape recorded from `agy usage --json`; the numbers and the account-free fields are synthetic.
const agyUsage = {
  conversation_id: "00000000-0000-0000-0000-000000000000",
  status: "SUCCESS",
  response: "",
  duration_seconds: 0.1,
  num_turns: 0,
  usage: { input_tokens: 0, output_tokens: 0, thinking_tokens: 0, cache_read_tokens: 0, total_tokens: 0 },
  command: {
    name: "usage",
    data: {
      description: "Usage",
      groups: [
        {
          name: "Gemini Models",
          description: "",
          buckets: [
            { id: "gemini-weekly", name: "Weekly Limit Remaining", description: "", window: "weekly", remaining_fraction: 0.62, reset_time: "2026-12-20T09:00:00Z" },
            { id: "gemini-5h", name: "Five Hour Limit Remaining", description: "", window: "5h", remaining_fraction: 0.07, reset_time: "2026-12-17T16:30:00Z" },
          ],
        },
        {
          name: "Claude and GPT models",
          description: "",
          buckets: [
            { id: "3p-weekly", name: "Weekly Limit Remaining", description: "", window: "weekly", remaining_fraction: 0.9, reset_time: null },
          ],
        },
      ],
    },
  },
};

test("Gemini's weekly and 5 h windows carry remaining, reset and a derived status", () => {
  const provider = googleProvider(agyUsage, "2026-12-17T14:00:00.000Z");
  expect(provider.name).toBe("Google");
  expect(provider.unavailable).toBe(false);
  expect(provider.accounts).toHaveLength(1);
  expect(provider.accounts[0]!.asOf).toBe("2026-12-17T14:00:00.000Z");
  expect(provider.accounts[0]!.windows).toEqual([
    { label: "Gemini · 7 days", remaining: 0.62, reset: "2026-12-20T09:00:00.000Z", status: "ok" },
    { label: "Gemini · 5 h", remaining: 0.07, reset: "2026-12-17T16:30:00.000Z", status: "limited" },
  ]);
});

test("a Gemini report without Gemini buckets is unavailable, not a calm empty one", () => {
  expect(googleProvider({ command: { data: { groups: [] } } }).unavailable).toBe(true);
  expect(googleProvider(null).accounts).toEqual([]);
});

test("status follows the remaining fraction", () => {
  expect([null, 0, 0.05, 0.1, 0.2, 0.26, 1].map(statusFromRemaining)).toEqual([
    "unknown", "exhausted", "limited", "limited", "warning", "ok", "ok",
  ]);
});
