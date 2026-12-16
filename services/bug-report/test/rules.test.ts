// The parts that need no Workers runtime, and the cases that would take a day or 90 to reach in one.

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, describe, test } from "node:test";
import { bucketTrouble, dnsTrouble } from "../scripts/expected.ts";
import { runsIn } from "../scripts/tail.ts";
import * as zips from "../scripts/unzip.ts";
import { BUCKET, REFERENCE, RETENTION_DAYS, folderFor, referenceFor } from "../src/keys.ts";
import { LedgerBook } from "../src/ledger-book.ts";
import { boundaryOf, splitParts } from "../src/multipart.ts";
import { networkOf } from "../src/network.ts";
import { isClosedTo, remember } from "../src/today.ts";
import { unstable_readConfig } from "wrangler";
import { ROOT } from "./harness.ts";
import { multipart, zip } from "./samples.ts";

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const NOON = Date.parse("2026-12-15T12:00:00Z");
const LIMITS = { reports: 2, bytes: 1000, perNetwork: 2, attempts: 5, attemptsPerNetwork: 3 };

function book(db = new DatabaseSync(":memory:")): { book: LedgerBook; db: DatabaseSync } {
  const exec = (query: string, ...bindings: (string | number | null)[]) => {
    const rows = db.prepare(query).all(...bindings);
    return { toArray: () => rows };
  };
  return { book: new LedgerBook({ exec }), db };
}
const claim = (id: string, bytes = 10, sha256 = "a") => ({ id, sha256, bytes });

