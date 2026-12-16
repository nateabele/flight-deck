import { discard, readBody } from "./body.ts";
import { sendEmail } from "./email.ts";
import { dayOf, expiryOf, folderFor, UNSENT_KEY, pointerKey, secondsUntilTomorrow, toHex } from "./keys.ts";
import type { Ledger } from "./ledger.ts";
import type { Limits, Verdict } from "./ledger-book.ts";
import { MAX_META_BYTES, type ReportMeta, parseMeta } from "./meta.ts";
import { boundaryOf, splitParts } from "./multipart.ts";
import { networkOf } from "./network.ts";
import { Refusal, json } from "./refusal.ts";
import { isClosedTo, mayLogRefusal, remember } from "./today.ts";

export { Ledger } from "./ledger.ts";

const PATH = "/bug-report";
/** "2 MB" read the generous way, so an app that counts in either unit is never refused at the edge.
 *  More would take more CPU to hash than the Workers Free plan allows. */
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
  if (verdict.kind !== "new") return answerWithout(verdict, sentId, reference);

  if (second?.name !== "bundle") throw new Refusal(400, TWO_PARTS);
  const bundle = second.data;
  if (ZIP_MAGIC.some((byte, at) => bundle[at] !== byte)) throw new Refusal(400, "bundle must be a zip with at least one file");
  if (toHex(await crypto.subtle.digest("SHA-256", bundle)) !== sha256) throw new Refusal(400, "meta.sha256 is not the bundle's");

  // One promise for everything from the claim to the email, and in waitUntil from its start: a
  // sender who hangs up ends the request, and would otherwise leave a claim with half a report.
  const kept = keep(env, ledger, { meta, sentId, reference, bundle, network, limits, receivedAt });
  ctx.waitUntil(kept.catch(() => {}));
  return await kept;
}

type Report = { meta: ReportMeta; sentId: string; reference: string; bundle: Uint8Array; network: string; limits: Limits; receivedAt: number };

async function keep(env: Env, ledger: DurableObjectStub<Ledger>, report: Report): Promise<Response> {
  const { meta, sentId, reference, bundle, network, limits, receivedAt } = report;
  const { id, sha256 } = meta;

  // Before the claim and outside the clean-up below, which deletes the pointer: it must never be
  // another report's.
  const pointer = await env.REPORTS.get(pointerKey(reference));
  if (pointer && ((await pointer.json()) as { id: string }).id !== id)
    throw new Refusal(409, "this id cannot be used; send the report with a new one");

  const verdict = await ledger.claim({ id, sha256, bytes: bundle.length }, network, limits, receivedAt);
  if (verdict.kind !== "new") return answerWithout(verdict, sentId, reference);

  const folder = folderFor(id, receivedAt);
  const expires = dayOf(expiryOf(receivedAt));
  try {
    await env.REPORTS.put(`${folder}/bundle.zip`, bundle, { httpMetadata: { contentType: "application/zip" } });
    const record = { ...meta, reference, receivedAt: new Date(receivedAt).toISOString(), expires, bundleBytes: bundle.length };
    const asJson = { httpMetadata: { contentType: "application/json" } };
    await env.REPORTS.put(`${folder}/meta.json`, JSON.stringify(record, null, 2), asJson);
    await env.REPORTS.put(pointerKey(reference), JSON.stringify({ id, folder }), asJson);
    await ledger.confirm(id);
  } catch (error) {
    // A 5xx promises that nothing was stored, so half a report has to go.
    const keys = [`${folder}/bundle.zip`, `${folder}/meta.json`, pointerKey(reference)];
    await Promise.allSettled([env.REPORTS.delete(keys), ledger.release(id)]);
    throw error;
  }
  console.log({ event: "stored", reference, kind: meta.kind, area: meta.area, bytes: bundle.length });
  if (!(await sendEmail(env, meta, reference, expires, bundle.length)))
    try {
      const unsent = await ledger.emailFailed(id, reference);
      await env.REPORTS.put(UNSENT_KEY, JSON.stringify(unsent, null, 2), { httpMetadata: { contentType: "application/json" } });
    } catch {
      console.error({ event: "email-failure-not-listed", reference }); // The report itself is safe.
    }
  return json(201, { id: sentId, reference, expires });
}

/** The answer to a report that is not going to be stored now. */
function answerWithout(verdict: Exclude<Verdict, { kind: "new" }>, sentId: string, reference: string): Response {
  switch (verdict.kind) {
    case "stored":
      return json(200, { id: sentId, reference, expires: dayOf(expiryOf(verdict.receivedAt)) });
    case "storing":
      throw new Refusal(503, "this report is being stored by another request; try again", 5);
    case "conflict":
      throw new Refusal(409, "this id is stored with another sha256");
    case "full":
    case "closed":
      throw tooManyToday();
  }
}

const tooManyToday = () => new Refusal(429, "too many reports today; try again tomorrow", secondsUntilTomorrow(Date.now()));
