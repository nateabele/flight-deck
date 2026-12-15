// Where a report lives. Shared with scripts/fetch-report.ts, so nothing here may need the Workers
// runtime.

export const BUCKET = "flight-deck-bug-reports";
export const RETENTION_DAYS = 90;
const DAY = 86_400_000;

export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const REFERENCE = /^FD-[2-9A-HJKMNP-Z]{6}$/;

/** Read aloud or copied by hand, so no 0/O or 1/I/L. */
const ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ";

/** Derived from the id alone, so a retry gets the same reference with nothing to look up. 31^6 is
 *  about 890 million: at the daily limit for all 90 days a clash is unlikely, and it would only
 *  point the reference at the later report. The id always finds its own. */
export async function referenceFor(id: string): Promise<string> {
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(id)));
  let number = hash.reduce((sum, byte) => (sum << 8n) | BigInt(byte), 0n);
  let reference = "FD-";
  for (let count = 0; count < 6; count++) {
    reference += ALPHABET[Number(number % BigInt(ALPHABET.length))];
    number /= BigInt(ALPHABET.length);
  }
  return reference;
}

/** Only ever called with an id that matched `UUID`: sender text never reaches an object key. */
export function folderFor(id: string, receivedAt: number): string {
  const [year, month] = new Date(receivedAt).toISOString().split("-");
  return `reports/${year}/${month}/${id}`;
}

export const pointerKey = (reference: string): string => `references/${reference}.json`;

export const dayOf = (time: number): string => new Date(time).toISOString().slice(0, 10);

export const startOfDay = (time: number): number => time - (time % DAY);

export const expiryOf = (receivedAt: number): number => receivedAt + RETENTION_DAYS * DAY;

export const secondsUntilTomorrow = (now: number): number => Math.ceil((startOfDay(now) + DAY - now) / 1000);
