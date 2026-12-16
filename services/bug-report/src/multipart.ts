// Splits a multipart/form-data body that is already in memory, without copying it. `request.formData()`
// was rejected: it copies each file out, and reads the whole body before anything can limit it.

import { Refusal } from "./refusal.ts";

const MAX_HEADER_BYTES = 4096;
const ascii = (text: string): Uint8Array => new TextEncoder().encode(text);

/** Boyer-Moore-Horspool: it skips most bytes of a bundle instead of testing each one. The comparison
 *  runs forwards so a hostile body stays linear: nothing but the first byte of a delimiter is a CR,
 *  so partial matches cannot overlap. */
class Needle {
  readonly bytes: Uint8Array;
  readonly #skip: Uint8Array;

  constructor(text: string) {
    this.bytes = ascii(text);
    const { length } = this.bytes;
    this.#skip = new Uint8Array(256).fill(length);
    for (let at = 0; at < length - 1; at++) this.#skip[this.bytes[at]!] = length - 1 - at;
  }

  findIn(hay: Uint8Array, from: number, to = hay.length): number {
    const { bytes } = this;
    const last = bytes.length - 1;
    for (let at = from; at + last < to; at += this.#skip[hay[at + last]!]!) {
      let matched = 0;
      while (matched <= last && hay[at + matched] === bytes[matched]) matched++;
      if (matched > last) return at;
    }
    return -1;
  }
}

const BLANK_LINE = new Needle("\r\n\r\n");

export function boundaryOf(contentType: string | null): string {
  const match = /^multipart\/form-data\s*;(?:.*;)?\s*boundary=(?:"([^"]{1,70})"|([^\s;"]{1,70}))\s*(?:;|$)/i.exec(contentType ?? "");
  const boundary = match?.[1] ?? match?.[2];
  if (!boundary) throw new Refusal(400, "the body must be multipart/form-data with a boundary");
  return boundary;
}

export type Part = { name: string; data: Uint8Array };

/** The parts in order, each a view of the body. Refuses more than `most`. */
export function splitParts(body: Uint8Array, boundary: string, most: number): Part[] {
  const delimiter = new Needle(`\r\n--${boundary}`);
  const cutShort = () => new Refusal(400, "the body ended early");
  const parts: Part[] = [];

  // Every delimiter begins with a line break but the first, when nothing comes before it.
  const first = ascii(`--${boundary}`);
  let at = first.length;
  if (!first.every((byte, index) => body[index] === byte)) {
    const found = delimiter.findIn(body, 0);
    if (found < 0) throw cutShort();
    at = found + delimiter.bytes.length;
  }

  for (;;) {
    if (at + 2 > body.length) throw cutShort();
    if (body[at] === 0x2d && body[at + 1] === 0x2d) return parts;
    if (body[at] !== 0x0d || body[at + 1] !== 0x0a) throw new Refusal(400, "the body is not valid multipart");
    if (parts.length === most) throw new Refusal(400, "the body has too many parts");

    const end = BLANK_LINE.findIn(body, at, Math.min(body.length, at + MAX_HEADER_BYTES));
    if (end < 0) throw new Refusal(400, "a part's headers do not end");
    const headers = new TextDecoder().decode(body.subarray(at, end));
    const name = /\r\ncontent-disposition:\s*form-data\s*;(?:[^\r\n]*;)?\s*name="?([^"\r\n;]*)/i.exec(headers)?.[1] ?? "";

    // From two bytes back: the delimiter after an empty part begins with the break that ended its headers.
    const start = end + BLANK_LINE.bytes.length;
    const next = delimiter.findIn(body, start - 2);
    if (next < 0) throw cutShort();
    parts.push({ name, data: body.subarray(start, Math.max(start, next)) });
    at = next + delimiter.bytes.length;
  }
}
