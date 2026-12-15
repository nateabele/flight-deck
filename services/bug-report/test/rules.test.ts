// The parts that need no Workers runtime, and the cases that would take a day or 90 to reach in one.

import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, describe, test } from "node:test";
import { unzip } from "../scripts/unzip.ts";
import { BUCKET, REFERENCE, RETENTION_DAYS, folderFor, referenceFor } from "../src/keys.ts";
import { LedgerBook } from "../src/ledger-book.ts";
import { boundaryOf, readMultipart } from "../src/multipart.ts";
import { networkOf } from "../src/network.ts";
import { ROOT } from "./harness.ts";
import { multipart, zip } from "./samples.ts";

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
const NOON = Date.parse("2026-12-15T12:00:00Z");
const LIMITS = { reports: 2, bytes: 1000, perNetwork: 2 };

function book(): { book: LedgerBook; db: DatabaseSync } {
  const db = new DatabaseSync(":memory:");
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
    ledger.claim(claim("1"), "n", LIMITS, NOON, NOON);
    ledger.claim(claim("2"), "n", LIMITS, NOON, NOON);
    assert.equal(ledger.claim(claim("3"), "m", LIMITS, NOON, NOON).kind, "full");
    assert.equal(ledger.claim(claim("3"), "m", LIMITS, NOON + DAY, NOON + DAY).kind, "new");
  });

  test("the byte limit counts the report that asks", () => {
    const { book: ledger } = book();
    assert.equal(ledger.claim(claim("1", 1001), "n", LIMITS, NOON, NOON).kind, "full");
    assert.equal(ledger.claim(claim("1", 1000), "n", LIMITS, NOON, NOON).kind, "new");
    assert.equal(ledger.judge(claim("2", 1), "n", LIMITS, NOON).kind, "full");
  });

  test("a claim holds while it is being stored, however slow the upload was, then lapses", () => {
    const { book: ledger } = book();
    ledger.claim(claim("1"), "n", LIMITS, NOON - 30 * MINUTE, NOON);
    assert.equal(ledger.judge(claim("1"), "n", LIMITS, NOON + MINUTE).kind, "storing");
    assert.equal(ledger.claim(claim("1"), "n", LIMITS, NOON, NOON + 6 * MINUTE).kind, "new");
  });

  test("a stored report answers with the date its upload began, and a released one is forgotten", () => {
    const { book: ledger } = book();
    ledger.claim(claim("1"), "n", LIMITS, NOON - 30 * MINUTE, NOON);
    ledger.confirm("1");
    assert.deepEqual(ledger.judge(claim("1"), "n", LIMITS, NOON + 40 * DAY), { kind: "stored", receivedAt: NOON - 30 * MINUTE });
    assert.equal(ledger.judge(claim("1", 10, "b"), "n", LIMITS, NOON).kind, "conflict");
    ledger.release("1");
    assert.equal(ledger.judge(claim("1", 10, "b"), "n", LIMITS, NOON).kind, "new");
  });

  test("forgets the sender after a day and the report after 90", () => {
    const { book: ledger, db } = book();
    const salt = ledger.saltFor(NOON);
    assert.equal(ledger.saltFor(NOON), salt);
    ledger.claim(claim("1"), "n", LIMITS, NOON, NOON);
    ledger.confirm("1");
    const row = () => ({ ...db.prepare("SELECT network FROM reports").get() });
    assert.equal(ledger.tidy(NOON + MINUTE), true);
    assert.deepEqual(row(), { network: "n" });
    assert.equal(ledger.tidy(NOON + DAY), true);
    assert.deepEqual(row(), { network: null });
    assert.equal(db.prepare("SELECT * FROM salts").all().length, 0);
    assert.notEqual(ledger.saltFor(NOON + DAY), salt);
    assert.equal(ledger.tidy(NOON + 90 * DAY), false);
  });
});

test("a reference is stable, readable, and different for a different id", async () => {
  const first = await referenceFor("00000000-0000-4000-8000-000000000001");
  assert.match(first, REFERENCE);
  assert.equal(await referenceFor("00000000-0000-4000-8000-000000000001"), first);
  assert.notEqual(await referenceFor("00000000-0000-4000-8000-000000000002"), first);
});

