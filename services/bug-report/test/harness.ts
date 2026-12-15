import { fileURLToPath } from "node:url";
import { createTestHarness } from "wrangler";
import { type Part, multipart } from "./samples.ts";

export const ROOT = fileURLToPath(new URL("..", import.meta.url));
export const ADDRESS = "https://flightdeckapp.dev/bug-report";
export const LIMIT = 25 * 1024 * 1024;

type Vars = Record<string, number>;

/** The bundle `wrangler deploy` would upload, on local storage, with the config's own bindings. */
export async function start(vars: Vars = {}, secrets: Record<string, string> = {}, bindings: Record<string, string> = {}) {
  const server = createTestHarness({
    root: ROOT,
    workers: [
      {
        configPath: "wrangler.jsonc",
        prebuiltWorkerDir: ".wrangler/bundle",
        vars,
        secrets: { MAIL_TO: "maintainer@example.com", MAIL_FROM: "reports@example.com", ...secrets },
        bindingOverrides: { EMAIL: "mail", ...bindings },
      },
      { config: { name: "mail", main: "test/mail.ts", compatibility_date: "2026-12-01" } },
      {
        config: {
          name: "hangup",
          main: "test/hangup.ts",
          compatibility_date: "2026-12-01",
          services: [{ binding: "REPORTS", service: "bucket" }, { binding: "EMAIL", service: "mail" }],
          durable_objects: { bindings: [{ name: "LEDGER", class_name: "Ledger" }] },
          exports: { Ledger: { type: "durable-object", storage: "sqlite" } },
          ratelimits: [{ name: "PER_MINUTE", namespace_id: "4702", simple: { limit: 5, period: 60 } }],
          vars: {
            MAIL_TO: "maintainer@example.com",
            MAIL_FROM: "reports@example.com",
            MAX_REPORTS_PER_DAY: 9,
            MAX_BYTES_PER_DAY: 1e9,
            MAX_REPORTS_PER_NETWORK_PER_DAY: 9,
            MAX_ATTEMPTS_PER_DAY: 9,
            MAX_ATTEMPTS_PER_NETWORK_PER_DAY: 9,
            MAX_LARGE_UPLOADS_PER_DAY: 9,
          },
        },
      },
      {
        config: {
          name: "bucket",
          main: "test/bucket.ts",
          compatibility_date: "2026-12-01",
          r2_buckets: [{ binding: "REAL", bucket_name: "counted" }],
        },
      },
    ],
  });
  await server.listen();
  return server;
}

export type Server = Awaited<ReturnType<typeof start>>;

let lastHost = 0;
/** Every test is its own caller, so the per-address limits only bite where a test means them to. */
export const freshAddress = (): string => `198.51.${Math.floor(++lastHost / 250)}.${(lastHost % 250) + 1}`;

type SendOptions = { from?: string; chunked?: boolean; headers?: Record<string, string> };

export async function sendParts(server: Server, parts: Part[], options: SendOptions = {}) {
  const { type, body } = multipart(parts);
  const stream = () =>
    new ReadableStream({
      start(controller) {
        for (let at = 0; at < body.length; at += 60_000) controller.enqueue(body.subarray(at, at + 60_000));
        controller.close();
      },
    });
  const response = await server.fetch(ADDRESS, {
    method: "POST",
    headers: { "Content-Type": type, "CF-Connecting-IP": options.from ?? freshAddress(), ...options.headers },
    body: options.chunked ? stream() : body,
    ...(options.chunked ? { duplex: "half" } : {}),
  } as never);
  return { status: response.status, headers: response.headers, json: (await response.json()) as Record<string, string> };
}

export const send = (server: Server, meta: unknown, bundle: Buffer, options?: SendOptions) =>
  sendParts(server, [{ name: "meta", data: JSON.stringify(meta) }, { name: "bundle", data: bundle }], options);
