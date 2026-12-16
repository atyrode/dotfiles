import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { parisDayBounds } from "../collect.ts";
import type { State } from "../refresh.ts";
import { ALLOWED_URLS } from "./allowlist.ts";
import { rebase } from "./clock.ts";

const raw = readFileSync(join(import.meta.dir, "synthetic-state.json"), "utf8");
const state: State = JSON.parse(raw);

describe("synthetic state", () => {
  test("links only to the allowlisted pages and holds no email address", () => {
    const links = raw.match(/\b[a-z][a-z0-9+.-]*:\/\/[^\s"'<>)\]]+/gi) ?? [];
    expect(links.length).toBeGreaterThan(0);
    expect(links.filter((link) => !ALLOWED_URLS.some((pattern) => pattern.test(link)) && !/^agent:\/\/\d+$/.test(link))).toEqual([]);
    expect(raw.match(/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/g) ?? []).toEqual([]);
  });

  test("rebased onto any hour, the board is as fresh as now and today's merges stay today", () => {
    expect(state.board.lanes.some((lane) => lane.landedToday.length > 0)).toBe(true);
    for (const now of ["2026-07-01T22:30:00Z", "2026-07-01T06:00:00Z", "2026-12-16T00:10:00Z", "2026-12-16T14:00:00Z"].map(Date.parse)) {
      const moved = rebase(state, now);
      const today = parisDayBounds(now);
      expect(Date.parse(moved.generatedAt)).toBe(now);
      for (const lane of moved.board.lanes) {
        for (const item of lane.landedToday) {
          const at = Date.parse(item.updatedAt);
          expect(at >= today.startMs && at <= now).toBe(true);
        }
      }
    }
  });
});
