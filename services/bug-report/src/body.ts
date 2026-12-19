import { Refusal } from "./refusal.ts";

const declaredLength = (request: Request): number => Number(request.headers.get("Content-Length") ?? NaN);

const tooLarge = () => new Refusal(413, "the report is over 2 MB; leave some files out and send it again");

/** The whole body, or a 413 as soon as it is known to be over `maxBytes`. */
export async function readBody(request: Request, maxBytes: number): Promise<Uint8Array> {
  if (!request.body) throw new Refusal(400, "the body is empty");
  const declared = declaredLength(request);
  if (declared > maxBytes) throw tooLarge();
  // HTTP itself holds a body to the length it declares, so this cannot read more, and one native read
  // took 0.4 ms of CPU for 2 MB where a loop over its chunks took 4.5. The plan allows 10 in all.
  if (declared <= maxBytes) return new Uint8Array(await request.arrayBuffer());

  const chunks: Uint8Array[] = [];
  let length = 0;
  const reader = request.body.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      length += value.byteLength;
      if (length > maxBytes) throw tooLarge();
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const whole = new Uint8Array(length);
  let at = 0;
  for (const chunk of chunks) {
    whole.set(chunk, at);
    at += chunk.length;
  }
  return whole;
}

/** Reads the rest of a body that has already been answered for. A response sent while the sender is
 *  still writing reaches them as a reset connection, so the app would show a network error instead
 *  of "too large" or "too many". Bounded, because the sender decides how much there is. */
export async function discard(request: Request, maxBytes: number): Promise<void> {
  if (!request.body || request.bodyUsed) return;
  try {
    if (declaredLength(request) <= maxBytes) return void (await request.arrayBuffer());
    const reader = request.body.getReader();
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
