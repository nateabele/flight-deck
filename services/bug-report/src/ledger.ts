import { DurableObject } from "cloudflare:workers";
import { sendEmail } from "./email.ts";
import { UNSENT_KEY, dayOf, expiryOf, folderFor, pointerKey, referenceFor, toHex } from "./keys.ts";
import { LedgerBook, type Claim, type Limits, type Verdict } from "./ledger-book.ts";
import type { ReportMeta } from "./meta.ts";

/** Each holds its bundle, of up to 2 MB, and the object has 128 MB. */
const MAX_AT_ONCE = 16;

export type Report = { meta: ReportMeta; bundle: Uint8Array; network: string; limits: Limits; receivedAt: number };
export type Outcome = Verdict | { kind: "kept"; receivedAt: number } | { kind: "wrong-hash" } | { kind: "taken" };

/** One object for the whole service. It decides what may be stored, and stores it.
 *
 *  It decides because the daily limits need one count: KV and the rate-limit binding are only
 *  eventually right, and each place in the world would keep its own. It stores because the Workers Free
 *  plan stops a request at 10 ms of CPU and a Durable Object at 30 s. Most reports are the first in
 *  hours, and the first run of this code took 7 to 14 ms where the next takes 1.
 *
 *  It has one thread, but nothing here holds it for long: a report arrives whole, however slow its
 *  sender was, and other calls run while one waits for R2 or the email. */
export class Ledger extends DurableObject<Env> {
  readonly #book = new LedgerBook(this.ctx.storage.sql);
  /** Reports being stored, emailed or settled in this process. The claim in the database outlives
   *  the process, so it cannot say whether anybody is still at work on a report. */
  readonly #busy = new Set<string>();
  #listing: Promise<void> = Promise.resolve();

