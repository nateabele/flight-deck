// A multipart/form-data reader that never holds more than one network chunk. `request.formData()`
// was rejected: it buffers the whole body and then copies each file out of it, with no limit of its
// own, and the 128 MB a Worker gets is shared by every request in the isolate.

import { Refusal } from "./refusal.ts";

const MAX_HEADER_BYTES = 4096;
const ascii = (text: string): Uint8Array => new TextEncoder().encode(text);
const CRLF = ascii("\r\n");
const BLANK_LINE = ascii("\r\n\r\n");

/** Boyer-Moore-Horspool: it skips most bytes of a bundle instead of testing each one. The comparison
 *  runs forwards so a hostile body stays linear: nothing but the first byte of a delimiter is a CR,
 *  so partial matches cannot overlap. */
export class Needle {
  readonly bytes: Uint8Array;
  readonly #skip: Uint8Array;

  constructor(bytes: Uint8Array) {
    this.bytes = bytes;
    this.#skip = new Uint8Array(256).fill(bytes.length);
    for (let at = 0; at < bytes.length - 1; at++) this.#skip[bytes[at]!] = bytes.length - 1 - at;
  }

  findIn(hay: Uint8Array): number {
    const { bytes } = this;
    const last = bytes.length - 1;
    for (let at = 0; at + last < hay.length; at += this.#skip[hay[at + last]!]!) {
      let matched = 0;
      while (matched <= last && hay[at + matched] === bytes[matched]) matched++;
      if (matched > last) return at;
    }
    return -1;
  }
}

function join(first: Uint8Array, second: Uint8Array): Uint8Array {
  if (first.length === 0) return second;
  const both = new Uint8Array(first.length + second.length);
  both.set(first);
  both.set(second, first.length);
  return both;
}

export function boundaryOf(contentType: string | null): string {
  const match = /^multipart\/form-data\s*;(?:.*;)?\s*boundary=(?:"([^"]{1,70})"|([^\s;"]{1,70}))\s*(?:;|$)/i.exec(contentType ?? "");
  const boundary = match?.[1] ?? match?.[2];
  if (!boundary) throw new Refusal(400, "the body must be multipart/form-data with a boundary");
  return boundary;
}

export type Part = { name: string; data: AsyncGenerator<Uint8Array, void> };

/** Yields each part in order. A part's `data` must be read to its end before the next part is asked
 *  for, and each chunk is only good until the next one. */
export async function* readMultipart(body: ReadableStream<Uint8Array>, boundary: string, maxBytes: number): AsyncGenerator<Part, void> {
  const reader = body.getReader();
  const delimiter = new Needle(ascii(`\r\n--${boundary}`));
  const blankLine = new Needle(BLANK_LINE);
  // The first delimiter has no line break before it; lending it one lets every delimiter look alike.
  let pending: Uint8Array = CRLF;
  let total = 0;

  const more = async (): Promise<void> => {
    const { done, value } = await reader.read();
    if (done) throw new Refusal(400, "the body ended early");
    total += value.byteLength;
    // Counted as it arrives: a chunked upload declares no length, and a declared one is only a claim.
    if (total > maxBytes) throw new Refusal(413, "the report is over 25 MB");
    pending = join(pending, value);
  };

  async function* untilDelimiter(): AsyncGenerator<Uint8Array, void> {
    for (;;) {
      const at = delimiter.findIn(pending);
      if (at >= 0) {
        const data = pending.subarray(0, at);
        pending = pending.subarray(at + delimiter.bytes.length);
        if (data.length > 0) yield data;
        return;
      }
      // The tail may be the start of a delimiter that the next chunk finishes.
      const safe = pending.length - (delimiter.bytes.length - 1);
      if (safe > 0) {
        const data = pending.subarray(0, safe);
        pending = pending.slice(safe);
        yield data;
      }
      await more();
    }
  }

  try {
    for await (const _ of untilDelimiter()); // Anything before the first part is ignored, as MIME says.
    for (;;) {
      while (pending.length < 2) await more();
      if (pending[0] === 0x2d && pending[1] === 0x2d) return;
      if (pending[0] !== CRLF[0] || pending[1] !== CRLF[1]) throw new Refusal(400, "the body is not valid multipart");

      let end: number;
      while ((end = blankLine.findIn(pending)) < 0) {
        if (pending.length > MAX_HEADER_BYTES) throw new Refusal(400, "a part's headers are too long");
        await more();
      }
      const headers = new TextDecoder().decode(pending.subarray(0, end));
      const name = /\r\ncontent-disposition:\s*form-data\s*;(?:[^\r\n]*;)?\s*name="?([^"\r\n;]*)/i.exec(headers)?.[1] ?? "";
      pending = pending.subarray(end + BLANK_LINE.length);
      // An empty part's closing delimiter begins with the line break that ended its headers.
      if (pending.length < delimiter.bytes.length) pending = pending.slice();

      const data = untilDelimiter();
      yield { name, data };
      for await (const _ of data); // Whatever the caller left.
    }
  } finally {
    reader.releaseLock();
  }
}

/** Reads the rest of a body that has already been answered for. A response sent while the sender is
 *  still writing reaches them as a reset connection, so the app would show a network error instead
 *  of "too large", "too many" or a retry's 200. Bounded, because the sender decides how much there is. */
export async function discard(body: ReadableStream<Uint8Array> | null, maxBytes: number): Promise<void> {
  if (!body) return;
  const reader = body.getReader();
  try {
    for (let total = 0; total < maxBytes; ) {
      const { done, value } = await reader.read();
      if (done) return;
      total += value.byteLength;
    }
    reader.cancel().catch(() => {});
  } catch {
    // They hung up: there is nobody left to answer.
  }
}

export async function collect(data: AsyncGenerator<Uint8Array, void>, limit: number, tooLong: string): Promise<Uint8Array> {
  const chunks: Uint8Array[] = [];
  let length = 0;
  for await (const chunk of data) {
    length += chunk.length;
    if (length > limit) throw new Refusal(413, tooLong);
    chunks.push(chunk.slice());
  }
  const whole = new Uint8Array(length);
  let at = 0;
  for (const chunk of chunks) {
    whole.set(chunk, at);
    at += chunk.length;
  }
  return whole;
}
