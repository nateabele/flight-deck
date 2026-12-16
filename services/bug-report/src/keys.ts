// Where a report lives. Shared with scripts/fetch-report.ts, so nothing here may need the Workers
// runtime.

export const BUCKET = "flight-deck-bug-reports";
export const RETENTION_DAYS = 90;
const DAY = 86_400_000;

export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const REFERENCE = /^FD-[2-9A-HJKMNP-Z]{8}$/;

export const toHex = (bytes: ArrayBuffer): string =>
  [...new Uint8Array(bytes)].map((byte) => byte.toString(16).padStart(2, "0")).join("");

/** Read aloud or copied by hand, so no 0/O or 1/I/L. */
const ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ";

/** Derived from the id, so a retry gets the same reference. Keyed, because senders choose their ids: with
 *  a plain hash anybody could search for an id whose reference is somebody else's. 31^8 is about 850
 *  billion, so a clash by accident will not happen; src/index.ts refuses one all the same. */
export async function referenceFor(id: string, key: string): Promise<string> {
  const text = new TextEncoder();
  const hmac = { name: "HMAC", hash: "SHA-256" };
  const secret = await crypto.subtle.importKey("raw", text.encode(key), hmac, false, ["sign"]);
  const hash = new Uint8Array(await crypto.subtle.sign("HMAC", secret, text.encode(id)));
  let number = hash.reduce((sum, byte) => (sum << 8n) | BigInt(byte), 0n);
  let reference = "FD-";
  for (let count = 0; count < 8; count++) {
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

/** The reports whose email failed. One object with a fixed name, because wrangler cannot list a bucket. */
export const UNSENT_KEY = "email-failed.json";

export const dayOf = (time: number): string => new Date(time).toISOString().slice(0, 10);

export const startOfDay = (time: number): number => time - (time % DAY);

export const expiryOf = (receivedAt: number): number => receivedAt + RETENTION_DAYS * DAY;

export const secondsUntilTomorrow = (now: number): number => Math.ceil((startOfDay(now) + DAY - now) / 1000);
