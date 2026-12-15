// A real R2 bucket whose first `put` fails, as R2 does now and then. The multipart upload before it
// has already worked, so this is the moment when half a report exists.
import { RpcTarget, WorkerEntrypoint } from "cloudflare:workers";

let failed = false;

class Upload extends RpcTarget {
  readonly #upload: R2MultipartUpload;
  constructor(upload: R2MultipartUpload) {
    super();
    this.#upload = upload;
  }
  async uploadPart(number: number, part: Uint8Array): Promise<R2UploadedPart> {
    const { partNumber, etag } = await this.#upload.uploadPart(number, part);
    return { partNumber, etag };
  }
  async complete(parts: R2UploadedPart[]): Promise<void> {
    await this.#upload.complete(parts);
  }
  async abort(): Promise<void> {
    await this.#upload.abort();
  }
}

export default class FlakyBucket extends WorkerEntrypoint<{ REAL: R2Bucket }> {
  async createMultipartUpload(key: string): Promise<Upload> {
    return new Upload(await this.env.REAL.createMultipartUpload(key));
  }
  async put(key: string, value: string): Promise<void> {
    if (!failed) {
      failed = true;
      throw new Error("R2 is having a moment");
    }
    await this.env.REAL.put(key, value);
  }
  async delete(keys: string[]): Promise<void> {
    await this.env.REAL.delete(keys);
  }
}
