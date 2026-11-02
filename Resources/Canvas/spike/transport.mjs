// Fixture framing only. Production uses the app local caller/scope authorization.
export class BoundedLines {
  buffer = Buffer.alloc(0);
  constructor(limit = 4096) { this.limit = limit; }
  push(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    const lines = [];
    for (;;) {
      const end = this.buffer.indexOf(10);
      if ((end < 0 ? this.buffer.length : end) > this.limit) { this.buffer = Buffer.alloc(0); throw new Error('frame_too_large'); }
      if (end < 0) return lines;
      const line = this.buffer.subarray(0, end);
      this.buffer = this.buffer.subarray(end + 1);
      lines.push(JSON.parse(line.toString('utf8')));
    }
  }
}
