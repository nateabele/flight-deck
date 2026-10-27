import { createServer } from 'node:http';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
const kitCSS=await readFile('production/kit.css');
const result = await build({ stdin: { contents: `import {DOMRenderer} from './src/renderer/dom.ts'; import {pageFixture} from './test/fixtures/page.ts'; window.fixture=pageFixture; window.renderer=new DOMRenderer(document.querySelector('main'));`, resolveDir: process.cwd() }, bundle: true, write: false, format: 'iife' });
createServer((req,res) => {
  const css=req.url==='/kit.css';
  res.setHeader('Content-Type', css?'text/css':req.url === '/test.js' ? 'text/javascript' : 'text/html');
  res.end(css?kitCSS:req.url === '/test.js' ? result.outputFiles[0].contents : '<!doctype html><link rel="stylesheet" href="/kit.css"><main></main><script src="/test.js"></script>');
}).listen(48327,'127.0.0.1');
