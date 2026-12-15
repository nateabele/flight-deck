// The Worker as it fares when the sender hangs up just as the first byte reaches R2. Cloudflare then
// stops the request, and only what was handed to `waitUntil` by that moment is sure to finish. Local
// workerd does not pass a hang-up on, so this waits for exactly those promises and answers at once.
import worker from "../src/index.ts";

export { Ledger } from "../src/index.ts";

export default {
  async fetch(request, env): Promise<Response> {
    const bucket = env.REPORTS as unknown as Fetcher;
    const writes = async () => ((await (await bucket.fetch("https://bucket/")).json()) as { writes: number }).writes;
    const kept: Promise<unknown>[] = [];
    const ctx = { waitUntil: (promise: Promise<unknown>) => void kept.push(promise) } as ExecutionContext;
    const before = await writes();
    worker.fetch(request, env, ctx).catch(() => {});
    while ((await writes()) === before) await scheduler.wait(5);
    await Promise.all([...kept]);
    return Response.json({ kept: kept.length });
  },
} satisfies ExportedHandler<Env>;
