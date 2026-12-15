import { Refusal } from "./refusal.ts";

/** R2 wants every part but the last to be the same size, and at least this. */
const PART_BYTES = 5 * 1024 * 1024;
const ZIP_MAGIC = [0x50, 0x4b, 0x03, 0x04];
const ZIP = { httpMetadata: { contentType: "application/zip" } };

/** Takes the bundle in, hashing it, and writes to R2 as late as it can: R2 bills each write, and a
 *  sender can have any number of bundles refused. One that fits in a part is held in memory and
 *  written by `store`, once the hash is right and the ledger has agreed. A larger one has to start
 *  sooner, because the isolate's 128 MB could not hold a few of them whole; `allowLarge` limits how
 *  many times a day that happens, and nothing is visible in the bucket until `store`. */
export class Bundle {
  bytes = 0;
  readonly #bucket: R2Bucket;
  readonly #key: string;
  readonly #allowLarge: () => Promise<void>;
  readonly #hash = new crypto.DigestStream("SHA-256");
  readonly #hasher = this.#hash.getWriter();
  readonly #part = new Uint8Array(PART_BYTES);
  readonly #sent: R2UploadedPart[] = [];
  #filled = 0;
  #upload: R2MultipartUpload | undefined;

  constructor(bucket: R2Bucket, key: string, allowLarge: () => Promise<void>) {
    this.#bucket = bucket;
    this.#key = key;
    this.#allowLarge = allowLarge;
    this.#hash.digest.catch(() => {}); // `discard` rejects it, and nobody is waiting by then.
  }

  async write(chunk: Uint8Array): Promise<void> {
    await this.#hasher.write(chunk);
    for (let at = 0; at < chunk.length; ) {
      // Sent only when there is more to come, so the last part always waits for `store`.
      if (this.#filled === PART_BYTES) await this.#sendPart();
      const taken = Math.min(chunk.length - at, PART_BYTES - this.#filled);
      this.#part.set(chunk.subarray(at, at + taken), this.#filled);
      at += taken;
      this.#filled += taken;
      if (this.bytes < ZIP_MAGIC.length && this.#filled >= ZIP_MAGIC.length) this.#checkMagic();
      this.bytes += taken;
    }
  }

  /** Call once the part has ended. */
  async sha256(): Promise<string> {
    if (this.bytes < ZIP_MAGIC.length) throw notAZip();
    await this.#hasher.close();
    return [...new Uint8Array(await this.#hash.digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  async store(): Promise<void> {
    if (this.#upload) {
      await this.#sendPart();
      await this.#upload.complete(this.#sent);
    } else await this.#bucket.put(this.#key, this.#part.subarray(0, this.#filled), ZIP);
  }

  /** Harmless after `store`. */
  async discard(): Promise<void> {
    await Promise.allSettled([this.#hasher.abort(), this.#upload?.abort()]);
  }

  #checkMagic(): void {
    if (ZIP_MAGIC.some((byte, at) => this.#part[at] !== byte)) throw notAZip();
  }

  async #sendPart(): Promise<void> {
    if (!this.#upload) {
      await this.#allowLarge();
      this.#upload = await this.#bucket.createMultipartUpload(this.#key, ZIP);
    }
    this.#sent.push(await this.#upload.uploadPart(this.#sent.length + 1, this.#part.subarray(0, this.#filled)));
    this.#filled = 0;
  }
}

const notAZip = (): Refusal => new Refusal(400, "bundle must be a zip with at least one file");