describe("the ledger", () => {
  test("a new day has its own limits", () => {
    const { book: ledger } = book();
    ledger.claim(claim("1"), "FD-X", "n", LIMITS, NOON, NOON);
    ledger.claim(claim("2"), "FD-X", "n", LIMITS, NOON, NOON);
    assert.equal(ledger.claim(claim("3"), "FD-X", "m", LIMITS, NOON, NOON).kind, "full");
    assert.equal(ledger.claim(claim("3"), "FD-X", "m", LIMITS, NOON + DAY, NOON + DAY).kind, "new");
  });

  test("the byte limit counts the report that asks", () => {
    const { book: ledger } = book();
    assert.equal(ledger.claim(claim("1", 1001), "FD-X", "n", LIMITS, NOON, NOON).kind, "full");
    assert.equal(ledger.claim(claim("1", 1000), "FD-X", "n", LIMITS, NOON, NOON).kind, "new");
    assert.equal(ledger.begin(claim("2", 1), "n", LIMITS, NOON).kind, "full");
  });

  test("a claim holds while it is being stored, however slow the upload was, then lapses", () => {
    const { book: ledger } = book();
    ledger.claim(claim("1"), "FD-X", "n", LIMITS, NOON - 30 * MINUTE, NOON);
    assert.equal(ledger.begin(claim("1"), "n", LIMITS, NOON + MINUTE).kind, "storing");
    assert.equal(ledger.claim(claim("1"), "FD-X", "n", LIMITS, NOON, NOON + 6 * MINUTE).kind, "new");
  });

  test("a stored report answers with the date its upload began, and a released one is forgotten", () => {
    const { book: ledger } = book();
    ledger.claim(claim("1"), "FD-X", "n", LIMITS, NOON - 30 * MINUTE, NOON);
    ledger.confirm("1");
    assert.deepEqual(ledger.begin(claim("1"), "n", LIMITS, NOON + 40 * DAY), { kind: "stored", receivedAt: NOON - 30 * MINUTE });
    assert.equal(ledger.begin(claim("1", 10, "b"), "n", LIMITS, NOON).kind, "conflict");
    ledger.release("1");
    assert.equal(ledger.begin(claim("1", 10, "b"), "n", LIMITS, NOON).kind, "new");
  });

  test("counts every attempt but those from a network past its own number, and writes nothing once closed", () => {
    const { book: ledger, db } = book();
    const attempts = () => Number(db.prepare("SELECT attempts FROM days").get()!.attempts);
    ledger.saltFor(NOON);
    for (const network of ["a", "a", "a", "a", "b"]) ledger.begin(claim(network), network, LIMITS, NOON);
    assert.equal(attempts(), 4);
    assert.deepEqual(ledger.begin(claim("x"), "a", LIMITS, NOON), { kind: "closed", to: "network", day: "2026-12-15" });
    ledger.begin(claim("x"), "b", LIMITS, NOON);
    assert.deepEqual(ledger.begin(claim("x"), "c", LIMITS, NOON), { kind: "closed", to: "everyone", day: "2026-12-15" });
    assert.equal(attempts(), 5);
    ledger.saltFor(NOON + DAY);
    assert.equal(ledger.begin(claim("x"), "a", LIMITS, NOON + DAY).kind, "new");
    ledger.tidy(NOON + DAY);
    assert.equal(db.prepare("SELECT * FROM networks").all().length, 1, "yesterday's are gone");
  });

  test("a report is marked as not emailed from the moment it is claimed until it is", () => {
    const { book: ledger } = book();
    const limits = { ...LIMITS, reports: 9 };
    for (const [at, id] of ["1", "2", "3"].entries()) ledger.claim(claim(id), `FD-${id}`, id, limits, NOON + at, NOON + at);
    assert.deepEqual(ledger.lapsed(NOON + MINUTE), [], "they may still be on their way");
    ledger.emailed("2");
    const late = NOON + 6 * MINUTE;
    assert.deepEqual(ledger.lapsed(late).map(({ id }) => id), ["1", "3"]);
    assert.deepEqual(ledger.unsentWith("3"), [{ reference: "FD-3", receivedAt: NOON + 2 }]);
    ledger.listed("3");
    assert.deepEqual(ledger.unsentWith("1"), [{ reference: "FD-3", receivedAt: NOON + 2 }, { reference: "FD-1", receivedAt: NOON }]);
    ledger.listed("1");
    assert.deepEqual(ledger.lapsed(late), [], "listed once is enough");
    ledger.release("1");
    assert.deepEqual(ledger.unsentWith("x"), [{ reference: "FD-3", receivedAt: NOON + 2 }]);
  });

  test("wakes up in time for a report that may be stuck, and otherwise just after midnight", () => {
    const { book: ledger } = book();
    const midnight = Date.parse("2026-12-16T00:01:00Z");
    assert.equal(ledger.nextAlarm(NOON), midnight);
    ledger.claim(claim("1"), "FD-1", "n", LIMITS, NOON, NOON);
    assert.equal(ledger.nextAlarm(NOON), NOON + 5 * MINUTE);
    assert.equal(ledger.nextAlarm(NOON + 9 * MINUTE), NOON + 10 * MINUTE, "never in the past, or it would spin");
    ledger.emailed("1");
    assert.equal(ledger.nextAlarm(NOON), midnight);
  });

  test("opens the ledger that version 64be0cf6 left behind", () => {
    const db = new DatabaseSync(":memory:");
    db.exec(`CREATE TABLE reports (id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, bytes INTEGER NOT NULL, network TEXT,
        received_at INTEGER NOT NULL, claimed_at INTEGER NOT NULL, stored INTEGER NOT NULL DEFAULT 0, unsent TEXT);
      CREATE INDEX reports_unsent ON reports (received_at) WHERE unsent IS NOT NULL;
      INSERT INTO reports VALUES ('old', 'a', 10, NULL, ${NOON}, ${NOON}, 1, NULL);`);
    const { book: ledger } = book(db);
    assert.equal(ledger.begin(claim("old"), "n", LIMITS, NOON).kind, "stored");
    assert.equal(ledger.claim(claim("new"), "FD-N", "n", LIMITS, NOON, NOON).kind, "new");
    assert.deepEqual(ledger.unsentWith("new"), [{ reference: "FD-N", receivedAt: NOON }]);
  });

  test("forgets the sender after a day and the report after 90", () => {
    const { book: ledger, db } = book();
    const salt = ledger.saltFor(NOON);
    assert.equal(ledger.saltFor(NOON), salt);
    ledger.claim(claim("1"), "FD-X", "n", LIMITS, NOON, NOON);
    ledger.confirm("1");
    const row = () => ({ ...db.prepare("SELECT network FROM reports").get() });
    assert.equal(ledger.tidy(NOON + MINUTE), true);
    assert.deepEqual(row(), { network: "n" });
    assert.equal(ledger.tidy(NOON + DAY), true);
    assert.deepEqual(row(), { network: null });
    assert.equal(db.prepare("SELECT * FROM days").all().length, 0);
    assert.notEqual(ledger.saltFor(NOON + DAY), salt);
    assert.equal(ledger.tidy(NOON + 90 * DAY), false);
  });
});

