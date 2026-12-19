// A real R2 bucket that counts the writes Cloudflare would bill, and fails or dawdles when told to:
// `?fail=1` makes the next `put` fail
// (`&after=1`: the one after it), `?delay=500` makes every write take that long, and
// `?hang=2` writes twice and then does not come back.
import { WorkerEntrypoint } from "cloudflare:workers";

let writes = 0;
let failures = 0;
let after = 0;
let delay = 0;
let hang = 0;

async function write(): Promise<void> {
  writes++;
  if (delay) await scheduler.wait(delay);
}

export default class Bucket extends WorkerEntrypoint<{ REAL: R2Bucket }> {
  async put(key: string, value: string | Uint8Array): Promise<void> {
    await write();
    if (failures > 0 && after-- <= 0) {
      failures--;
      throw new Error("R2 is having a moment");
    }
    await this.env.REAL.put(key, value);
    if (hang > 0 && --hang === 0) await scheduler.wait(30_000);
  }
  async head(key: string): Promise<object | null> {
    return (await this.env.REAL.head(key)) && {};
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
    after = Number(searchParams.get("after") ?? 0);
    hang = Number(searchParams.get("hang") ?? hang);
    delay = Number(searchParams.get("delay") ?? delay);
    return Response.json({ writes });
  }
}
