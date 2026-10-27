import { createServer } from 'node:http';
import { build } from 'esbuild';
const result = await build({ stdin: { contents: `import {DOMRenderer} from './src/renderer/dom.ts'; import {pageFixture} from './test/fixtures/page.ts'; window.fixture=pageFixture; window.renderer=new DOMRenderer(document.querySelector('main'));`, resolveDir: process.cwd() }, bundle: true, write: false, format: 'iife' });
createServer((req,res) => { res.setHeader('Content-Type', req.url === '/test.js' ? 'text/javascript' : 'text/html'); res.end(req.url === '/test.js' ? result.outputFiles[0].contents : '<!doctype html><main></main><script src="/test.js"></script>'); }).listen(48327,'127.0.0.1');