test("an answer about yesterday does not close today", () => {
  const network = "192.0.2.1";
  for (const to of ["everyone", "network"] as const) {
    remember({ kind: "closed", to, day: "2026-12-15" }, network, NOON + DAY);
    assert.equal(isClosedTo(network, NOON + DAY), false, to);
  }
  remember({ kind: "closed", to: "network", day: "2026-12-16" }, network, NOON + DAY);
  assert.equal(isClosedTo(network, NOON + DAY), true);
  assert.equal(isClosedTo("192.0.2.2", NOON + DAY), false);
  remember({ kind: "closed", to: "everyone", day: "2026-12-16" }, network, NOON + DAY);
  assert.equal(isClosedTo("192.0.2.2", NOON + DAY), true);
  assert.equal(isClosedTo(network, NOON + 2 * DAY), false, "and the next day is open again");
});

test("a reference is stable and readable, and only the ledger's key can work it out", async () => {
  const [one, two] = ["00000000-0000-4000-8000-000000000001", "00000000-0000-4000-8000-000000000002"] as const;
  const first = await referenceFor(one, "key");
  assert.match(first, /^FD-[2-9A-HJKMNP-Z]{8}$/);
  assert.match(first, REFERENCE);
  assert.equal(await referenceFor(one, "key"), first);
  assert.notEqual(await referenceFor(two, "key"), first);
  assert.notEqual(await referenceFor(one, "another key"), first);
  const { book: ledger } = book();
  assert.equal(ledger.referenceKey(), ledger.referenceKey());
  assert.notEqual(ledger.referenceKey(), book().book.referenceKey());
});

test("the folder is the month the report came in, and the config names the same bucket", () => {
  assert.equal(folderFor("x", Date.parse("2027-01-31T23:59:59Z")), "reports/2027/01/x");
  assert.ok(readFileSync(join(ROOT, "wrangler.jsonc"), "utf8").includes(`"bucket_name": "${BUCKET}"`));
});

test("reads a tail's events without the sender's address", () => {
  const event = (changes: object) => JSON.stringify({ outcome: "ok", cpuTime: 3, wallTime: 9, logs: [{ message: ["}\n{"] }], ...changes }, null, 2);
  const request = { method: "POST", url: "https://flightdeckapp.dev/bug-report?x", headers: { "cf-connecting-ip": "203.0.113.7" } };
  const printed = `Connected\n${event({ eventTimestamp: 2, event: { rpcMethod: "begin" } })}\n${event({ eventTimestamp: 1, event: { request, response: { status: 201 } } })}\n{ cut short`;
  assert.deepEqual(runsIn(printed), [
    { what: "POST /bug-report 201", outcome: "ok", cpuMs: 3, wallMs: 9 },
    { what: "ledger.begin", outcome: "ok", cpuMs: 3, wallMs: 9 },
  ]);
});

test("the config asks for nothing that the Workers Free plan refuses", () => {
  const config = unstable_readConfig({ config: join(ROOT, "wrangler.jsonc") });
  assert.equal(config.limits, undefined, "deploying with a CPU limit is refused with 100328");
  assert.deepEqual(config.exports, { Ledger: { type: "durable-object", storage: "sqlite" } });
});

