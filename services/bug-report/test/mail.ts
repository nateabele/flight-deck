// Stands in for Cloudflare's email binding: same `send` call, but it keeps what it was given, and an
// address that starts with "broken" fails the way an address Cloudflare will not send to does, and one
// that starts with "slow" takes half a minute, as every one does after
// `?hang=1`. `?asked` says how many it was asked to send.
import { WorkerEntrypoint } from "cloudflare:workers";

const sent: unknown[] = [];
let asked = 0;
let hang = false;

export default class Mail extends WorkerEntrypoint {
  async send(message: { to: string }): Promise<{ messageId: string }> {
    asked++;
    if (message.to.startsWith("broken")) throw new Error(`${message.to} is not a verified address`);
    if (hang || message.to.startsWith("slow")) await scheduler.wait(30_000);
    sent.push(message);
    return { messageId: String(sent.length) };
  }

  override async fetch(request: Request): Promise<Response> {
    const { searchParams } = new URL(request.url);
    if (searchParams.has("hang")) hang = searchParams.get("hang") === "1";
    return Response.json(searchParams.has("asked") ? asked : sent);
  }
}
