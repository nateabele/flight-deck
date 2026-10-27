import { build } from 'esbuild';
import { mkdir,copyFile,writeFile } from 'node:fs/promises';
const output=new URL('../../build/canvas-kit/gallery/',import.meta.url);
await mkdir(output,{recursive:true});
await build({entryPoints:[new URL('test/fixtures/kit-gallery.ts',import.meta.url).pathname],outfile:new URL('gallery.js',output).pathname,bundle:true,format:'iife',target:'safari17'});
await copyFile(new URL('production/kit.css',import.meta.url),new URL('kit.css',output));
await writeFile(new URL('index.html',output),'<!doctype html><meta charset="utf-8"><title>Flight Deck Apple-style kit reference</title><link rel="stylesheet" href="kit.css"><main></main><script src="gallery.js"></script>');
await copyFile(new URL('production/NOTICES.txt',import.meta.url),new URL('NOTICES.txt',output));
console.log('Gallery: build/canvas-kit/gallery/index.html (standalone local artifact; no native bridge)');