describe("what preflight accepts from an earlier run", () => {
  const rules = JSON.parse(readFileSync(join(ROOT, "lifecycle.json"), "utf8")).rules;
  const bucket = { rules, publicUrl: false, customDomains: 0 };

  test("the bucket, when it is private and has exactly our rule", () => {
    assert.deepEqual(bucketTrouble(bucket), []);
    assert.equal(bucketTrouble({ ...bucket, rules: [] }).length, 1);
    const sooner = structuredClone(rules);
    sooner[0].deleteObjectsTransition.condition.maxAge = 86_400;
    assert.equal(bucketTrouble({ ...bucket, rules: sooner }).length, 1);
    assert.equal(bucketTrouble({ ...bucket, rules: [...rules, { id: "other", enabled: true }] }).length, 1);
    assert.equal(bucketTrouble({ ...bucket, publicUrl: true, customDomains: 1 }).length, 2);
  });

  const dns = {
    mx: ["route3.mx.cloudflare.net", "route1.mx.cloudflare.net", "route2.mx.cloudflare.net"],
    spf: ["v=spf1 include:_spf.mx.cloudflare.net ~all"],
    dkim: ["v=DKIM1; h=sha256; k=rsa; p=MIIB"],
    cname: [],
  };
  const none = { mx: [], spf: [], dkim: [], cname: [] };

  test("the email records, when they are all there or none is", () => {
    assert.deepEqual(dnsTrouble(dns), { ready: true, trouble: [] });
    assert.deepEqual(dnsTrouble(none), { ready: false, trouble: [] });
    for (const changed of [{ mx: dns.mx.slice(1) }, { mx: [...dns.mx, "mail.example.com"] }, { spf: ["v=spf1 -all"] }, { dkim: [] }, { dkim: ["v=DKIM1; p="] }, { cname: ["x.example.com"] }])
      assert.equal(dnsTrouble({ ...dns, ...changed }).trouble.length, 1, JSON.stringify(changed));
    assert.ok(dnsTrouble({ ...none, cname: ["x.example.com"] }).trouble.length > 0);
  });
});

test("R2 deletes reports on the day the sender was told", () => {
  const { rules } = JSON.parse(readFileSync(join(ROOT, "lifecycle.json"), "utf8"));
  assert.equal(rules[0].deleteObjectsTransition.condition.maxAge, RETENTION_DAYS * 86_400);
});

test("an IPv6 address counts as its /48", () => {
  assert.equal(networkOf("192.0.2.1"), "192.0.2.1");
  assert.equal(networkOf(null), "unknown");
  for (const address of ["2001:db8:0:2::1", "2001:0db8:0000:ffff:aaaa:bbbb:cccc:dddd", "2001:DB8::2:0:0:0:9"])
    assert.equal(networkOf(address), "2001:db8:0::/48", address);
  assert.equal(networkOf("::1"), "0:0:0::/48");
  assert.equal(networkOf("1::2:3:4:5:6:7"), "1:0:2::/48");
});

describe("the multipart reader", () => {
  const parse = (type: string, body: Buffer, most = 9) =>
    splitParts(body, boundaryOf(type), most).map(({ name, data }) => [name, Buffer.from(data).toString("latin1")]);

  test("is not fooled by data that almost is a delimiter", () => {
    const { type } = multipart([]);
    const boundary = boundaryOf(type);
    const tricky = `\r\r\n\r\n--${boundary.slice(0, -1)}\r\n-\r\n--`;
    const body = Buffer.from(
      `--${boundary}\r\nContent-Disposition: form-data; name="meta"\r\n\r\n${tricky}\r\n--${boundary}\r\n` +
        `content-type: application/zip\r\ncontent-disposition: form-data; filename="a;b"; name=bundle\r\n\r\n\r\n--${boundary}--\r\nignored`,
    );
    const expected = [["meta", tricky], ["bundle", ""]];
    assert.deepEqual(parse(type, body), expected);
    assert.deepEqual(parse(type, Buffer.concat([Buffer.from("ignored\r\n"), body])), expected);
  });

  test("refuses a body wherever it is cut short, and endless headers", () => {
    const { type, body } = multipart([{ name: "meta", data: "x" }, { name: "bundle", data: "y" }]);
    for (let length = 0; length < body.length - 2; length++)
      assert.throws(() => parse(type, body.subarray(0, length)), { status: 400 }, `${length} bytes`);
    const endless = Buffer.from(`--${boundaryOf(type)}\r\nX: ${"y".repeat(10_000)}\r\n\r\n`);
    assert.throws(() => parse(type, endless), { status: 400 });
  });

  test("stops at one part too many, so a body of tiny parts costs nothing", () => {
    const { type, body } = multipart(Array.from({ length: 5000 }, () => ({ name: "x", data: "" })));
    assert.throws(() => parse(type, body, 2), { status: 400 });
  });

  test("reads the boundary whether or not it is quoted, and nothing else", () => {
    assert.equal(boundaryOf('multipart/form-data; charset=utf-8; boundary="a b"'), "a b");
    assert.equal(boundaryOf("Multipart/Form-Data;boundary=ab"), "ab");
    for (const type of [null, "", "multipart/form-data", "multipart/mixed; boundary=a", `multipart/form-data; boundary=${"a".repeat(71)}`])
      assert.throws(() => boundaryOf(type), { status: 400 });
  });
});

