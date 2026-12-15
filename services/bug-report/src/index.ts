import { BundleUpload } from "./bundle-upload.ts";
import { sendEmail } from "./email.ts";
import { dayOf, expiryOf, folderFor, pointerKey, referenceFor, secondsUntilTomorrow } from "./keys.ts";
import type { Verdict } from "./ledger-book.ts";
import { MAX_META_BYTES, type ReportMeta, parseMeta } from "./meta.ts";
import { boundaryOf, collect, discard, readMultipart } from "./multipart.ts";
import { networkOf } from "./network.ts";
import { Refusal, json } from "./refusal.ts";

export { Ledger } from "./ledger.ts";

const PATH = "/bug-report";
/** "25 MB" read the generous way, so an app that counts in either unit is never refused at the edge. */
const MAX_BODY_BYTES = 25 * 1024 * 1024;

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
    await discard(request.body, MAX_BODY_BYTES);
    return response;
  },
} satisfies ExportedHandler<Env>;

function refusalFor(error: unknown): Response {
  if (error instanceof Refusal) {
    console.log({ event: "refused", status: error.status, reason: error.message });
    return error.response();
  }
  console.error({ event: "failed", error: (error as Error)?.name ?? "unknown" });
  return json(503, { error: "the report could not be stored; try again later" }, { "Retry-After": "60" });
}

async function receive(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
  // The app sends no Origin. A browser always does on a cross-site POST, and this kind of form needs
  // no preflight, so any page could otherwise send reports from each of its visitors' addresses.
  if (request.headers.has("Origin")) throw new Refusal(400, "reports come from the app, not a web page");

  const network = networkOf(request.headers.get("CF-Connecting-IP"));
  if (!(await env.PER_MINUTE.limit({ key: network })).success) throw new Refusal(429, "too many reports; wait a minute", 60);

  if (Number(request.headers.get("Content-Length")) > MAX_BODY_BYTES) throw new Refusal(413, "the report is over 25 MB");
  const boundary = boundaryOf(request.headers.get("Content-Type"));
  if (!request.body) throw new Refusal(400, "the body is empty");

  const ledger = env.LEDGER.get(env.LEDGER.idFromName("ledger"));
  const limits = {
    reports: env.MAX_REPORTS_PER_DAY,
    bytes: env.MAX_BYTES_PER_DAY,
    perNetwork: env.MAX_REPORTS_PER_NETWORK_PER_DAY,
  };
  const receivedAt = Date.now();
  const upload = new BundleUpload(env.REPORTS);
  try {
    let meta: ReportMeta | undefined;
    let sentId = ""; // As the app wrote it, which is how it will compare the answer.
    let sawBundle = false;
    for await (const part of readMultipart(request.body, boundary, MAX_BODY_BYTES)) {
      if (part.name === "meta" && !meta) {
        ({ meta, sentId } = parseMeta(await collect(part.data, MAX_META_BYTES, "meta is over 16 KB")));
        const verdict = await ledger.judge({ ...meta, bytes: 0 }, network, limits);
        if (verdict.kind !== "new") return await answerWithout(verdict, meta.id, sentId);
        await upload.open(`${folderFor(meta.id, receivedAt)}/bundle.zip`);
      } else if (part.name === "bundle" && !sawBundle) {
        sawBundle = true;
        for await (const chunk of part.data) await upload.write(chunk);
      } else throw new Refusal(400, "the body must be one meta part and one bundle part");
    }
    if (!meta || !sawBundle) throw new Refusal(400, "the body must be one meta part and one bundle part");
    if ((await upload.finish()) !== meta.sha256) throw new Refusal(400, "meta.sha256 is not the bundle's");

    const { id, sha256 } = meta;
    const verdict = await ledger.claim({ id, sha256, bytes: upload.bytes }, network, limits, receivedAt);
    if (verdict.kind !== "new") return await answerWithout(verdict, id, sentId);

    const folder = folderFor(id, receivedAt);
    const reference = await referenceFor(id);
    const expires = dayOf(expiryOf(receivedAt));
    try {
      await upload.complete();
      const record = { ...meta, reference, receivedAt: new Date(receivedAt).toISOString(), expires, bundleBytes: upload.bytes };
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
    console.log({ event: "stored", reference, kind: meta.kind, area: meta.area, bytes: upload.bytes });
    ctx.waitUntil(sendEmail(env, meta, reference, expires, upload.bytes));
    return json(201, { id: sentId, reference, expires });
  } finally {
    // After `complete` this is a no-op. In waitUntil because a sender who hangs up ends the request,
    // and the parts already in R2 are billed until something aborts them.
    ctx.waitUntil(upload.abort());
  }
}

/** The answer to a report that is not going to be stored now. */
async function answerWithout(verdict: Exclude<Verdict, { kind: "new" }>, id: string, sentId: string): Promise<Response> {
  switch (verdict.kind) {
    case "stored":
      return json(200, { id: sentId, reference: await referenceFor(id), expires: dayOf(expiryOf(verdict.receivedAt)) });
    case "storing":
      throw new Refusal(503, "this report is being stored by another request; try again", 5);
    case "conflict":
      throw new Refusal(409, "this id is stored with another sha256");
    case "full":
      throw new Refusal(429, "too many reports today; try again tomorrow", secondsUntilTomorrow(Date.now()));
  }
}
