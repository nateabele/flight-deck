#!/usr/bin/env node
// Says what DEPLOY.md's steps would create and stops on anything already in the way. It only reads:
// every Cloudflare call here is a GET, and DNS is asked the way anybody would ask it.

import { Resolver } from "node:dns/promises";
import { BUCKET, RETENTION_DAYS } from "../src/keys.ts";
import { wrangler } from "./wrangler.ts";

const WORKER = "flight-deck-bug-report";
const ZONE = "flightdeckapp.dev";
const ROUTE = `${ZONE}/bug-report*`;

const problems: string[] = [];
const say = (mark: string, text: string) => console.log(`  ${mark.padEnd(5)} ${text}`);
const clear = (text: string) => say("ok", text);
const stop = (text: string) => {
  problems.push(text);
  say("STOP", text);
};

const { ok, stdout } = await wrangler("auth", "token", "--json");
if (!ok) {
  console.error("wrangler is not logged in; run: npx wrangler login");
  process.exit(1);
}
const { token } = JSON.parse(stdout) as { token: string };

type Answer<T> = { success: boolean; result: T; errors: { code: number; message: string }[] };
async function get<T>(path: string): Promise<Answer<T>> {
  const response = await fetch(`https://api.cloudflare.com/client/v4${path}`, { headers: { Authorization: `Bearer ${token}` } });
  return (await response.json()) as Answer<T>;
}
/** A question that gets no answer is a problem too: "could not look" must never read as "clear". */
async function read<T>(what: string, path: string): Promise<T | undefined> {
  const answer = await get<T>(path);
  if (answer.success) return answer.result;
  stop(`could not read ${what}: ${answer.errors.map((error) => `${error.message} [${error.code}]`).join("; ")}`);
  return undefined;
}

console.log("Addresses");
for (const name of ["FD_REPORT_TO", "FD_REPORT_FROM"]) {
  const address = process.env[name] ?? "";
  if (!/^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/.test(address)) stop(`${name} must be set to one email address`);
  else if (name === "FD_REPORT_FROM" && !address.endsWith(`@${ZONE}`)) stop(`FD_REPORT_FROM must be an address at ${ZONE}`);
  else clear(`${name} is set`);
}

console.log("Zone");
const [zone] = (await read<{ id: string; status: string; account: { id: string } }[]>("the zone", `/zones?name=${ZONE}`)) ?? [];
if (!zone) stop(`${ZONE} is not in this login's account`);
else if (zone.status !== "active") stop(`${ZONE} is ${zone.status}`);
else clear(`${ZONE} is active in this account`);

