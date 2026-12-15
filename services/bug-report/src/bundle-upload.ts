import { Refusal } from "./refusal.ts";

/** R2 wants every part but the last to be the same size, and at least this. */
const PART_BYTES = 5 * 1024 * 1024;
const ZIP_MAGIC = [0x50, 0x4b, 0x03, 0x04];

/** Streams the bundle into an R2 multipart upload while hashing it. Nothing is visible in the bucket
 *  until `complete`, so a bundle that turns out wrong at its last byte leaves no object behind, and
 *  one report holds one 5 MB part rather than its whole 25 MB. */
export class BundleUpload {
  bytes = 0;
  readonly #bucket: R2Bucket;
  readonly #hash = new crypto.DigestStream("SHA-256");
  readonly #hasher = this.#hash.getWriter();
  readonly #sent: R2UploadedPart[] = [];
  #upload: R2MultipartUpload | undefined;
  #waiting: Uint8Array[] = [];
  #part = new Uint8Array(PART_BYTES);
  #filled = 0;

  constructor(bucket: R2Bucket) {
    this.#bucket = bucket;
    this.#hash.digest.catch(() => {}); // `abort` rejects it, and nobody is waiting by then.
  }

  /** The key needs the id, which is in `meta`. Parts that came first have been waiting for it. */
  async open(key: string): Promise<void> {
    this.#upload = await this.#bucket.createMultipartUpload(key, { httpMetadata: { contentType: "application/zip" } });
    for (const part of this.#waiting.splice(0)) await this.#send(part);
  }

  async write(chunk: Uint8Array): Promise<void> {
    await this.#hasher.write(chunk);
    for (let at = 0; at < chunk.length; ) {
      const taken = Math.min(chunk.length - at, PART_BYTES - this.#filled);
      this.#part.set(chunk.subarray(at, at + taken), this.#filled);
      at += taken;
      this.#filled += taken;
      if (this.bytes < ZIP_MAGIC.length) this.#checkMagic(this.#filled);
      this.bytes += taken;
      if (this.#filled === PART_BYTES) await this.#flush();
    }
  }

  /** Call once the body has ended and `open` has run. Returns the sha256 in hex. */
  async finish(): Promise<string> {
    if (this.bytes < ZIP_MAGIC.length) throw notAZip();
    if (this.#filled > 0) await this.#send(this.#part.subarray(0, this.#filled));
    await this.#hasher.close();
    return [...new Uint8Array(await this.#hash.digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  async complete(): Promise<void> {
    await this.#upload!.complete(this.#sent);
  }

  async abort(): Promise<void> {
    await Promise.allSettled([this.#hasher.abort(), this.#upload?.abort()]);
  }

  #checkMagic(have: number): void {
    if (have >= ZIP_MAGIC.length && ZIP_MAGIC.some((byte, at) => this.#part[at] !== byte)) throw notAZip();
  }

  async #flush(): Promise<void> {
    if (this.#upload) await this.#send(this.#part);
    else {
      this.#waiting.push(this.#part);
      this.#part = new Uint8Array(PART_BYTES);
    }
    this.#filled = 0;
  }

  async #send(part: Uint8Array): Promise<void> {
    this.#sent.push(await this.#upload!.uploadPart(this.#sent.length + 1, part));
  }
}

const notAZip = (): Refusal => new Refusal(400, "bundle must be a zip with at least one file");
