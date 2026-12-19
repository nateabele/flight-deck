import { type ChildProcess, execFile, spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const SERVICE = fileURLToPath(new URL("..", import.meta.url));
const BIN = `${SERVICE}node_modules/wrangler/bin/wrangler.js`;
// CI makes wrangler take a question's default instead of waiting for an answer.
const env = { ...process.env, CI: "1", WRANGLER_HIDE_BANNER: "true", WRANGLER_SEND_METRICS: "false", NO_COLOR: "1" };

export type Result = { ok: boolean; stdout: string; output: string };

/** This folder's pinned wrangler: a global one may be missing, or another major version. */
export function wrangler(...args: string[]): Promise<Result> {
  if (!existsSync(BIN)) throw new Error(`wrangler is not installed; run: npm ci --prefix ${SERVICE}`);
  return new Promise((resolve) => {
    execFile(process.execPath, [BIN, ...args], { cwd: SERVICE, env, maxBuffer: 1 << 26 }, (error, stdout, stderr) =>
      resolve({ ok: !error, stdout, output: stdout + stderr }),
    );
  });
}

/** For a command that runs until it is stopped, such as `tail` or `dev`. */
export const startWrangler = (...args: string[]): ChildProcess =>
  spawn(process.execPath, [BIN, ...args], { cwd: SERVICE, env, stdio: ["ignore", "pipe", "pipe"] });
