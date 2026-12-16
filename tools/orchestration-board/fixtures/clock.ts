/** Timestamp helpers shared by the synthesizer, the check and the fixture server. */
import { parisDayBounds } from "../collect.ts";

export const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$/;
export const DATE_ONLY = /^\d{4}-\d{2}-\d{2}$/;
export const DAY_MS = 86_400_000;

/** The one synthetic day every fixture timestamp lives on (the state is generated on it, in the evening). */
export const SYNTHETIC_DAY = "2026-02-10";

/** Serialise `ms` like `like` was: with milliseconds only when `like` had them. */
export function isoLike(ms: number, like: string): string {
  const iso = new Date(ms).toISOString();
  return like.includes(".") ? iso : iso.replace(/\.\d{3}Z$/, "Z");
}

/**
 * Map the timestamps of a fixture state onto the real clock: `generatedAt` becomes `now`. Order is kept and spacing too,
 * except that what happened on the generated Paris day is scaled to fit between today's Paris midnight and `now`,
 * so "merged today" stays true whatever the hour. Dates and release tags are moved to the matching Paris day.
 */
export function rebase<T extends { generatedAt: string }>(state: T, nowMs: number): T {
  const generated = Date.parse(state.generatedAt);
  if (!ISO.test(state.generatedAt)) throw new Error("state has no generatedAt");
  const generatedDay = parisDayBounds(generated).startMs;
  const today = parisDayBounds(nowMs).startMs;
  const span = generated - generatedDay;
  const room = Math.max(nowMs - today, 60_000);
  const scale = room / span;
  const map = (t: number) => {
    if (t > generated) return nowMs + (t - generated);
    if (t >= generatedDay) return today + (t - generatedDay) * scale;
    return today - (generatedDay - t);
  };
  const day = (key: string) => parisDayBounds(map(Date.parse(`${key}T12:00:00Z`))).dateKey;
  const walk = (value: unknown): unknown => {
    if (typeof value === "string") {
      if (ISO.test(value)) return isoLike(Math.round(map(Date.parse(value))), value);
      if (DATE_ONLY.test(value)) return day(value);
      return value.replace(/(?<=\/releases\/tag\/release-)\d{4}-\d{2}-\d{2}/, day);
    }
    if (Array.isArray(value)) return value.map(walk);
    if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, walk(v)]));
    return value;
  };
  return walk(state) as T;
}
