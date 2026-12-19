// What DEPLOY.md's steps create, and whether what is already there is exactly that. Apart from
// preflight.ts so it can be tested without an account.

import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";

const LIFECYCLE = JSON.parse(readFileSync(new URL("../lifecycle.json", import.meta.url), "utf8")) as { rules: unknown[] };
const MX = ["route1.mx.cloudflare.net", "route2.mx.cloudflare.net", "route3.mx.cloudflare.net"];
const SPF = "v=spf1 include:_spf.mx.cloudflare.net ~all";

/** Reports are private and promised to be gone after 90 days, so any other rule or any public address
 *  counts, even one that looks harmless. */
export function bucketTrouble(bucket: { rules: unknown[]; publicUrl: boolean; customDomains: number }): string[] {
  return [
    isDeepStrictEqual(bucket.rules, LIFECYCLE.rules) ? "" : "its lifecycle rules are not exactly those of lifecycle.json",
    bucket.publicUrl ? "its public r2.dev address is on" : "",
    bucket.customDomains > 0 ? "it has a custom domain, which makes it public" : "",
  ].filter(Boolean);
}

export type MailRecords = { mx: string[]; spf: string[]; dkim: string[]; cname: string[] };

/** All the records or none: some of them means that another service or half a setup is there. */
export function dnsTrouble({ mx, spf, dkim, cname }: MailRecords): { ready: boolean; trouble: string[] } {
  if ([mx, spf, dkim, cname].every((records) => records.length === 0)) return { ready: false, trouble: [] };
  const trouble = [
    isDeepStrictEqual([...mx].sort(), MX) ? "" : `MX is ${mx.join(", ") || "missing"}`,
    isDeepStrictEqual(spf, [SPF]) ? "" : `SPF is ${spf.join(", ") || "missing"}`,
    dkim.length === 1 && /^v=DKIM1;.*\bp=[A-Za-z0-9+/]/.test(dkim[0]!) ? "" : `DKIM is ${dkim.join(", ") || "missing"}`,
    cname.length === 0 ? "" : `there is a CNAME, ${cname.join(", ")}`,
  ].filter(Boolean);
  return { ready: trouble.length === 0, trouble };
}
