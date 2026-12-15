// A real R2 bucket that counts the writes Cloudflare would bill, and fails or dawdles when told to:
// `?fail=1` makes the next `put` fail, `?delay=500` makes every write take that long.
import { RpcTarget, WorkerEntrypoint } from "cloudflare:workers";

let writes = 0;
let failures = 0;
let delay = 0;

async function write(): Promise<void> {
  writes++;
  if (delay) await scheduler.wait(delay);
}

class Upload extends RpcTarget {
  readonly #upload: R2MultipartUpload;
  constructor(upload: R2MultipartUpload) {
    super();
    this.#upload = upload;
  }
  async uploadPart(number: number, part: Uint8Array): Promise<R2UploadedPart> {
    await write();
    const { partNumber, etag } = await this.#upload.uploadPart(number, part);
    return { partNumber, etag };
  }
  async complete(parts: R2UploadedPart[]): Promise<void> {
    await write();
    await this.#upload.complete(parts);
  }
  async abort(): Promise<void> {
    await this.#upload.abort();
  }
}

export default class Bucket extends WorkerEntrypoint<{ REAL: R2Bucket }> {
  async createMultipartUpload(key: string): Promise<Upload> {
    await write();
    return new Upload(await this.env.REAL.createMultipartUpload(key));
  }
  async put(key: string, value: string | Uint8Array): Promise<void> {
    await write();
    if (failures > 0) {
      failures--;
      throw new Error("R2 is having a moment");
    }
    await this.env.REAL.put(key, value);
  }
  async get(key: string): Promise<{ json: () => Promise<unknown> } | null> {
    const object = await this.env.REAL.get(key);
    if (!object) return null;
    const text = await object.text();
    return { json: async () => JSON.parse(text) };
  }
  async delete(keys: string[]): Promise<void> {
    await this.env.REAL.delete(keys);
  }

  override async fetch(request: Request): Promise<Response> {
    const { searchParams } = new URL(request.url);
    failures = Number(searchParams.get("fail") ?? failures);
    delay = Number(searchParams.get("delay") ?? delay);
    return Response.json({ writes });
  }
}
