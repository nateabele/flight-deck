// Made-up reports, for the tests and for scripts/live-test.ts.

import { createHash, randomBytes, randomUUID } from "node:crypto";
import { crc32, deflateRawSync } from "node:zlib";

/** The zip's central directory is enough of one for `fetch-report`, which is what reads it. */
export function zip(entries: { name: string; data: Buffer; declared?: number; mode?: number }[]): Buffer {
  const locals: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  for (const { name, data, declared, mode } of entries) {
    const packed = deflateRawSync(data);
    const nameBytes = Buffer.from(name);
    const fields = Buffer.alloc(26);
    fields.writeUInt16LE(20, 0);
    fields.writeUInt16LE(0x0800, 2);
    fields.writeUInt16LE(8, 4);
    fields.writeUInt32LE(crc32(data), 10);
    fields.writeUInt32LE(packed.length, 14);
    fields.writeUInt32LE(declared ?? data.length, 18);
    fields.writeUInt16LE(nameBytes.length, 22);
    const local = Buffer.concat([Buffer.from("PK\x03\x04", "latin1"), fields, nameBytes, packed]);
    const tail = Buffer.alloc(14);
    tail.writeUInt32LE(((mode ?? 0o100644) << 16) >>> 0, 6);
    tail.writeUInt32LE(offset, 10);
    central.push(Buffer.from("PK\x01\x02\x14\x03", "latin1"), fields, tail, nameBytes);
    locals.push(local);
    offset += local.length;
  }
  const directory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.write("PK\x05\x06", 0, "latin1");
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, directory, end]);
}

/** Incompressible, so the zip is as large as asked for. */
export const zipOf = (bytes: number): Buffer => zip([{ name: "log.txt", data: randomBytes(bytes) }]);

export const sha256 = (data: Buffer): string => createHash("sha256").update(data).digest("hex");

export type Meta = Record<string, unknown> & { id: string };

export function metaFor(bundle: Buffer, changes: Record<string, unknown> = {}): Meta {
  return {
    v: 1,
    id: randomUUID(),
    kind: "bug",
    area: "tabs",
    title: "The tab bar vanishes",
    description: "I opened a tab.\nThe bar went away.",
    contact: null,
    appVersion: "1.4.0",
    build: "812",
    macOS: "26.1",
    sha256: sha256(bundle),
    files: [{ name: "log.txt", bytes: 1200 }],
    ...changes,
  };
}

export type Part = { name: string; data: Buffer | string };

export function multipart(parts: Part[]): { type: string; body: Buffer } {
  const boundary = `test-${randomUUID()}`;
  const pieces = parts.flatMap(({ name, data }) => [
    Buffer.from(`--${boundary}\r\nContent-Disposition: form-data; name="${name}"; filename="${name}"\r\n\r\n`),
    Buffer.from(data),
    Buffer.from("\r\n"),
  ]);
  return {
    type: `multipart/form-data; boundary=${boundary}`,
    body: Buffer.concat([...pieces, Buffer.from(`--${boundary}--\r\n`)]),
  };
}
