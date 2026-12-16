import { discard, readBody } from "./body.ts";
import { dayOf, expiryOf, secondsUntilTomorrow } from "./keys.ts";
import type { Outcome } from "./ledger.ts";
import { MAX_META_BYTES, parseMeta } from "./meta.ts";
import { boundaryOf, splitParts } from "./multipart.ts";
import { networkOf } from "./network.ts";
import { Refusal, json } from "./refusal.ts";
import { isClosedTo, mayLogRefusal, remember } from "./today.ts";

export { Ledger } from "./ledger.ts";

const PATH = "/bug-report";
/** "2 MB" read the generous way, so an app that counts in either unit is never refused at the edge.
 *  The ledger holds several at once in memory, so more would mean fewer. */
const MAX_BODY_BYTES = 2 * 1024 * 1024;
const ZIP_MAGIC = [0x50, 0x4b, 0x03, 0x04];

const TWO_PARTS = "the body must be one meta part and then one bundle part";

const PAGE = `Flight Deck sends bug reports to this address.

It does so only when someone approves a report in the app, which lists every file first.
Reports are private and are deleted after 90 days.

https://flightdeckapp.dev
`;

export default {
  async fetch(request, env, ctx): Promise<Response> {
    // The route's wildcard also catches paths like /bug-reports, which belong to the site.
    if (new URL(request.url).pathname !== PATH) return fetch(request);
    if (request.method === "GET")
      return new Response(PAGE, { headers: { "Content-Type": "text/plain; charset=utf-8" } });
    if (request.method !== "POST")
      return json(405, { error: "send reports with POST" }, { Allow: "GET, POST" });
    const response = await receive(request, env, ctx).catch(refusalFor);
    await discard(request, MAX_BODY_BYTES);
    return response;
  },
} satisfies ExportedHandler<Env>;

function refusalFor(error: unknown): Response {
  const log = mayLogRefusal();
  if (error instanceof Refusal) {
    if (log) console.log({ event: "refused", status: error.status, reason: error.message });
    return error.response();
  }
  if (log) console.error({ event: "failed", error: (error as Error)?.name ?? "unknown" });
  return json(503, { error: "the report could not be stored; try again later" }, { "Retry-After": "60" });
}

async function receive(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  // The app sends no Origin. A browser always does on a cross-site POST, and this kind of form needs
  // no preflight, so any page could otherwise send reports from each of its visitors' addresses.
  if (request.headers.has("Origin")) throw new Refusal(400, "reports come from the app, not a web page");

  // Cheapest first: what this isolate remembers, then the rate limit, and the ledger only once `meta`
  // is valid. Each step spares the next one's cost.
  const network = networkOf(request.headers.get("CF-Connecting-IP"));
  if (isClosedTo(network)) throw tooManyToday();
  if (!(await env.PER_MINUTE.limit({ key: network })).success) throw new Refusal(429, "too many reports; wait a minute", 60);

  const boundary = boundaryOf(request.headers.get("Content-Type"));
  const receivedAt = Date.now();
  const [first, second] = splitParts(await readBody(request, MAX_BODY_BYTES), boundary, 2);
  if (first?.name !== "meta") throw new Refusal(400, TWO_PARTS);
  if (first.data.length > MAX_META_BYTES) throw new Refusal(413, "meta is over 64 KB");
  const { meta, sentId } = parseMeta(first.data);

  const ledger = env.LEDGER.get(env.LEDGER.idFromName("ledger"));
  const limits = {
    reports: env.MAX_REPORTS_PER_DAY,
    bytes: env.MAX_BYTES_PER_DAY,
    perNetwork: env.MAX_REPORTS_PER_NETWORK_PER_DAY,
    attempts: env.MAX_ATTEMPTS_PER_DAY,
    attemptsPerNetwork: env.MAX_ATTEMPTS_PER_NETWORK_PER_DAY,
  };
  const { id, sha256 } = meta;
  const { verdict, reference } = await ledger.begin({ id, sha256, bytes: 0 }, network, limits);
  if (verdict.kind === "closed") remember(verdict, network);
  if (verdict.kind !== "new") return answerTo(verdict, sentId, reference);

  if (second?.name !== "bundle") throw new Refusal(400, TWO_PARTS);
  const bundle = second.data;
  if (ZIP_MAGIC.some((byte, at) => bundle[at] !== byte)) throw new Refusal(400, "bundle must be a zip with at least one file");

  // The rest is the ledger's, which has the CPU time for it: src/ledger.ts. It gets the bundle only now,
  // so a refused report costs it no more than `begin`. In waitUntil because a sender who hangs up ends
  // this request, and the call with it.
  const kept = ledger.keep({ meta, bundle, network, limits, receivedAt });
  ctx.waitUntil(kept.then(() => {}, () => {}));
  return answerTo(await kept, sentId, reference);
}

function answerTo(outcome: Outcome, sentId: string, reference: string): Response {
  switch (outcome.kind) {
    case "kept":
    case "stored": {
      const expires = dayOf(expiryOf(outcome.receivedAt));
      return json(outcome.kind === "kept" ? 201 : 200, { id: sentId, reference, expires });
    }
    case "wrong-hash":
      throw new Refusal(400, "meta.sha256 is not the bundle's");
    case "storing":
      throw new Refusal(503, "this report, or too many others, are being stored right now; try again", 5);
    case "conflict":
      throw new Refusal(409, "this id is stored with another sha256");
    case "taken":
      throw new Refusal(409, "this id cannot be used; send the report with a new one");
    case "full":
    case "closed":
      throw tooManyToday();
    case "new":
      throw new Error("the ledger did not store a report that it had agreed to");
  }
}

const tooManyToday = () => new Refusal(429, "too many reports today; try again tomorrow", secondsUntilTomorrow(Date.now()));
