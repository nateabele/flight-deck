#!/usr/bin/env node
// Sends one made-up report to the deployed Worker and follows it all the way: stored, retried,
// emailed, fetched, then deleted. `--local` rehearses the same steps on `wrangler dev`, where
// wrangler writes the email to a file instead of sending it. The report is 400 KB, like a real one, and
// must stay within the Free plan's CPU time. `--large` sends 1.9 MB, near the hard cap, and only warns:
// the app keeps its reports under 750 KB, and Cloudflare tolerates rare overruns.

import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { BUCKET, REFERENCE, pointerKey } from "../src/keys.ts";
import { metaFor, multipart, zip } from "../test/samples.ts";
import { fetchReport } from "./fetch-report.ts";
import { runsIn } from "./tail.ts";
import { startWrangler, wrangler } from "./wrangler.ts";

const { values } = parseArgs({ options: { local: { type: "boolean", default: false }, large: { type: "boolean", default: false } } });
const scratch = mkdtempSync(join(tmpdir(), "flight-deck-live-test-"));
const state = join(scratch, "state");
let site = "https://flightdeckapp.dev";
const where = values.local ? ["--local", "--persist-to", state] : ["--remote"];

// Both print what the Worker logs, which is the only place it says whether the email was taken.
const logs = values.local
  ? startWrangler("dev", "--port", "0", "--persist-to", state, "--var", "MAIL_TO:nobody@example.com", "--var", "MAIL_FROM:nobody@example.com")
  : startWrangler("tail", "flight-deck-bug-report", "--format", "json");
let logged = "";
for (const stream of [logs.stdout!, logs.stderr!]) stream.on("data", (data) => void (logged += data));

const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
function check(condition: unknown, what: string): asserts condition {
  if (!condition) throw new Error(`FAILED: ${what}`);
  console.log(`  ok  ${what}`);
}
async function until(what: string, condition: () => boolean | Promise<boolean>): Promise<void> {
  for (const deadline = Date.now() + 60_000; Date.now() < deadline; await pause(2000)) { // Slower than the zone's rate-limiting rule.
    if (logs.exitCode !== null) break;
    if (await condition()) return;
  }
  throw new Error(`FAILED: gave up waiting for ${what}. wrangler said:\n${logged.slice(-2000)}`);
}

const contents = [
  { name: "synthetic.txt", data: Buffer.from("Made up by scripts/live-test.ts. Not a real report.\n") },
  { name: "synthetic-noise.bin", data: randomBytes(values.large ? 1_900_000 : 400_000) },
];
const bundle = zip(contents);
const meta = metaFor(bundle, {
  kind: "bug",
  area: "other",
  title: "SYNTHETIC LIVE TEST, please ignore",
  description: "Made up by scripts/live-test.ts to check the deployed service. Nobody reported this.",
  appVersion: "0.0.0-synthetic",
  build: "0",
  macOS: "0.0",
  files: contents.map(({ name, data }) => ({ name, bytes: data.length })),
});
const { type, body } = multipart([{ name: "meta", data: JSON.stringify(meta) }, { name: "bundle", data: bundle }]);
async function post(): Promise<{ status: number; text: string }> {
  const response = await fetch(`${site}/bug-report`, { method: "POST", headers: { "Content-Type": type }, body: new Uint8Array(body) });
  return { status: response.status, text: await response.text() };
}

