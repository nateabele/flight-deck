// Counts what `flightdeck-peer` helpers report as sent against what arrives. Real helper processes,
// sockets in a temporary folder, no app, no tab and no model.
//
//   node Tests/peer-send-loss.mjs SCENARIO SENDER_HELPER [RECEIVER_HELPER] [--rounds N]
//
//   pair     one sender, two sends at once, N rounds (30)
//   fan      four senders to one receiver, one send each at once, N rounds (100)
//   cross    two helpers send to each other at once, N rounds (30)
//   latency  one send at a time, N sends (200): p50, p95 and max of the helper's answer
//
// Pass two different builds to try an old helper against a new one. It exits 1 when a message that
// was reported as sent did not arrive, or one arrived twice.
import { spawn } from 'node:child_process';
import { mkdtemp, mkdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const args = process.argv.slice(2);
const at = args.indexOf('--rounds');
const given = at < 0 ? undefined : Number(args.splice(at, 2)[1]);
const [scenario, senderBinary, receiverBinary = senderBinary] = args;
const standard = { pair: 30, fan: 100, cross: 30, latency: 200 }[scenario];
if (!standard || !senderBinary) { console.error('usage: node Tests/peer-send-loss.mjs pair|fan|cross|latency SENDER [RECEIVER] [--rounds N]'); process.exit(2); }
const rounds = given ?? standard;
const root = await mkdtemp(join(tmpdir(), 'fdpl-'));
const config = join(root, 'c');
await mkdir(join(config, 'sessions'), { recursive: true, mode: 0o700 });
const children = [];

async function start(binary, name) {
  const child = spawn(binary, ['serve', '--session', crypto.randomUUID(), '--name', name, '--agent', 'codex',
    '--mode', 'prompting', '--config', config, '--socket-dir', join(root, 's'), '--state-dir', join(root, name)],
    { stdio: ['pipe', 'pipe', 'inherit'] });
  children.push(child);
  const calls = new Map(), arrived = new Map();
  let pending = '', next = 0, ready;
  const isReady = new Promise(r => { ready = r; });
  child.stdout.on('data', bytes => {
    pending += bytes;
    for (let end; (end = pending.indexOf('\n')) >= 0;) {
      const event = JSON.parse(pending.slice(0, end)); pending = pending.slice(end + 1);
      if (event.id !== undefined) { calls.get(event.id)?.(event); calls.delete(event.id); }
      else if (event.type === 'ready') ready(event);
      else if (event.type === 'message') arrived.set(event.frame.msg_id, (arrived.get(event.frame.msg_id) ?? 0) + 1);
    }
  });
  const { socket } = await isReady;
  return { arrived, address: 'uds:' + socket, send: to => new Promise(resolve => {
    const id = ++next, began = performance.now();
    calls.set(id, answer => resolve({ ...answer, ms: performance.now() - began }));
    child.stdin.write(JSON.stringify({ id, method: 'send', params: { to, message: `message ${id}` } }) + '\n');
  }) };
}

try {
  const senders = await Promise.all(Array.from({ length: scenario === 'fan' ? 4 : 1 }, (_, i) => start(senderBinary, 'from' + i)));
  const receiver = await start(receiverBinary, 'to');
  const answers = [];
  for (let round = 0; round < rounds; round++) {
    answers.push(...await Promise.all(
      scenario === 'pair' ? [senders[0].send(receiver.address), senders[0].send(receiver.address)]
        : scenario === 'cross' ? [senders[0].send(receiver.address), receiver.send(senders[0].address)]
        : senders.map(s => s.send(receiver.address))));
  }
  const sent = answers.filter(a => a.result?.status === 'sent').map(a => a.result.msg_id);
  const counts = new Map([...receiver.arrived, ...senders.flatMap(s => [...s.arrived])]);
  const refresh = () => { for (const e of [receiver, ...senders]) for (const [id, n] of e.arrived) counts.set(id, n); };
  // Wait for the last arrivals: until everything is here, or 5 s bring nothing new.
  for (let quiet = Date.now(), last = -1; Date.now() - quiet < 5000;) {
    refresh();
    if (counts.size !== last) { last = counts.size; quiet = Date.now(); }
    if (sent.every(id => counts.has(id))) break;
    await new Promise(r => setTimeout(r, 50));
  }
  await new Promise(r => setTimeout(r, 300));
  refresh();
  const times = answers.map(a => a.ms).sort((a, b) => a - b);
  const part = q => Number(times[Math.min(times.length - 1, Math.floor(times.length * q))].toFixed(1));
  const errors = {};
  for (const a of answers) if (a.error) errors[a.error] = (errors[a.error] ?? 0) + 1;
  const lost = sent.filter(id => !counts.has(id)).length, twice = [...counts.values()].filter(n => n > 1).length;
  console.log(JSON.stringify({ scenario, sends: answers.length, sent: sent.length, arrived: counts.size,
    'sent but lost': lost, twice, errors, ms: { p50: part(0.5), p95: part(0.95), max: part(1) } }));
  process.exitCode = lost || twice ? 1 : 0;
} finally {
  for (const child of children) child.stdin.end();
  await Promise.all(children.map(c => c.exitCode !== null || c.signalCode ? null : new Promise(r => c.once('exit', r))));
  await rm(root, { recursive: true, force: true });
}
