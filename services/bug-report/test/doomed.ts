// The Worker with two ways to come to grief that a test can time exactly.
//
// `die` kills the ledger's process where it stands, as running out of CPU or memory does. Its
// storage survives, and so does its alarm, but nothing that was still to be done gets done.
//
// `?hangup` is a sender who leaves just as the first byte reaches R2. Cloudflare then stops the
// request, and only what was handed to `waitUntil` by that moment is sure to finish. Local workerd
// does not pass a hang-up on, so this waits for exactly those promises and answers at once.
import worker, { Ledger as RealLedger } from "../src/index.ts";

export class Ledger extends RealLedger {
  die(): void {
    this.ctx.abort("killed by the test");
  }
  /** A test cannot wait five minutes for the alarm, but it can check when it is due and ring it. */
  alarmAt(): Promise<number | null> {
    return this.ctx.storage.getAlarm();
  }
  ring(): Promise<void> {
    return this.alarm();
  }
}

export default {
  async fetch(request, env, ctx): Promise<Response> {
    if (!new URL(request.url).searchParams.has("hangup")) return worker.fetch(request, env, ctx);
    const bucket = env.REPORTS as unknown as Fetcher;
    const writes = async () => ((await (await bucket.fetch("https://bucket/")).json()) as { writes: number }).writes;
    const kept: Promise<unknown>[] = [];
    const doomed = { waitUntil: (promise: Promise<unknown>) => void kept.push(promise) } as ExecutionContext;
    const before = await writes();
    worker.fetch(request, env, doomed).catch(() => {});
    while ((await writes()) === before) await scheduler.wait(5);
    await Promise.all([...kept]);
    return Response.json({ kept: kept.length });
  },
} satisfies ExportedHandler<Env>;
