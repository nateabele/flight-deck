#!/usr/bin/env node
// record.js — records visits: starts the judge's recorder in front of a bench's old program, lets one
// made-up person (person.js, work.js) use it in a real browser, and stops. These are played by an
// agent, not by real people. The dice are thrown anew for each visit and their seed is not kept.
//   node record.js --bench 10 --port 8810 --count 5 --out DIR [--used tally.json]
const { spawn } = require('child_process'), fs = require('fs'), path = require('path'), crypto = require('crypto');
const { chromium } = require(process.env.PLAYWRIGHT || 'playwright'), { Person, Dice } = require('./person'), { visit } = require('./work');
const arg = (k, d) => { const i = process.argv.indexOf('--' + k); return i < 0 ? d : process.argv[i + 1]; };
const root = path.resolve(__dirname, '../../../..'), LAB = process.env.LAB || '/tmp/lab';
(async () => {
  const bench = arg('bench', '10'), port = arg('port', '88' + bench), out = arg('out'), tally = arg('used');
  const browser = await chromium.launch(); fs.mkdirSync(out, { recursive: true });
  for (let i = +arg('count', '1'); i--;) {
    const dice = new Dice(crypto.randomBytes(32).toString('hex')), id = 'v-' + crypto.randomBytes(4).toString('hex'), file = path.join(out, id + '.json');
    const start = dice.weighted([[`2026-03-${dice.int(2, 30)}`, 16], ['2026-04-02', 1], [`2025-1${dice.int(0, 2)}-0${dice.int(1, 9)}`, 2], ['2026-05-04', .5]]).replace(/-(\d)$/, '-0$1') + ` ${String(dice.int(7, 21)).padStart(2, '0')}:${String(dice.int(0, 59)).padStart(2, '0')}:00`;
    const rec = spawn('python3', [root + '/factory/judge/judge.py', 'record', '--app', root + '/rebuilds/webzash', '--bench', bench, '--port', port, '--out', file, '--id', id, '--start', start], { stdio: ['ignore', 'pipe', 'inherit'] });
    await new Promise((ok, no) => { rec.stdout.once('data', ok); rec.once('exit', () => no(new Error('recorder stopped'))); });
    const p = new Person(browser, 'http://127.0.0.1:' + port, path.join(LAB, bench, 'old/mail'), dice, dice.int(12, 42));
    let r; const t = Date.now(); try { await p.open(); r = await visit(p, dice, tally && fs.existsSync(tally) ? JSON.parse(fs.readFileSync(tally)) : {}); } finally { await new Promise(ok => setTimeout(ok, 700)); await p.close().catch(() => {}); rec.kill('SIGINT'); await new Promise(ok => rec.once('exit', ok)); }
    const s = JSON.parse(fs.readFileSync(file)); s.user = r.user; fs.writeFileSync(file, JSON.stringify(s, null, 1));
    if (tally) { const u = fs.existsSync(tally) ? JSON.parse(fs.readFileSync(tally)) : {}; for (const j of r.done) u[j] = (u[j] || 0) + 1; fs.writeFileSync(tally, JSON.stringify(u)); }
    console.log(`recorded ${s.steps.length} requests in ${Math.round((Date.now() - t) / 1000)} s`);
  }
  await browser.close();
})().catch(e => { console.error(e.message); process.exit(1); });