  async begin(claim: Claim, network: string, limits: Limits): Promise<{ verdict: Verdict; reference: string }> {
    const reference = await referenceFor(claim.id, this.#book.referenceKey());
    const disguised = await this.#disguise(network);
    const verdict = this.#book.begin(claim, disguised, limits, Date.now());
    if (verdict.kind === "new" && this.#busy.size >= MAX_AT_ONCE) return { verdict: { kind: "storing" }, reference };
    return { verdict, reference };
  }

  /** Everything that follows `begin`: the hash, the claim, R2 and the email. */
  async keep(report: Report): Promise<Outcome> {
    const { id } = report.meta;
    if (this.#busy.has(id) || this.#busy.size >= MAX_AT_ONCE) return { kind: "storing" };
    this.#busy.add(id);
    const work = this.#storeAndTell(report).finally(() => this.#busy.delete(id));
    this.ctx.waitUntil(work.catch(() => {})); // A sender who hangs up must not leave it half done.
    return work;
  }

  override async alarm(): Promise<void> {
    const left = this.#book.tidy(Date.now());
    await this.#settle();
    if (left) await this.#wake();
  }

  /** Finishes for a process that was killed. A report that had all its objects is stored, though
   *  nobody was told; anything less is cleared away, since its sender never got a yes. If this is
   *  killed as well, or R2 fails, the alarm runs again. */
  async #settle(): Promise<void> {
    for (const { id, reference, receivedAt, stored } of this.#book.lapsed(Date.now())) {
      if (this.#busy.has(id)) continue;
      this.#busy.add(id);
      try {
        if (!stored && !(await this.#isWhole(id, reference, receivedAt))) {
          await this.#clear(id, reference, receivedAt);
          continue;
        }
        this.#book.confirm(id);
        await this.#listUnsent(id);
        console.error({ event: "settled-after-a-crash", reference });
      } finally {
        this.#busy.delete(id);
      }
    }
  }

  async #storeAndTell(report: Report): Promise<Outcome> {
    const { meta, bundle, receivedAt } = report;
    const { id } = meta;
    const reference = await referenceFor(id, this.#book.referenceKey());
    const outcome = await this.#store(report, reference);
    if (outcome.kind !== "kept") return outcome;

    console.log({ event: "stored", reference, kind: meta.kind, area: meta.area, bytes: bundle.length });
    if (await sendEmail(this.env, meta, reference, dayOf(expiryOf(receivedAt)), bundle.length)) this.#book.emailed(id);
    else
      await this.#listUnsent(id).catch(() => {
        console.error({ event: "email-failure-not-listed", reference }); // The alarm will list it.
      });
    return outcome;
  }

  async #store({ meta, bundle, network, limits, receivedAt }: Report, reference: string): Promise<Outcome> {
    const { id, sha256 } = meta;
    if (toHex(await crypto.subtle.digest("SHA-256", bundle)) !== sha256) return { kind: "wrong-hash" };

    // Before the claim and outside the clean-up below, which deletes the pointer: it must never be
    // another report's.
    const pointed = await this.#pointsAt(reference);
    if (pointed !== undefined && pointed !== id) return { kind: "taken" };

    const disguised = await this.#disguise(network);
    const claim = { id, sha256, bytes: bundle.length };
    const verdict = this.#book.claim(claim, reference, disguised, limits, receivedAt, Date.now());
    if (verdict.kind !== "new") return verdict;

    const folder = folderFor(id, receivedAt);
    try {
      await this.#wake(); // From here on somebody has to finish this, even if it is not us.
      const expires = dayOf(expiryOf(receivedAt));
      const record = { ...meta, reference, receivedAt: new Date(receivedAt).toISOString(), expires, bundleBytes: bundle.length };
      await this.env.REPORTS.put(`${folder}/bundle.zip`, bundle, { httpMetadata: { contentType: "application/zip" } });
      await this.#putJson(`${folder}/meta.json`, record);
      await this.#putJson(pointerKey(reference), { id, folder }); // Last: `#isWhole` relies on it.
    } catch (error) {
      // A 5xx tells the sender to try again, so half a report has to go.
      await this.#clear(id, reference, receivedAt).catch(() => {});
      throw error;
    }
    this.#book.confirm(id);
    return { kind: "kept", receivedAt };
  }

  /** The objects first: if that fails the claim stays, and the alarm comes back for it. */
  async #clear(id: string, reference: string, receivedAt: number): Promise<void> {
    const folder = folderFor(id, receivedAt);
    const keys = [`${folder}/bundle.zip`, `${folder}/meta.json`];
    if ((await this.#pointsAt(reference)) === id) keys.push(pointerKey(reference));
    await this.env.REPORTS.delete(keys);
    this.#book.release(id);
  }

  /** The pointer is written last, but an earlier try may have left one, so it is not enough alone. */
  async #isWhole(id: string, reference: string, receivedAt: number): Promise<boolean> {
    if ((await this.#pointsAt(reference)) !== id) return false;
    const folder = folderFor(id, receivedAt);
    const found = await Promise.all(["bundle.zip", "meta.json"].map((name) => this.env.REPORTS.head(`${folder}/${name}`)));
    return found.every((object) => object !== null);
  }

  async #pointsAt(reference: string): Promise<string | undefined> {
    const pointer = await this.env.REPORTS.get(pointerKey(reference));
    return pointer ? ((await pointer.json()) as { id: string }).id : undefined;
  }

  /** One at a time, so that an older list is never written over a newer one. */
  #listUnsent(id: string): Promise<void> {
    const listed = this.#listing.then(async () => {
      await this.#putJson(UNSENT_KEY, this.#book.unsentWith(id));
      this.#book.listed(id);
    });
    this.#listing = listed.catch(() => {});
    return listed;
  }

  async #putJson(key: string, value: unknown): Promise<void> {
    await this.env.REPORTS.put(key, JSON.stringify(value, null, 2), { httpMetadata: { contentType: "application/json" } });
  }

  async #disguise(network: string): Promise<string> {
    const salt = this.#book.saltFor(Date.now());
    await this.#wake(); // The salt is the first thing a day writes, and it has to go at midnight.
    return toHex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${salt} ${network}`)));
  }

  async #wake(): Promise<void> {
    const next = this.#book.nextAlarm(Date.now());
    const current = await this.ctx.storage.getAlarm();
    if (current === null || current > next) await this.ctx.storage.setAlarm(next);
  }
}
