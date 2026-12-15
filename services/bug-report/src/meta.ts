import { UUID } from "./keys.ts";
import { Refusal } from "./refusal.ts";

export const MAX_META_BYTES = 16 * 1024;

const KINDS = ["bug", "struggle"] as const;
const AREAS = ["planning", "tasks", "tabs", "phone", "hosts", "guided", "other"] as const;

export type ReportMeta = {
  v: 1;
  id: string;
  kind: (typeof KINDS)[number];
  area: (typeof AREAS)[number];
  title: string;
  description: string;
  contact: string | null;
  appVersion: string;
  build: string;
  macOS: string;
  sha256: string;
  files: { name: string; bytes: number }[];
};

const bad = (field: string, wanted: string): Refusal => new Refusal(400, `meta.${field} must be ${wanted}`);

const graphemes = new Intl.Segmenter("en", { granularity: "grapheme" });

/** Swift's `count` is graphemes and JavaScript's `length` is UTF-16 units, so a title of emoji that
 *  the app allowed would be refused here if this compared lengths. The 16 KB limit bounds the work. */
function fits(text: string, limit: number): boolean {
  if (text.length <= limit) return true;
  let count = 0;
  for (const _ of graphemes.segment(text)) if (++count > limit) return false;
  return true;
}

/** Returns only the contract's fields: anything else a sender adds is dropped, not stored. The id
 *  and hash come back in small letters, because Swift prints a UUID in capitals; `sentId` is the id
 *  as it was written. */
export function parseMeta(bytes: Uint8Array): { meta: ReportMeta; sentId: string } {
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
  } catch {
    throw new Refusal(400, "meta must be JSON");
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed))
    throw new Refusal(400, "meta must be a JSON object");
  const raw = parsed as Record<string, unknown>;

  const text = (field: string, limit: number): string => {
    const value = raw[field];
    if (typeof value !== "string" || !fits(value, limit)) throw bad(field, `text of at most ${limit} characters`);
    return value;
  };
  const oneOf = <T extends string>(field: string, allowed: readonly T[]): T => {
    const value = raw[field];
    if (!allowed.includes(value as T)) throw bad(field, `one of ${allowed.join(", ")}`);
    return value as T;
  };
  const matching = (field: string, pattern: RegExp, wanted: string): string => {
    const value = raw[field];
    const lower = typeof value === "string" ? value.toLowerCase() : "";
    if (!pattern.test(lower)) throw bad(field, wanted);
    return lower;
  };

  if (raw.v !== 1) throw bad("v", "1");
  const title = text("title", 200);
  if (title.trim() === "") throw bad("title", "filled in");
  if (!Array.isArray(raw.files)) throw bad("files", "a list");

  const meta: ReportMeta = {
    v: 1,
    id: matching("id", UUID, "a UUID"),
    kind: oneOf("kind", KINDS),
    area: oneOf("area", AREAS),
    title,
    description: text("description", 5000),
    // Swift's JSONEncoder leaves a nil optional out, so a missing contact means none.
    contact: raw.contact === undefined || raw.contact === null ? null : text("contact", 200),
    appVersion: text("appVersion", 100),
    build: text("build", 100),
    macOS: text("macOS", 100),
    sha256: matching("sha256", /^[0-9a-f]{64}$/, "64 hex digits"),
    files: raw.files.map((file: unknown) => {
      const { name, bytes } = (file ?? {}) as Record<string, unknown>;
      if (typeof name !== "string" || name === "" || !fits(name, 512))
        throw bad("files", "a list of names of at most 512 characters, with sizes");
      if (!Number.isSafeInteger(bytes) || (bytes as number) < 0)
        throw bad("files", "a list of names with sizes in whole bytes");
      return { name, bytes: bytes as number };
    }),
  };
  return { meta, sentId: raw.id as string };
}
