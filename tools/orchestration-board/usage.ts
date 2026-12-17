type Window = { label: string; remaining: number | null; reset: string | null; status: string };
type Account = { label: string; asOf: string | null; windows: Window[] };
type Provider = { name: "Anthropic" | "OpenAI" | "Google"; accounts: Account[]; unavailable: boolean };
type Usage = { asOf: string; providers: Provider[] };

type ObjectValue = Record<string, unknown>;
const object = (value: unknown): ObjectValue => value !== null && typeof value === "object" && !Array.isArray(value) ? value as ObjectValue : {};
const array = (value: unknown): unknown[] => Array.isArray(value) ? value : [];
const CACHE_MS = 3 * 60_000;
const TIMEOUT_MS = 15_000;
const MAX_BYTES = 1024 * 1024;

// Neither command output nor errors are logged: both can contain account data.
async function readCommand(args: string[]): Promise<unknown | null> {
  let child: Bun.Subprocess<"ignore", "pipe", "ignore">;
  try {
    child = Bun.spawn(args, { stdin: "ignore", stdout: "pipe", stderr: "ignore" });
  } catch {
    return null;
  }
  const reader = child.stdout.getReader();
  let reading = true;
  const stop = () => {
    try { child.kill("SIGKILL"); } catch { /* Already exited. */ }
    if (reading) void reader.cancel().catch(() => {});
  };
  const work = (async (): Promise<unknown | null> => {
    try {
      const chunks: Uint8Array[] = [];
      let size = 0;
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          size += value.byteLength;
          if (size > MAX_BYTES) { stop(); return null; }
          chunks.push(value);
        }
      } finally {
        reading = false;
        reader.releaseLock();
      }
      if (await child.exited !== 0) return null;
      const bytes = new Uint8Array(size);
      let offset = 0;
      for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
      return JSON.parse(new TextDecoder().decode(bytes));
    } catch {
      stop();
      return null;
    }
  })();
  const deadline = Promise.withResolvers<null>();
  const timer = setTimeout(() => { stop(); deadline.resolve(null); }, TIMEOUT_MS);
  try { return await Promise.race([work, deadline.promise]); }
  finally { clearTimeout(timer); }
}

function iso(value: unknown): string | null {
  if (typeof value !== "string" && typeof value !== "number") return null;
  const time = typeof value === "number" ? value : Date.parse(value);
  if (!Number.isFinite(time)) return null;
  try { return new Date(time).toISOString(); } catch { return null; }
}

function fraction(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 1 ? value : null;
}

function status(value: unknown): string {
  switch (typeof value === "string" ? value.toLowerCase() : "") {
    case "ok": case "available": case "limited": case "exhausted":
    case "warning": case "unavailable": case "error": case "unknown": return (value as string).toLowerCase();
    default: return "unknown";
  }
}

// Only emit fixed vocabulary, not arbitrary labels that could contain identifiers.
function windowLabel(label: unknown, scope: ObjectValue, index: number, gemini = false): string {
  const fields = [label, scope.tier, scope.windowId].filter((v): v is string => typeof v === "string").join(" ").toLowerCase();
  const kind = gemini ? "Gemini" : /\bfable\b/.test(fields) ? "Fable" : scope.shared === true ? "Shared" : scope.shared === false ? "Model-specific" : "Unknown scope";
  const duration = /\b(?:1\s*h(?:our)?|one[ -]?hour)\b/.test(fields) ? "1 h" :
    /\b(?:5\s*h(?:ours?)?|five[ -]?hours?)\b/.test(fields) ? "5 h" :
    /\b(?:7\s*d(?:ays?)?|seven[ -]?days?|week(?:ly)?)\b/.test(fields) ? "7 days" :
    /\b(?:30\s*d(?:ays?)?|thirty[ -]?days?)\b/.test(fields) ? "30 days" :
    /\b(?:24\s*h(?:ours?)?|daily|day)\b/.test(fields) ? "24 h" : null;
  return duration ? `${kind} · ${duration}` : `${kind} · unknown window ${index + 1}`;
}

function ompProvider(name: Provider["name"], reports: unknown[], key: string): Provider {
  const matching = reports.map(object).filter((report) => report.provider === key);
  let hasLimits = false;
  const accounts = matching.map((report, index): Account => {
    const limits = array(report.limits);
    if (limits.length) hasLimits = true;
    const windows = limits.map((item, windowIndex): Window => {
      const limit = object(item);
      return {
        label: windowLabel(limit.label, object(limit.scope), windowIndex),
        remaining: fraction(object(limit.amount).remainingFraction),
        reset: iso(object(limit.window).resetsAt),
        status: status(limit.status),
      };
    });
    if (!windows.length) windows.push({ label: "Unknown window", remaining: null, reset: null, status: "unknown" });
    return { label: `Account ${index + 1}`, asOf: iso(report.fetchedAt), windows };
  });
  return { name, accounts, unavailable: !hasLimits };
}

/** The same vocabulary `omp usage` reports, derived from the remaining fraction because `agy usage` states none. */
export function statusFromRemaining(remaining: number | null): string {
  if (remaining === null) return "unknown";
  if (remaining === 0) return "exhausted";
  if (remaining <= 0.1) return "limited";
  if (remaining <= 0.25) return "warning";
  return "ok";
}

/** Gemini's windows from `agy usage --json`; the "Claude and GPT models" group is not Gemini capacity. */
export function googleProvider(data: unknown, asOf: string | null = null): Provider {
  const groups = array(object(object(object(data).command).data).groups).map(object)
    .filter((group) => group.name === "Gemini Models");
  let hasBuckets = false;
  const accounts = groups.map((group, index): Account => {
    const buckets = array(group.buckets);
    if (buckets.length) hasBuckets = true;
    const windows = buckets.map((item, windowIndex): Window => {
      const bucket = object(item);
      const remaining = fraction(bucket.remaining_fraction);
      return {
        label: windowLabel(bucket.window, {}, windowIndex, true),
        remaining,
        reset: iso(bucket.reset_time),
        status: statusFromRemaining(remaining),
      };
    });
    if (!windows.length) windows.push({ label: "Unknown window", remaining: null, reset: null, status: "unknown" });
    return { label: `Account ${index + 1}`, asOf, windows };
  });
  return { name: "Google", accounts, unavailable: !hasBuckets };
}

let cached: Usage | null = null;
let cachedAt = 0;
let inflight: Promise<Usage> | null = null;

export async function usage(): Promise<Usage> {
  if (inflight) return inflight;
  if (cached && Date.now() - cachedAt < CACHE_MS) return cached;
  inflight = (async () => {
    const [omp, agy] = await Promise.all([
      readCommand(["omp", "usage", "--redact", "--json"]),
      readCommand(["agy", "usage", "--json"]),
    ]);
    const reports = array(object(omp).reports);
    const result: Usage = {
      asOf: new Date().toISOString(),
      providers: [ompProvider("Anthropic", reports, "anthropic"), ompProvider("OpenAI", reports, "openai-codex"), googleProvider(agy, new Date().toISOString())],
    };
    cached = result;
    cachedAt = Date.now();
    return result;
  })().finally(() => { inflight = null; });
  return inflight;
}
