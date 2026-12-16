// The rules of the ledger, over any SQLite that can `exec`. Apart from the Durable Object that runs
// them so the day and the 90 days can be tested without waiting for them.

import { dayOf, expiryOf, secondsUntilTomorrow, startOfDay } from "./keys.ts";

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
export type Lapsed = Unsent & { id: string; stored: boolean };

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
    // The Free plan allows 5 million rows read and 100,000 written a day, so nothing may scan 90 days
    // of reports for each request, or rewrite them all each night.
    sql.exec("CREATE INDEX IF NOT EXISTS reports_claimed_at ON reports (claimed_at)");
    // The reports that nobody has been emailed about. A table of its own and not a column, because the
    // first version's ledger is live and CREATE TABLE IF NOT EXISTS would not give it one.
    sql.exec(`CREATE TABLE IF NOT EXISTS mail (
      id TEXT PRIMARY KEY, reference TEXT NOT NULL, received_at INTEGER NOT NULL, claimed_at INTEGER NOT NULL,
      listed INTEGER NOT NULL DEFAULT 0)`);
    sql.exec("CREATE INDEX IF NOT EXISTS mail_received_at ON mail (received_at)");
    sql.exec("CREATE INDEX IF NOT EXISTS mail_waiting ON mail (claimed_at) WHERE listed = 0");
    sql.exec(`CREATE TABLE IF NOT EXISTS days (
      day TEXT PRIMARY KEY, salt TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0)`);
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

  /** Judges again, now that the size is known, and takes the place if there is one. Deciding and
   *  taking are one synchronous step, so reports that finish together cannot share the last place.
   *  `receivedAt` is when the upload began, which can be many minutes ago on a slow line: it dates
   *  the report, and `now` dates the claim.
   *
   *  Marks it as not emailed in the same step. A mark made when an email fails would never be made
   *  for a process that was killed first. */
  claim(claim: Claim, reference: string, network: string, limits: Limits, receivedAt: number, now: number): Verdict {
    const verdict = this.#judge(claim, network, limits, now);
    if (verdict.kind === "new") {
      this.#sql.exec(
        "INSERT OR REPLACE INTO reports (id, sha256, bytes, network, received_at, claimed_at) VALUES (?, ?, ?, ?, ?, ?)",
        claim.id, claim.sha256, claim.bytes, network, receivedAt, now,
      );
      this.#sql.exec(
        "INSERT OR REPLACE INTO mail (id, reference, received_at, claimed_at) VALUES (?, ?, ?, ?)",
        claim.id, reference, receivedAt, now,
      );
    }
    return verdict;
  }

  confirm(id: string): void {
    this.#sql.exec("UPDATE reports SET stored = 1 WHERE id = ?", id);
  }

  release(id: string): void {
    this.#sql.exec("DELETE FROM reports WHERE id = ?", id);
    this.#sql.exec("DELETE FROM mail WHERE id = ?", id);
  }

  emailed(id: string): void {
    this.#sql.exec("DELETE FROM mail WHERE id = ?", id);
  }

  listed(id: string): void {
    this.#sql.exec("UPDATE mail SET listed = 1 WHERE id = ?", id);
  }

  /** The reports known to have had no email, and this one, latest first. Not those still waiting,
   *  whose email may be on its way. The limit is far more than anybody would read, and keeps the list
   *  small if email is never set up. */
  unsentWith(id: string): Unsent[] {
    return this.#sql
      .exec("SELECT reference, received_at FROM mail WHERE listed = 1 OR id = ? ORDER BY received_at DESC LIMIT 500", id)
      .toArray()
      .map((row) => ({ reference: String(row.reference), receivedAt: Number(row.received_at) }));
  }

  /** Reports whose process should long have finished with them. */
  lapsed(now: number): Lapsed[] {
    return this.#sql
      .exec(
        `SELECT mail.id, mail.reference, mail.received_at, reports.stored FROM mail JOIN reports USING (id)
         WHERE mail.listed = 0 AND mail.claimed_at <= ? ORDER BY mail.claimed_at`,
        now - CLAIM_LASTS,
      )
      .toArray()
      .map((row) => ({ id: String(row.id), reference: String(row.reference), receivedAt: Number(row.received_at), stored: Boolean(row.stored) }));
  }

  /** When there will next be something to settle or to forget. Never sooner than a minute from now:
   *  a report that cannot be settled yet would otherwise set the alarm off without end. */
  nextAlarm(now: number): number {
    const midnight = now + (secondsUntilTomorrow(now) + 60) * 1000;
    const [waiting] = this.#sql.exec("SELECT MIN(claimed_at) AS since FROM mail WHERE listed = 0").toArray();
    if (waiting?.since == null) return midnight;
    return Math.min(midnight, Math.max(Number(waiting.since) + CLAIM_LASTS, now + 60_000));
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
    this.#sql.exec("UPDATE reports SET network = NULL WHERE claimed_at < ? AND network IS NOT NULL", startOfDay(now));
    this.#sql.exec("DELETE FROM reports WHERE received_at <= ?", now - expiryOf(0));
    this.#sql.exec("DELETE FROM mail WHERE received_at <= ?", now - expiryOf(0));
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
