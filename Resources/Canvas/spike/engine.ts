// Spike only: TS prepares candidates; native storage assigns the durable sequence.
interface Envelope { version: 1; engine: string; document: string; id: string; expected: number; payload: string }
interface Reply { sequence: number; duplicate: boolean }
declare global { interface Window {
  webkit: { messageHandlers: { storage: { postMessage: (body: unknown) => Promise<Reply> } } };
  spike: { run: (engine: string, count: number) => Promise<unknown> };
} }
window.spike = { async run(engine, count) {
  let sequence = 0;
  const samples = [];
  const input = document.querySelector<HTMLInputElement>('#stable')!;
  input.value = 'dirty local'; input.focus(); input.setSelectionRange(2, 5);
  for (let i = 0; i < count; i++) {
    const submitted = performance.now();
    const request: Envelope = { version: 1, engine, document: 'fixture', id: `${engine}-${i}`, expected: sequence, payload: JSON.stringify({ text: `revision ${i}` }) };
    const result = await window.webkit.messageHandlers.storage.postMessage(request);
    const committed = performance.now();
    sequence = result.sequence;
    // Keyed update: no root replacement, input/focus/selection survive sibling deltas.
    const root = document.querySelector('#nodes')!;
    if (!root.firstChild) root.append(...Array.from({length:1000}, (_, n) => {
      const node = document.createElement('div'); node.id = `node-${n}`; return node;
    }));
    root.firstChild!.textContent = `revision ${i}`;
    const applied = performance.now();
    const frame = await Promise.race([new Promise<number>(resolve => requestAnimationFrame(() => resolve(performance.now()))), new Promise<null>(resolve => setTimeout(() => resolve(null), 100))]);
    samples.push({ submitted, committed, applied, frame, storageMs: committed-submitted, applyMs: applied-committed, totalMs: frame === null ? null : frame-submitted });
  }
  return { engine, sequence, samples, state: { value: input.value, start: input.selectionStart, end: input.selectionEnd, focused: document.activeElement === input }, nodes: document.querySelector('#nodes')!.childElementCount };
} };
export {};