describe("unpacking a stranger's zip", () => {
  const scratch = mkdtempSync(join(tmpdir(), "flight-deck-unzip-"));
  after(() => rmSync(scratch, { recursive: true }));
  let count = 0;
  const unpack = (bundle: Buffer, limit?: number) => {
    const into = mkdtempSync(join(scratch, `${count++}-`));
    return { into, run: () => zips.unzip(bundle, into, limit) };
  };
  const data = Buffer.from("hello");

  test("writes plain files that cannot run, in their folders", () => {
    const { into, run } = unpack(zip([{ name: "logs/a.txt", data }, { name: "run.sh", data, mode: 0o100755 }, { name: "link", data: Buffer.from("/etc/passwd"), mode: 0o120777 }]));
    run();
    assert.equal(readFileSync(join(into, "logs/a.txt"), "utf8"), "hello");
    assert.equal(statSync(join(into, "run.sh")).mode & 0o777, 0o600);
    assert.equal(readFileSync(join(into, "link"), "utf8"), "/etc/passwd", "a link is written as the text it holds");
  });

  for (const name of ["../escaped", "a/../../escaped", "/escaped", "a//b", "..\\escaped", "./a", "a\u202etxt", "a\u0000b", ""])
    test(`refuses the name ${JSON.stringify(name)}`, () => {
      const { into, run } = unpack(zip([{ name, data }]));
      assert.throws(run, /unsafe file name/);
      assert.deepEqual(readdirSync(into), []);
      assert.ok(!existsSync(join(scratch, "escaped")));
    });

  for (const name of [".zshrc", "logs/.mcp.json", ".claude/settings.json", "CLAUDE.md", "logs/claude.MD", "Agents.md", "AGENT\u017f.md", "\uff23LAUDE.md", "GEMINI.md", "CLAUDE.local.md", "AGENTS.override.md", "SKILL.md", "mcp.json", "copilot-instructions.md"])
    test(`refuses ${JSON.stringify(name)}, which a shell or an agent would obey`, () => {
      const { into, run } = unpack(zip([{ name: "ok.txt", data }, { name, data }]));
      assert.throws(run, /unsafe file name/);
      assert.deepEqual(readdirSync(into), [], "names are checked before anything is written");
    });

  test("marks what came from a stranger, so macOS asks before opening it", { skip: process.platform !== "darwin" }, () => {
    const { into, run } = unpack(zip([{ name: "logs/a.txt", data }]));
    run();
    zips.quarantine(into);
    const mark = execFileSync("/usr/bin/xattr", ["-p", "com.apple.quarantine", join(into, "logs/a.txt")], { encoding: "utf8" });
    assert.match(mark, /^0081;[0-9a-f]+;Flight Deck bug report;/);
  });

  test("stops a bomb at the limit, whatever size the zip declares", () => {
    const bomb = zip([{ name: "a", data: Buffer.alloc(600_000) }, { name: "b", data: Buffer.alloc(600_000), declared: 1 }]);
    assert.ok(bomb.length < 5000);
    const { into, run } = unpack(bomb, 1_000_000);
    assert.throws(run, /unpacks to more than 1000000 bytes/);
    assert.deepEqual(readdirSync(into), ["a"]);
  });

  test("never writes the same file twice", () => {
    const { into, run } = unpack(zip([{ name: "a", data }, { name: "a", data: Buffer.from("other") }]));
    assert.throws(run, /EEXIST/);
    assert.equal(readFileSync(join(into, "a"), "utf8"), "hello");
  });

  test("a damaged zip is an error, not a crash", () => {
    const good = zip([{ name: "a", data }]);
    for (const bundle of [Buffer.from("PK\x03\x04"), good.subarray(0, -30), Buffer.concat([good.subarray(0, 31), Buffer.alloc(8), good.subarray(39)])])
      assert.throws(unpack(bundle).run, Error);
  });
});