let reference = "";
let folder = "";
try {
  if (values.local) {
    // Any free port: this Mac runs many sessions, and a fixed one may be somebody else's server.
    await until("wrangler dev", () => /Ready on \S+/.test(logged));
    site = /Ready on (\S+)/.exec(logged)![1]!;
  }
  console.log(`Testing ${site}/bug-report with a made-up report of ${bundle.length} bytes, ${meta.id}`);
  // A tail shows nothing until it is connected, so keep asking for the page until it sees one.
  await until("the Worker's logs", async () => {
    const page = await fetch(`${site}/bug-report`).then((response) => response.text(), () => "");
    return page.startsWith("Flight Deck sends bug reports") && (values.local || logged.includes("/bug-report"));
  });
  check(true, "GET says what the address is for");
  if (!values.local) {
    const home = await fetch(site);
    check(home.status === 200 && (await home.text()).includes("<title>Flight Deck"), "the site's own front page still answers");
    const neighbour = await fetch(`${site}/bug-reports`);
    check(neighbour.status !== 405 && !(await neighbour.text()).startsWith("Flight Deck sends"), "/bug-reports still belongs to the site");
  }

  const first = await post();
  check(first.status === 201, `the report is stored (${first.status} ${first.text})`);
  ({ reference } = JSON.parse(first.text) as { reference: string });
  check(REFERENCE.test(reference), `it has a reference, ${reference}`);
  const second = await post();
  check(second.status === 200 && second.text === first.text, "a retry gets 200 and the same answer");

  const fetched = await fetchReport(reference, where, { into: join(scratch, "report") });
  folder = fetched.keys[0]!.replace(/\/meta\.json$/, "");
  check(fetched.unpacked, "fetch-report finds meta.json and bundle.zip in R2, and the hash matches");
  const byId = await fetchReport(meta.id, where, { into: join(scratch, "by-id"), unzip: false });
  check(byId.keys.join() === fetched.keys.join(), "fetch-report finds the same report by its id");

  await until("the email", () => new RegExp(`email-[a-z-]+[^}]*${reference}`).test(logged));
  const outcome = new RegExp(`(email-[a-z-]+)[^}]*${reference}[^}]*`).exec(logged)!;
  check(outcome[1] === "email-accepted", `Cloudflare accepted the email (${outcome[0].replace(/\s+/g, " ")})`);
  if (!values.local) {
    // Only Cloudflare can say this: local workerd has no CPU limit and does not report its use.
    await pause(3000); // The last events arrive a moment after the email.
    console.log("\n  CPU ms  wall ms  in the order they ran");
    const runs = runsIn(logged);
    for (const { what, outcome, cpuMs, wallMs } of runs)
      console.log(`  ${String(cpuMs).padStart(6)}  ${String(wallMs).padStart(7)}  ${what}${outcome === "ok" ? "" : ` (${outcome})`}`);
    console.log("");
    const handled = runs.filter(({ what }) => !what.startsWith("ledger.")).map(({ cpuMs }) => cpuMs);
    check(handled.length > 0, "Cloudflare said how much CPU each request took");
    const most = Math.max(...handled);
    if (values.large && most > 10) console.log(`  --  warning: a request took ${most} ms of CPU; the Free plan allows 10, and more now and then`);
    else check(most <= 10, `no request took more than the Free plan's 10 ms of CPU (the most was ${most})`);
  }
} catch (error) {
  console.error((error as Error).message);
  process.exitCode = 1;
} finally {
  // Deleted by what was sent, not by what was found, so a test that failed halfway cleans up too.
  const month = new Date().toISOString().slice(0, 7).replace("-", "/");
  folder ||= `reports/${month}/${meta.id}`;
  for (const key of [`${folder}/bundle.zip`, `${folder}/meta.json`, ...(reference ? [pointerKey(reference)] : [])]) {
    const path = `${BUCKET}/${key}`;
    await wrangler("r2", "object", "delete", path, ...where);
    const gone = await wrangler("r2", "object", "get", path, "--file", join(scratch, "gone"), ...where);
    const deleted = !gone.ok && /does not exist/i.test(gone.output);
    console.log(deleted ? `  ok  deleted ${key}` : `FAILED: ${path} may still be there; delete it by hand`);
    if (!deleted) process.exitCode = 1;
  }
  if (logs.exitCode === null) {
    logs.kill("SIGINT");
    await Promise.race([once(logs, "exit"), pause(5000)]);
  }
  rmSync(scratch, { recursive: true, force: true });
}
console.log(process.exitCode ? "LIVE TEST FAILED" : `${values.local ? "LOCAL REHEARSAL" : "LIVE TEST"} PASS`);
process.exit();
