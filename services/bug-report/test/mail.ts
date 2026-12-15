// Stands in for Cloudflare's email binding: same `send` call, but it keeps what it was given, and an
// address that starts with "broken" fails the way an address Cloudflare will not send to does, and one
// that starts with "slow" takes half a minute.
import { WorkerEntrypoint } from "cloudflare:workers";

const sent: unknown[] = [];

export default class Mail extends WorkerEntrypoint {
  async send(message: { to: string }): Promise<{ messageId: string }> {
    if (message.to.startsWith("broken")) throw new Error(`${message.to} is not a verified address`);
    if (message.to.startsWith("slow")) await scheduler.wait(30_000);
    sent.push(message);
    return { messageId: String(sent.length) };
  }

  override async fetch(): Promise<Response> {
    return Response.json(sent);
  }
}
