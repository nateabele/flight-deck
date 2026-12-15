// The rules of the ledger, over any SQLite that can `exec`. Apart from the Durable Object that runs
// them so the day and the 90 days can be tested without waiting for them.

import { dayOf, expiryOf, startOfDay } from "./keys.ts";

export interface Sql {
  exec(query: string, ...bindings: (string | number | null)[]): { toArray(): Record<string, unknown>[] };
}

export type Claim = { id: string; sha256: string; bytes: number };
export type Limits = { reports: number; bytes: number; perNetwork: number; attempts: number; attemptsPerNetwork: number };
/** `day` is the one the answer is about, since the asker may read it after midnight. */
export type Closed = { kind: "closed"; to: "everyone" | "network"; day: string };
export type Verdict =
  | { kind: "new" }
  | { kind: "stored"; receivedAt: number }
  | { kind: "storing" }
  | { kind: "conflict" }
  | { kind: "full" }
  | Closed;
export type Unsent = { reference: string; receivedAt: number };

/** Storing takes a second or two. A claim this old belongs to a Worker that died, and without this
 *  its report could never be sent again. */
const CLAIM_LASTS = 5 * 60_000;

export class LedgerBook {
  readonly #sql: Sql;

  constructor(sql: Sql) {
    this.#sql = sql;
    sql.exec(`CREATE TABLE IF NOT EXISTS reports (
      id TEXT PRIMARY KEY, sha256 TEXT NOT NULL, bytes INTEGER NOT NULL, network TEXT,
      received_at INTEGER NOT NULL, claimed_at INTEGER NOT NULL, stored INTEGER NOT NULL DEFAULT 0,
      unsent TEXT)`);
    sql.exec("CREATE INDEX IF NOT EXISTS reports_claimed_at ON reports (claimed_at)");
    sql.exec(`CREATE TABLE IF NOT EXISTS days (
      day TEXT PRIMARY KEY, salt TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, large INTEGER NOT NULL DEFAULT 0)`);
    sql.exec(`CREATE TABLE IF NOT EXISTS networks (
      day TEXT NOT NULL, network TEXT NOT NULL, attempts INTEGER NOT NULL, PRIMARY KEY (day, network)) WITHOUT ROWID`);
    sql.exec("CREATE TABLE IF NOT EXISTS keys (name TEXT PRIMARY KEY, value TEXT NOT NULL)");
  }

  /** Counts this attempt and says what would happen to the report now. Asked before the bundle is
   *  read, when its size is not known yet. An attempt costs money whatever becomes of it, so past a
   *  day's number nothing is looked up or written. A network past its own number does not count
   *  against everyone, or one sender could close the day for all of them. */
  begin(claim: Claim, network: string, limits: Limits, now: number): Verdict {
    const day = dayOf(now);
    const [all] = this.#sql.exec("SELECT attempts FROM days WHERE day = ?", day).toArray();
    if (Number(all?.attempts) >= limits.attempts) return { kind: "closed", to: "everyone", day };
    const [mine] = this.#sql.exec("SELECT attempts FROM networks WHERE day = ? AND network = ?", day, network).toArray();
    if (Number(mine?.attempts) >= limits.attemptsPerNetwork) return { kind: "closed", to: "network", day };
    this.#sql.exec("UPDATE days SET attempts = attempts + 1 WHERE day = ?", day);
    this.#sql.exec(
      "INSERT INTO networks (day, network, attempts) VALUES (?, ?, 1) ON CONFLICT DO UPDATE SET attempts = attempts + 1",
      day, network,
    );
    return this.#judge(claim, network, limits, now);
  }

  /** Whether one more bundle may be sent to R2 before its hash is known. Counted when it starts,
   *  since that is when it starts to cost. Opens the day itself: the upload may have begun before
   *  midnight and be the first thing to happen after it. */
  startLarge(limit: number, now: number): boolean {
    this.saltFor(now);
    const query = "UPDATE days SET large = large + 1 WHERE day = ? AND large < ? RETURNING large";
    return this.#sql.exec(query, dayOf(now), limit).toArray().length > 0;
  }

  /** Judges again, now that the size is known, and takes the place if there is one. Deciding and
   *  taking are one synchronous step, so reports that finish together cannot share the last place.
   *  `receivedAt` is when the upload began, which can be many minutes ago on a slow line: it dates
   *  the report, and `now` dates the claim. */
  claim(claim: Claim, network: string, limits: Limits, receivedAt: number, now: number): Verdict {
    const verdict = this.#judge(claim, network, limits, now);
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

  /** Notes that nobody was told of this report, and returns every one like it, latest first. The
   *  limit is far more than anybody would read, and keeps the list small if email is never set up. */
  emailFailed(id: string, reference: string): Unsent[] {
    this.#sql.exec("UPDATE reports SET unsent = ? WHERE id = ?", reference, id);
    return this.#sql
      .exec("SELECT unsent, received_at FROM reports WHERE unsent IS NOT NULL ORDER BY received_at DESC LIMIT 500")
      .toArray()
      .map((row) => ({ reference: String(row.unsent), receivedAt: Number(row.received_at) }));
  }

  /** Opens the day. A new secret for each: without one, the hash of an IPv4 address is undone by
   *  trying them all. */
  saltFor(now: number): string {
    const read = () => this.#sql.exec("SELECT salt FROM days WHERE day = ?", dayOf(now)).toArray()[0]?.salt;
    if (!read()) this.#sql.exec("INSERT INTO days (day, salt) VALUES (?, ?)", dayOf(now), crypto.randomUUID());
    return String(read());
  }

  /** Made here the first time it is needed, so there is no secret to set when deploying. */
  referenceKey(): string {
    const read = () => this.#sql.exec("SELECT value FROM keys WHERE name = 'reference'").toArray()[0]?.value;
    if (!read())
      this.#sql.exec("INSERT INTO keys (name, value) VALUES ('reference', ?)", `${crypto.randomUUID()}${crypto.randomUUID()}`);
    return String(read());
  }

  /** Forgets who sent what once the day is over, and the report itself when its files expire.
   *  Returns whether anything is left to forget later. */
  tidy(now: number): boolean {
    this.#sql.exec("DELETE FROM days WHERE day < ?", dayOf(now));
    this.#sql.exec("DELETE FROM networks WHERE day < ?", dayOf(now));
    this.#sql.exec("UPDATE reports SET network = NULL WHERE claimed_at < ?", startOfDay(now));
    this.#sql.exec("DELETE FROM reports WHERE received_at <= ?", now - expiryOf(0));
    return this.#sql.exec("SELECT 1 FROM reports UNION ALL SELECT 1 FROM days LIMIT 1").toArray().length > 0;
  }

  #judge(claim: Claim, network: string, limits: Limits, now: number): Verdict {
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
}
