// Unpacks a stranger's zip. `unzip` and `ditto` were rejected: neither has a limit on how much comes
// out, and both make the links and permissions a zip asks for.

import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { inflateRawSync } from "node:zlib";

/** A bundle is at most 2 MB, but text shrinks a hundredfold. */
export const MAX_UNPACKED_BYTES = 500_000_000;
export const MAX_ENTRIES = 5000;

/** Files that coding agents read and obey without being asked, in any folder they work in. */
const AGENT_FILES =
  /^(?:(?:claude|agents?|gemini|codex|copilot|cursor|windsurf|cline|grok|qwen|crush|warp|opencode|skill)(?:[._-][a-z0-9._-]*)?\.(?:md|mdc|json|jsonc|toml|ya?ml)|(?:copilot[._-])?instructions\.md|mcp\.jsonc?)$/;

/** A path that stays inside the folder on any file system, and that no shell or agent treats as
 *  settings or orders. Refused rather than repaired: the app never writes such a name, so a bundle
 *  that has one was made by somebody else. */
function checkName(name: string): void {
  const parts = name.replace(/\/$/, "").split("/");
  const unsafe = /[\\:\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}]/u.test(name) || name.length > 1000;
  // A part that starts with a dot covers "." and "..", and with them every way out of the folder. The
  // Mac's file system takes some other letters for plain ones, such as U+017F for "s"; NFKC does too.
  const bad = (part: string) => part === "" || part.startsWith(".") || AGENT_FILES.test(part.normalize("NFKC").toLowerCase().trim());
  if (unsafe || parts.some(bad)) throw new Error(`the zip has an unsafe file name: ${JSON.stringify(name.slice(0, 200))}`);
}

/** Marks everything in the folder as a download, so macOS checks it and asks before opening it. */
export function quarantine(folder: string): void {
  if (process.platform !== "darwin") return;
  const mark = `0081;${Math.floor(Date.now() / 1000).toString(16)};Flight Deck bug report;${randomUUID().toUpperCase()}`;
  execFileSync("/usr/bin/xattr", ["-r", "-w", "com.apple.quarantine", mark, folder]);
}

/** `into` must be new and empty. Throws at the first thing wrong; nothing is ever overwritten, and
 *  every entry becomes a plain file that cannot run, whatever the zip says it is. */
export function unzip(bundle: Buffer, into: string, maxBytes = MAX_UNPACKED_BYTES): number {
  const end = bundle.lastIndexOf("PK\x05\x06", bundle.length, "latin1");
  if (end < 0 || end + 22 > bundle.length) throw new Error("the zip has no directory");
  const count = bundle.readUInt16LE(end + 10);
  if (count > MAX_ENTRIES) throw new Error(`the zip has ${count} entries; the limit is ${MAX_ENTRIES}`);
  let at = bundle.readUInt32LE(end + 16);
  let left = maxBytes;
  const files: { name: string; method: number; packed: Buffer }[] = [];

  for (let entry = 0; entry < count; entry++) {
    if (bundle.toString("latin1", at, at + 4) !== "PK\x01\x02") throw new Error("the zip's directory is damaged");
    const flags = bundle.readUInt16LE(at + 8);
    const method = bundle.readUInt16LE(at + 10);
    const packedSize = bundle.readUInt32LE(at + 20);
    const nameLength = bundle.readUInt16LE(at + 28);
    const local = bundle.readUInt32LE(at + 42);
    const name = bundle.toString("utf8", at + 46, at + 46 + nameLength);
    at += 46 + nameLength + bundle.readUInt16LE(at + 30) + bundle.readUInt16LE(at + 32);

    checkName(name);
    if (name.endsWith("/")) continue;
    if (flags & 1) throw new Error("the zip is encrypted");
    if (method !== 0 && method !== 8) throw new Error(`the zip uses compression method ${method}`);
    if (packedSize === 0xffffffff || local === 0xffffffff) throw new Error("the zip is a zip64, which no bundle needs");

    const start = local + 30 + bundle.readUInt16LE(local + 26) + bundle.readUInt16LE(local + 28);
    files.push({ name, method, packed: bundle.subarray(start, start + packedSize) });
  }

  // Only now is anything written, so one bad name means that no file of the zip ever exists.
  for (const { name, method, packed } of files) {
    // The size the zip declares is only a claim. This limit is on what really comes out.
    const tooBig = new Error(`the zip unpacks to more than ${maxBytes} bytes`);
    if (left <= 0 || (method === 0 && packed.length > left)) throw tooBig;
    let data: Buffer = packed;
    if (method === 8) {
      try {
        data = inflateRawSync(packed, { maxOutputLength: left });
      } catch (error) {
        throw (error as NodeJS.ErrnoException).code === "ERR_BUFFER_TOO_LARGE" ? tooBig : new Error("the zip is damaged");
      }
    }
    left -= data.length;
    const path = join(into, name);
    mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    writeFileSync(path, data, { flag: "wx", mode: 0o600 });
  }
  return maxBytes - left;
}
