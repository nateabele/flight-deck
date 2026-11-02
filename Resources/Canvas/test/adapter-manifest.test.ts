import test from 'node:test';
import assert from 'node:assert/strict';
import { parseAdapterManifest } from '../src/project/adapter-manifest.ts';
import { adapterProjectFiles } from './fixtures/adapter-project.ts';
const parse = (value: unknown) => parseAdapterManifest(new TextEncoder().encode(typeof value === 'string' ? value : JSON.stringify(value)));
test('the checked-in fixture project has a valid adapter manifest', () => {
  const manifest = parse(adapterProjectFiles()['bundle/fd-adapter.json'] as string);
  assert.deepEqual([manifest.name, manifest.entry, manifest.fixtures.map(f => f.path), manifest.capabilities], ['Orders dashboard', 'index.html', ['/api/orders'], { stateCapture: true, perControlHistory: false }]);
});
test('defaults are explicit and conservative', () => {
  const manifest = parse({ schemaVersion: 1, name: 'x' });
  assert.deepEqual([manifest.entry, manifest.fixtures, manifest.capabilities], ['index.html', [], { stateCapture: false, perControlHistory: false }]);
});
test('malformed, unbounded and escaping manifests are refused', () => {
  const fixture = { path: '/api/a', status: 200, contentType: 'application/json', file: 'a.json' };
  for (const bad of ['not json', '[]', { schemaVersion: 2, name: 'x' }, { schemaVersion: 1 }, { schemaVersion: 1, name: 'x', extra: 1 },
    { schemaVersion: 1, name: 'x', entry: '/abs.html' }, { schemaVersion: 1, name: 'x', entry: '../up.html' }, { schemaVersion: 1, name: 'x', entry: 'a//b.html' },
    { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, path: 'api/a' }] }, { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, path: '/a?x=1' }] },
    { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, path: '/../a' }] }, { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, file: '../secret' }] },
    { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, status: 99 }] }, { schemaVersion: 1, name: 'x', fixtures: [{ ...fixture, contentType: 'nope' }] },
    { schemaVersion: 1, name: 'x', fixtures: [fixture, fixture] }, { schemaVersion: 1, name: 'x', fixtures: Array.from({ length: 33 }, (_, i) => ({ ...fixture, path: `/a${i}` })) },
    { schemaVersion: 1, name: 'x', capabilities: { stateCapture: 'yes' } }, { schemaVersion: 1, name: 'x'.repeat(81) }])
    assert.throws(() => parse(bad), { code: 'adapter_manifest' }, JSON.stringify(bad).slice(0, 80));
  assert.throws(() => parseAdapterManifest(new Uint8Array(70 * 1024)), { code: 'adapter_manifest' });
  assert.throws(() => parseAdapterManifest(new Uint8Array([0xff, 0xfe])), { code: 'adapter_manifest' });
});
