import { DurableObject } from "cloudflare:workers";
import { referenceFor, secondsUntilTomorrow } from "./keys.ts";
import { type Claim, LedgerBook, type Limits, type Unsent, type Verdict } from "./ledger-book.ts";

/** One object for the whole service. KV and the rate-limit binding were rejected for the daily
 *  limits: both are only eventually right, and each place in the world would keep its own count. */
export class Ledger extends DurableObject {
  readonly #book = new LedgerBook(this.ctx.storage.sql);

  async begin(claim: Claim, network: string, limits: Limits): Promise<{ verdict: Verdict; reference: string }> {
    const reference = await referenceFor(claim.id, this.#book.referenceKey());
    const disguised = await this.#disguise(network);
    return { verdict: this.#book.begin(claim, disguised, limits, Date.now()), reference };
  }

  startLarge(limit: number): boolean {
    return this.#book.startLarge(limit, Date.now());
  }

  async claim(claim: Claim, network: string, limits: Limits, receivedAt: number): Promise<Verdict> {
    const disguised = await this.#disguise(network);
    return this.#book.claim(claim, disguised, limits, receivedAt, Date.now());
  }

  confirm(id: string): void {
    this.#book.confirm(id);
  }

  emailFailed(id: string, reference: string): Unsent[] {
    return this.#book.emailFailed(id, reference);
  }

  release(id: string): void {
    this.#book.release(id);
  }

  override async alarm(): Promise<void> {
    if (this.#book.tidy(Date.now())) await this.#tidyTomorrow();
  }

  async #disguise(network: string): Promise<string> {
    const salt = this.#book.saltFor(Date.now());
    // The salt is the first thing a day writes, so this is where the day's clean-up is booked.
    if ((await this.ctx.storage.getAlarm()) === null) await this.#tidyTomorrow();
    const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${salt} ${network}`));
    return [...new Uint8Array(hash)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  async #tidyTomorrow(): Promise<void> {
    const now = Date.now();
    await this.ctx.storage.setAlarm(now + (secondsUntilTomorrow(now) + 60) * 1000);
  }
}
