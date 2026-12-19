export function json(status: number, body: object, headers: Record<string, string> = {}): Response {
  return Response.json(body, { status, headers: { "Cache-Control": "no-store", ...headers } });
}

/** An answer that stores nothing. The message reaches the sender and the log, so it names the field
 *  at fault and never quotes what was in it. */
export class Refusal extends Error {
  readonly status: number;
  readonly retryAfter: number | undefined;

  constructor(status: number, message: string, retryAfter?: number) {
    super(message);
    this.status = status;
    this.retryAfter = retryAfter;
  }

  response(): Response {
    const headers = this.retryAfter === undefined ? undefined : { "Retry-After": String(this.retryAfter) };
    return json(this.status, { error: this.message }, headers);
  }
}