test("the folder is the month the report came in, and the config names the same bucket", () => {
  assert.equal(folderFor("x", Date.parse("2027-01-31T23:59:59Z")), "reports/2027/01/x");
  assert.ok(readFileSync(join(ROOT, "wrangler.jsonc"), "utf8").includes(`"bucket_name": "${BUCKET}"`));
});

test("R2 deletes reports on the day the sender was told", () => {
  const { rules } = JSON.parse(readFileSync(join(ROOT, "lifecycle.json"), "utf8"));
  assert.equal(rules[0].deleteObjectsTransition.condition.maxAge, RETENTION_DAYS * 86_400);
});

test("an IPv6 address counts as its /64", () => {
  assert.equal(networkOf("192.0.2.1"), "192.0.2.1");
  assert.equal(networkOf(null), "unknown");
  for (const address of ["2001:db8:0:2::1", "2001:0db8:0000:0002:aaaa:bbbb:cccc:dddd", "2001:DB8::2:0:0:0:9"])
    assert.equal(networkOf(address), "2001:db8:0:2::/64", address);
  assert.equal(networkOf("::1"), "0:0:0:0::/64");
});

describe("the multipart reader", () => {
  const parse = async (type: string, body: Buffer, step: number) => {
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        for (let at = 0; at < body.length; at += step) controller.enqueue(body.subarray(at, at + step));
        controller.close();
      },
    });
    const parts: [string, string][] = [];
    for await (const { name, data } of readMultipart(stream as never, boundaryOf(type), 1e6)) {
      const chunks: Buffer[] = [];
      for await (const chunk of data) chunks.push(Buffer.from(chunk));
      parts.push([name, Buffer.concat(chunks).toString("latin1")]);
    }
    return parts;
  };

  test("finds the same parts wherever the network splits the body", async () => {
    const { type } = multipart([]);
    const boundary = boundaryOf(type);
    // Data made of near misses: what comes right before, and almost is, a delimiter.
    const tricky = `\r\r\n\r\n--${boundary.slice(0, -1)}\r\n-\r\n--`;
    const body = Buffer.from(
      `ignored\r\n--${boundary}\r\nContent-Disposition: form-data; name="meta"\r\n\r\n${tricky}\r\n--${boundary}\r\n` +
        `content-type: application/zip\r\ncontent-disposition: form-data; filename="a;b"; name=bundle\r\n\r\n\r\n--${boundary}--\r\nignored`,
    );
    for (let step = 1; step <= body.length; step++)
      assert.deepEqual(await parse(type, body, step), [["meta", tricky], ["bundle", ""]], `chunks of ${step}`);
  });

  test("refuses a body that stops early or has endless headers", async () => {
    const { type, body } = multipart([{ name: "meta", data: "x" }]);
    await assert.rejects(parse(type, body.subarray(0, -6), 7), { status: 400 });
    const endless = Buffer.from(`--${boundaryOf(type)}\r\nX: ${"y".repeat(10_000)}`);
    await assert.rejects(parse(type, endless, 100), { status: 400 });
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
    return { into, run: () => unzip(bundle, into, limit) };
  };
  const data = Buffer.from("hello");

  test("writes plain files that cannot run, in their folders", () => {
    const { into, run } = unpack(zip([{ name: "logs/a.txt", data }, { name: "run.sh", data, mode: 0o100755 }, { name: "link", data: Buffer.from("/etc/passwd"), mode: 0o120777 }]));
    run();
    assert.equal(readFileSync(join(into, "logs/a.txt"), "utf8"), "hello");
    assert.equal(statSync(join(into, "run.sh")).mode & 0o777, 0o600);
    assert.equal(readFileSync(join(into, "link"), "utf8"), "/etc/passwd", "a link is written as the text it holds");
  });

  for (const name of ["../escaped", "a/../../escaped", "/escaped", "a//b", "..\\escaped", "./a", "a‮txt", "a\u0000b", ""])
    test(`refuses the name ${JSON.stringify(name)}`, () => {
      const { into, run } = unpack(zip([{ name, data }]));
      assert.throws(run, /unsafe file name/);
      assert.deepEqual(readdirSync(into), []);
      assert.ok(!existsSync(join(scratch, "escaped")));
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
