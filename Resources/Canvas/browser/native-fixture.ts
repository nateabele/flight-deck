// Test-only WK transport. The production shell and opaque preview are served unchanged.
import { hashJson } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { encodeBytes, decodeBytes } from '../src/host/bridge.ts';
import { memoryProject } from '../test/fixtures/project.ts';
const w = window as any;
const host = new MemoryCanvasHost(); w.testHost = host;
// Stand-in for the native bounded project reader: same list/read contract, in memory.
w.setProject = (files: Parameters<typeof memoryProject>[0]) => { w.testProject = memoryProject(files); };
w.webkit = { messageHandlers: { canvas: { async postMessage(json: string) {
  const m = JSON.parse(json); let result: unknown;
  try {
    if (m.method === 'load') result = await host.load(m.canvasId, m.lease);
    else if (m.method === 'events') result = { events: await host.readEvents(m.canvasId, m.payload.after, m.payload.limit) };
    else if (m.method === 'recoveryProgress') result = m.payload;
    else if (m.method === 'append') result = await host.append(m.payload);
    else if (m.method === 'putBlob') result = await host.putBlob(m.canvasId, decodeBytes(m.payload));
    else if (m.method === 'getBlob') result = { encoding: 'base64', data: encodeBytes(await host.getBlob(m.canvasId, m.payload)) };
    else if (m.method === 'deliveryIntent') { w.intentCalls = (w.intentCalls ?? 0) + 1; if (w.intentDelay) await new Promise(r => setTimeout(r, w.intentDelay)); const descriptor = { ...m.payload, destinationGeneration: 'test-conversation' }; const intent = crypto.randomUUID(); host.intents.set(intent, hashJson(descriptor)); result = { descriptor, intent }; }
    else if (m.method === 'deliveryStatus') { w.statusCalls = (w.statusCalls ?? 0) + 1; result = await host.deliveryStatus(m.canvasId, m.payload); }
    else if (m.method === 'projectList') result = { entries: await w.testProject.reader.list(m.payload) };
    else if (m.method === 'projectRead') result = { encoding: 'base64', data: encodeBytes(await w.testProject.reader.read(m.payload)) };
    else if (m.method.startsWith('adapter')) {
      // Native owns the adapter view; the spec's Node side stands in for it through this exposed function.
      const reply = await w.adapterBridge(m.method, m.payload);
      if (reply?.__error) throw Object.assign(new Error(reply.message), { code: reply.__error });
      result = reply;
    }
    else if (m.method === 'bundledResource') result = { encoding: 'base64', data: w.testResourceBytes[m.payload] };
    else throw new Error('unsupported test method');
    return JSON.stringify(result);
  } catch (error) { return JSON.stringify({ error: (error as { code?: string }).code ?? (error as Error).message, message: (error as Error).message }); }
} } } };
