// The rules of the ledger, over any SQLite that can `exec`. Apart from the Durable Object that runs
// them so the day and the 90 days can be tested without waiting for them.

import { dayOf, expiryOf, startOfDay } from "./keys.ts";

export interface Sql {
  exec(query: string, ...bindings: (string | number | null)[]): { toArray(): Record<string, unknown>[] };
}

export type Claim = { id: string; sha256: string; bytes: number };
export type Limits = { reports: number; bytes: number; perNetwork: number };
export type Verdict =
  | { kind: "new" }
  | { kind: "stored"; receivedAt: number }
  | { kind: "storing" }
  | { kind: "conflict" }
  | { kind: "full" };

/** Storing takes a second or two. A claim this old belongs to a Worker that died, and without this
 *  its report could never be sent again. */
const CLAIM_LASTS = 5 * 60_000;

export class LedgerBook {
  readonly #sql: Sql;

  constructor(sql: Sql) {
    this.#sql = sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS reports (
      id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, bytes INTEGER NOT NULL, network TEXT,
      received_at INTEGER NOT NULL, claimed_at INTEGER NOT NULL, stored INTEGER NOT NULL DEFAULT 0)`);
    sql.exec("CREATE INDEX IF NOT EXISTS reports_claimed_at ON reports (claimed_at)");
    sql.exec("CREATE TABLE IF NOT EXISTS salts (day TEXT PRIMARY KEY, salt TEXT NOT NULL)");
  }

  /** What would happen to this report now. Asked before the bundle is read, when its size is not
   *  known yet, so that a retry or a full day does not cost an upload. */
  judge(claim: Claim, network: string, limits: Limits, now: number): Verdict {
    const [known] = this.#sql.exec("SELECT sha256, received_at, claimed_at, stored FROM reports WHERE id = ?", claim.id).toArray();
    if (known && (known.stored || now - Number(known.claimed_at) < CLAIM_LASTS)) {
      if (known.sha256 !== claim.sha256) return { kind: "conflict" };
      return known.stored ? { kind: "stored", receivedAt: Number(known.received_at) } : { kind: "storing" };
    }
    const [today] = this.#sql
      .exec(
        `SELECT COUNT(*) AS reports, COALESCE(SUM(bytes), 0) AS bytes, COALESCE(SUM(network = ?), 0) AS mine
         FROM reports WHERE claimed_at >= ? AND id <> ?`,
        network, startOfDay(now), claim.id,
      )
      .toArray();
    const full =
      Number(today!.reports) >= limits.reports ||
      Number(today!.bytes) + claim.bytes > limits.bytes ||
      Number(today!.mine) >= limits.perNetwork;
    return full ? { kind: "full" } : { kind: "new" };
  }

  /** Judges again, now that the size is known, and takes the place if there is one. Deciding and
   *  taking are one synchronous step, so reports that finish together cannot share the last place.
   *  `receivedAt` is when the upload began, which can be many minutes ago on a slow line: it dates
   *  the report, and `now` dates the claim. */
  claim(claim: Claim, network: string, limits: Limits, receivedAt: number, now: number): Verdict {
    const verdict = this.judge(claim, network, limits, now);
    if (verdict.kind === "new")
      this.#sql.exec(
        "INSERT OR REPLACE INTO reports (id, sha256, bytes, network, received_at, claimed_at) VALUES (?, ?, ?, ?, ?, ?)",
        claim.id, claim.sha256, claim.bytes, network, receivedAt, now,
      );
    return verdict;
  }

  confirm(id: string): void {
    this.#sql.exec("UPDATE reports SET stored = 1 WHERE id = ?", id);
  }

  release(id: string): void {
    this.#sql.exec("DELETE FROM reports WHERE id = ?", id);
  }

  /** A new secret each day. Without one, the hash of an IPv4 address is undone by trying them all. */
  saltFor(now: number): string {
    this.#sql.exec("INSERT OR IGNORE INTO salts (day, salt) VALUES (?, ?)", dayOf(now), crypto.randomUUID());
    return String(this.#sql.exec("SELECT salt FROM salts WHERE day = ?", dayOf(now)).toArray()[0]!.salt);
  }

  /** Forgets who sent what once the day is over, and the report itself when its files expire.
   *  Returns whether anything is left to forget later. */
  tidy(now: number): boolean {
    this.#sql.exec("DELETE FROM salts WHERE day < ?", dayOf(now));
    this.#sql.exec("UPDATE reports SET network = NULL WHERE claimed_at < ?", startOfDay(now));
    this.#sql.exec("DELETE FROM reports WHERE received_at <= ?", now - expiryOf(0));
    return this.#sql.exec("SELECT 1 FROM reports UNION ALL SELECT 1 FROM salts LIMIT 1").toArray().length > 0;
  }
}
