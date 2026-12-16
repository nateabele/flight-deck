import { UUID } from "./keys.ts";
import { Refusal } from "./refusal.ts";

export const MAX_META_BYTES = 64 * 1024;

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

/** One word, so a version cannot carry a sentence into the email or to an agent that reads it. */
const VERSION = /^[0-9a-z][0-9a-z.+_-]{0,31}$/i;
/** "26.1", or what macOS itself says: "Version 26.1 (Build 25B78)". */
const MACOS = /^(?:macOS |Version )?\d{1,3}(?:\.\d{1,3}){0,2}(?: \((?:Build )?[0-9a-z]{1,12}\))?$/i;

const bad = (field: string, wanted: string): Refusal => new Refusal(400, `meta.${field} must be ${wanted}`);

export const graphemes = new Intl.Segmenter("en", { granularity: "grapheme" });

/** Swift's `count` is graphemes and JavaScript's `length` is UTF-16 units, so a title of emoji that
 *  the app allowed would be refused here if this compared lengths. The 64 KB limit bounds the work. */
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

  const version = (field: string, pattern: RegExp, wanted: string): string => {
    const value = raw[field];
    if (typeof value !== "string" || !pattern.test(value)) throw bad(field, wanted);
    return value;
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
    appVersion: version("appVersion", VERSION, "a version of at most 32 characters, such as 1.4.0"),
    build: version("build", VERSION, "a build of at most 32 characters, such as 812"),
    macOS: version("macOS", MACOS, "a macOS version, such as 26.1"),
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
