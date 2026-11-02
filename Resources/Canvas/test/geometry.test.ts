import test from 'node:test';
import assert from 'node:assert/strict';
import { mapFrameBounds } from '../src/annotations/overlay.ts';
test('viewport CSS geometry maps iframe border/scroll/zoom/scale once, independent of device pixels', () => {
  const frame = { rect: { x: 70, y: -20, width: 440, height: 240 }, layoutWidth: 220, layoutHeight: 120,
    borderLeft: 10, borderTop: 5, viewportWidth: 200, viewportHeight: 110, clips: [{ x: 0, y: 0, width: 800, height: 600 }] };
  // Child DOMRect has already subtracted child scroll and applied child zoom.
  assert.deepEqual(mapFrameBounds({ x: 15, y: 25, width: 50, height: 30 }, frame), { x: 120, y: 40, width: 100, height: 60 });
  assert.deepEqual(mapFrameBounds({ x: -5, y: -5, width: 20, height: 20 }, frame), { x: 90, y: 0, width: 30, height: 20 });
});
test('clipped/offscreen anchors have no misleading marker; degenerate frames are refused', () => {
  const frame = { rect: { x: 20, y: 20, width: 100, height: 100 }, layoutWidth: 100, layoutHeight: 100,
    borderLeft: 0, borderTop: 0, viewportWidth: 100, viewportHeight: 100, clips: [{ x: 20, y: 20, width: 50, height: 50 }] };
  assert.equal(mapFrameBounds({ x: 80, y: 80, width: 10, height: 10 }, frame), null);
  assert.equal(mapFrameBounds({ x: 1, y: 1, width: 1, height: 1 }, { ...frame, layoutWidth: 0 }), null);
});
