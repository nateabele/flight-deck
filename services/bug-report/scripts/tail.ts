// Reads what `wrangler tail --format json` prints: one indented object for each time Cloudflare ran
// the Worker or its Durable Object. Takes only what a report of costs needs, because an event also
// carries the sender's address.

export type Run = { what: string; outcome: string; cpuMs: number; wallMs: number };

type Event = {
  outcome?: string;
  cpuTime?: number;
  wallTime?: number;
  eventTimestamp?: number;
  event?: { request?: { method?: string; url?: string }; response?: { status?: number }; rpcMethod?: string; scheduledTime?: unknown } | null;
};

export function runsIn(printed: string): Run[] {
  // Inside an object every line is indented and a line break in a string is escaped, so a brace at the
  // start of a line can only begin or end one.
  const events = [...printed.matchAll(/^\{\n[\s\S]*?^\}$/gm)].map(([text]) => JSON.parse(text) as Event);
  return events
    .sort((one, other) => (one.eventTimestamp ?? 0) - (other.eventTimestamp ?? 0))
    .map(({ event, outcome, cpuTime, wallTime }) => {
      const { request, response, rpcMethod } = event ?? {};
      const path = request?.url ? ` ${new URL(request.url).pathname}` : "";
      const what = rpcMethod ? `ledger.${rpcMethod}` : request ? `${request.method}${path} ${response?.status ?? ""}`.trim() : "other";
      return { what, outcome: outcome ?? "unknown", cpuMs: cpuTime ?? NaN, wallMs: wallTime ?? NaN };
    });
}
