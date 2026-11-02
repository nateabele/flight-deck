import { test } from 'node:test';
import assert from 'node:assert/strict';
import { BoundedLines } from './transport.mjs';
test('split UTF-8 and partial JSON are accepted only after a newline', () => {
  const parser = new BoundedLines();
  const wire = Buffer.from('{"text":"☃"}\n');
  assert.deepEqual(parser.push(wire.subarray(0,10)), []);
  assert.deepEqual(parser.push(wire.subarray(10,12)), []);
  assert.deepEqual(parser.push(wire.subarray(12)), [{text:'☃'}]);
});
test('oversize input is rejected and cannot leave a partial command', () => {
  const parser = new BoundedLines(8);
  assert.throws(() => parser.push(Buffer.from('123456789')), /frame_too_large/);
  assert.deepEqual(parser.push(Buffer.from('{}\n')), [{}]);
});
test('invalid complete JSON is refused', () => {
  assert.throws(() => new BoundedLines().push(Buffer.from('{\n')), SyntaxError);
});