if (zone) {
  console.log("Bucket");
  const bucket = await get(`/accounts/${zone.account.id}/r2/buckets/${BUCKET}`);
  if (bucket.success) stop(`the bucket ${BUCKET} already exists`);
  else if (bucket.errors.some((error) => error.code === 10042)) stop("R2 is not turned on for this account (DEPLOY.md, step 1)");
  else if (bucket.errors.some((error) => error.code === 10006)) clear(`${BUCKET} is free`);
  else stop(`could not read the bucket: ${JSON.stringify(bucket.errors)}`);

  console.log("Worker");
  const workers = await read<{ id: string }[]>("the Workers", `/accounts/${zone.account.id}/workers/scripts`);
  if (workers?.some((worker) => worker.id === WORKER)) stop(`a Worker named ${WORKER} already exists`);
  else if (workers) clear(`${WORKER} is free`);

  console.log("Routes");
  const routes = await read<{ pattern: string; script?: string }[]>("the routes", `/zones/${zone.id}/workers/routes`);
  for (const { pattern, script } of routes ?? []) {
    const path = pattern.replace(/^https?:\/\//, "");
    if (path.includes("/bug-report")) stop(`the route ${pattern} is already there (${script ?? "no Worker"})`);
    // src/index.ts hands /bug-reports back with fetch(), which skips Workers that sit on a route.
    else if (/^\*?\.?flightdeckapp\.dev\/\*?$/.test(path)) stop(`the site is served by the route ${pattern}; a request this Worker hands back would miss it`);
  }
  if (routes) clear(`${routes.length} route(s) on the zone now`);
  const domains = await read<{ hostname: string; service: string }[]>("the custom domains", `/accounts/${zone.account.id}/workers/domains?zone_id=${zone.id}`);
  for (const { hostname, service } of domains ?? []) clear(`${hostname} is served by the Worker ${service}, which stays as it is`);

  console.log("Email");
  const addresses = await read<{ email: string; verified: string | null }[]>("the destination addresses", `/accounts/${zone.account.id}/email/routing/addresses?per_page=50`);
  const recipient = addresses?.find(({ email }) => email.toLowerCase() === process.env.FD_REPORT_TO?.toLowerCase());
  if (recipient?.verified) clear("the recipient is a verified destination address");
  else if (addresses) stop("the recipient is not a verified destination address yet (DEPLOY.md, step 2)");
}

console.log("DNS");
const resolver = new Resolver();
const servers = await Promise.all((await resolver.resolveNs(ZONE)).map((name) => resolver.resolve4(name)));
resolver.setServers(servers.flat()); // Cloudflare's own servers, so no cache answers for them.
async function records(name: string, type: "MX" | "TXT" | "CNAME"): Promise<string[]> {
  try {
    const found = await resolver.resolve(name, type);
    return (found as unknown[]).map((record) => (Array.isArray(record) ? record.join("") : typeof record === "string" ? record : JSON.stringify(record)));
  } catch (error) {
    if (["ENODATA", "ENOTFOUND"].includes((error as NodeJS.ErrnoException).code ?? "")) return [];
    throw error;
  }
}
for (const name of [`cf-bounce.${ZONE}`, `cf-bounce._domainkey.${ZONE}`])
  for (const type of ["MX", "TXT", "CNAME"] as const) {
    const found = await records(name, type);
    if (found.length > 0) stop(`${name} already has ${type} ${found.join(", ")}`);
  }
clear(`cf-bounce.${ZONE} and cf-bounce._domainkey.${ZONE} have been looked up`);
const dmarc = await records(`_dmarc.${ZONE}`, "TXT");
clear(dmarc.length > 0 ? `_dmarc.${ZONE} stays as it is: ${dmarc.join(", ")}` : `_dmarc.${ZONE} is free`);
const mail = [...(await records(ZONE, "MX")), ...(await records(ZONE, "TXT")).filter((text) => text.startsWith("v=spf1"))];
// The new DMARC policy is p=reject, which would throw away mail another service sends for the domain.
if (mail.length > 0 && dmarc.length === 0) stop(`${ZONE} already has mail records (${mail.join(", ")}); settle its DMARC policy first`);
else clear(`the new DMARC policy affects no other mail for ${ZONE}`);

console.log(`
DEPLOY.md's steps will create, and nothing else:
  R2 bucket       ${BUCKET}, private
  Lifecycle rule  delete-reports: objects after ${RETENTION_DAYS} days, unfinished uploads after 1
  DNS             MX x3 and TXT (SPF) on cf-bounce.${ZONE}; TXT (DKIM) on cf-bounce._domainkey.${ZONE}${dmarc.length > 0 ? "" : `;
                  TXT on _dmarc.${ZONE}: "v=DMARC1; p=reject;"`}
  Worker          ${WORKER}, with one SQLite Durable Object and a rate limit
  Route           ${ROUTE}
  Secrets         MAIL_TO and MAIL_FROM on that Worker
`);
if (problems.length > 0) {
  console.log(`STOP: ${problems.length} thing(s) to settle first:\n${problems.map((problem) => `  - ${problem}`).join("\n")}`);
  process.exit(1);
}
console.log("PREFLIGHT PASS");
