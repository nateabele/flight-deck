import { createServer } from 'node:http';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
const kitCSS=await readFile('production/kit.css');
const productionManifest = JSON.parse(await readFile('production/manifest.json', 'utf8'));
const productionFiles = new Map(await Promise.all(Object.keys(productionManifest.files).map(async file => [file, await readFile('production/' + file)])));
const result = await build({ stdin: { contents: `import {DOMRenderer} from './src/renderer/dom.ts'; import {pageFixture} from './test/fixtures/page.ts'; import {CanvasEngine} from './src/engine/commit.ts'; import {MemoryCanvasHost} from './test/fixtures/host.ts'; import {hashScope} from './src/engine/hash.ts'; window.fixture=pageFixture; window.renderer=new DOMRenderer(document.querySelector('main')); window.hashScope=hashScope; window.bootEngine=async()=>{window.host=new MemoryCanvasHost();window.engine=await CanvasEngine.open(window.host,'canvas-a',{lease:window.host.lease,initial:pageFixture(),sessionId:'session-a',captureInteraction:async(revision,scope)=>window.renderer.captureState(revision,scope),previewInteraction:async(revision,state,scope,interaction)=>window.renderer.previewRestore(revision,state,scope,interaction)});window.renderer.apply(window.engine.state);};`, resolveDir: process.cwd() }, bundle: true, write: false, format: 'iife' });
createServer((req,res) => {
  if (req.url.startsWith('/production/')) {
    const file = req.url.slice('/production/'.length), bytes = productionFiles.get(file);
    res.statusCode = bytes ? 200 : 404;
    res.setHeader('Content-Type', file.endsWith('.js') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : file.endsWith('.json') ? 'application/json' : 'text/html');
    res.end(bytes ?? 'not found'); return;
  }
  const css=req.url==='/kit.css';
  res.setHeader('Content-Type', css?'text/css':req.url === '/test.js' ? 'text/javascript' : 'text/html');
  res.end(css?kitCSS:req.url === '/test.js' ? result.outputFiles[0].contents : '<!doctype html><link rel="stylesheet" href="/kit.css"><main></main><script src="/test.js"></script>');
}).listen(48327,'127.0.0.1');
