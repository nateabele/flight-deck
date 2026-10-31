import test from 'node:test';
import assert from 'node:assert/strict';
import { analyzeHtml, managedHtmlNode, managedSrcdoc, MAX_HTML_BYTES } from '../src/project/html.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { expandRecord } from '../src/stream/compact.ts';

test('fragments and full documents are told apart, and scripts are counted', () => {
  assert.deepEqual(pick(analyzeHtml('<p>Hello</p>')), { mode: 'fragment', scripts: 0, handlers: 0, scriptUrls: 0, embeds: 0 });
  assert.equal(analyzeHtml('<!DOCTYPE html><html><body>x</body></html>').mode, 'document');
  assert.equal(analyzeHtml('  \n<html lang="en"><body>x</body></html>').mode, 'document');
  assert.equal(analyzeHtml('<!-- c --><!doctype html><p>x</p>').mode, 'document');
});
test('scripts, inline handlers, javascript URLs and embeds are all detected, however they are spelled', () => {
  assert.equal(analyzeHtml('<SCRIPT>1</SCRIPT>').scripts, 1);
  assert.equal(analyzeHtml('<script\n src="x.js"></script><script>2</script>').scripts, 2);
  assert.ok(analyzeHtml('<scr<script>ipt>alert(1)</script>').scripts >= 1, 'a nested open tag cannot hide a script');
  assert.equal(analyzeHtml('<button onclick="x()" onMouseOver=y()>b</button>').handlers, 2);
  assert.equal(analyzeHtml('<a href=" JaVaScRiPt:alert(1)">x</a>').scriptUrls, 1);
  assert.equal(analyzeHtml('<a href="java&#x73;cript:alert(1)">x</a>').scriptUrls, 1, 'entity-obfuscated scheme');
  assert.equal(analyzeHtml('<iframe src="https://x"></iframe><object data=x></object><embed src=y>').embeds, 3);
  assert.deepEqual(analyzeHtml('<p>safe</p>').blockedBy, []);
  assert.deepEqual(analyzeHtml('<script>1</script><b onclick=x>').blockedBy, ['script', 'handler']);
});
test('HTML import is bounded', () => {
  assert.doesNotThrow(() => analyzeHtml('x'.repeat(MAX_HTML_BYTES)));
  assert.throws(() => analyzeHtml('x'.repeat(MAX_HTML_BYTES + 1)), { code: 'html_too_large' });
  assert.throws(() => analyzeHtml('é'.repeat(MAX_HTML_BYTES / 2 + 1)), { code: 'html_too_large' }, 'the limit is in UTF-8 bytes');
});
test('a managed node validates like any kit component and refuses unbounded or non-string HTML', () => {
  const node = managedHtmlNode('legacy', '<h1>Hi</h1>', { title: 'Legacy mockup', height: 200 });
  assert.deepEqual([node.type, node.props.mode, node.props.html, node.props.title, node.props.height], ['ManagedHTML', 'fragment', '<h1>Hi</h1>', 'Legacy mockup', 200]);
  assert.equal(managedHtmlNode('doc', '<!doctype html><p>x</p>').props.mode, 'document');
  const state = createDocument('doc');
  const command = (props: Record<string, unknown>) => expandRecord({ id: 'r', ops: [{ op: 'add', to: 'root', id: 'm', type: 'ManagedHTML', props: props as never }] }, { actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: state.revision });
  assert.doesNotThrow(() => createRenderPlan(reduce(state, command({ html: '<p>x</p>', mode: 'fragment' }))));
  for (const props of [{ html: 3 }, { html: 'x'.repeat(MAX_HTML_BYTES + 1) }, { html: '<p/>', mode: 'script' }, { html: '<p/>', src: 'https://x' }]) {
    assert.throws(() => createRenderPlan(reduce(state, command(props))), /invalid_prop|unsupported_prop/, JSON.stringify(props).slice(0, 40));
  }
  const leaf = reduce(state, command({ html: '<p/>' }));
  assert.throws(() => createRenderPlan(reduce(leaf, { eventId: 'k', actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: leaf.revision, transactionId: 'k',
    operations: [{ op: 'insert', parentId: 'm', beforeId: null, node: { id: 'kid', type: 'text', props: { text: 'x' }, children: [] } }] })), /invalid_children/);
});
test('the preview document puts the network and script policy first, for fragments and full documents', () => {
  const fragment = managedSrcdoc('<p>Hi</p>', 'fragment');
  assert.ok(fragment.indexOf('Content-Security-Policy') < fragment.indexOf('<p>Hi</p>'));
  assert.match(fragment, /default-src 'none'/); assert.match(fragment, /script-src 'none'/); assert.match(fragment, /style-src 'unsafe-inline'/);
  assert.doesNotMatch(fragment, /img-src[^"]*https?:/);
  const doc = managedSrcdoc('<!doctype html><html><head><title>t</title></head><body>x</body></html>', 'document');
  assert.ok(doc.startsWith('<!doctype html><meta http-equiv="Content-Security-Policy"'), doc.slice(0, 80));
  assert.ok(doc.includes('<title>t</title>'));
});
function pick(a: ReturnType<typeof analyzeHtml>) { const { mode, scripts, handlers, scriptUrls, embeds } = a; return { mode, scripts, handlers, scriptUrls, embeds }; }
