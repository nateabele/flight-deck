import { build } from 'esbuild';
import { mkdir, rm, writeFile, readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { catalogMetadata, KIT_VERSION, RENDERER_VERSION, PROFILE_IDS } from './src/kit/catalog.ts';
import { profiles } from './src/kit/profiles.ts';
import { buildPlayerBundle } from './player-bundle.ts';
import { resourceDependencyHash, validateKitManifest, bundledResourceDefinitions } from './src/kit/resources.ts';
const root = fileURLToPath(new URL('.', import.meta.url));
const output = `${root}production`;
// Resolve module names from this root so invoking the build from another directory
// cannot mint different implementation bytes under an already frozen version.
await rm(output, { recursive: true, force: true }); await mkdir(output, { recursive: true });
// The exported player is built first and embedded in the engine bundle as text, so the engine can write it into an export without fetching code.
const player=await buildPlayerBundle();
const playerModule={ name:'player-js', setup(b){ b.onResolve({ filter:/^virtual:player-js$/ }, ()=>({ path:'player-js', namespace:'fd-player' })); b.onLoad({ filter:/.*/, namespace:'fd-player' }, ()=>({ contents:`export default ${JSON.stringify(player.js)};`, loader:'js' })); } };
const runtime=await build({ absWorkingDir:root, plugins:[playerModule], metafile:true, entryPoints: { shell: `${root}src/shell.ts`, preview: `${root}src/renderer/preview.ts` }, outdir: output, bundle: true, format: 'iife', target: 'safari17', minify: true, legalComments: 'inline' });
if(Object.keys(runtime.metafile.inputs).some(path=>/node_modules\/(vue|@vue|@macvue)\//.test(path))) throw new Error('Comparison-only framework in runtime bundle');
const provenance=JSON.parse(await readFile(`${root}third-party/Puppertino/provenance.json`,'utf8'));
for(const [file,pin] of Object.entries(provenance.files)) {
  const bytes=await readFile(`${root}third-party/Puppertino/${file}`);
  if(bytes.length!==pin.bytes || createHash('sha256').update(bytes).digest('hex')!==pin.sha256) throw new Error('Pinned Puppertino import changed: '+file);
}
const policy = "default-src 'none'; script-src 'self' canvas:; style-src 'self' canvas:; frame-src 'self' canvas:; connect-src 'none'; img-src 'none'; base-uri 'none'; form-action 'none'";
await writeFile(`${output}/index.html`, `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}"><link rel="stylesheet" href="canvas.css"></head><body><header>Flight Deck Canvas <span id="status">Replaying…</span><button id="play" type="button" aria-pressed="false" title="Play the comp: controls respond and flows navigate. Nothing is edited or committed.">Play</button></header><aside id="sidebar"><section id="history" aria-label="Canvas history"></section><section id="annotations" aria-label="Canvas comments"></section></aside><iframe title="Canvas preview" sandbox="allow-scripts"></iframe><script src="shell.js"></script></body></html>`);
const previewPolicy=policy.replace("style-src 'self' canvas:", "style-src 'self' canvas: 'unsafe-inline'");
await writeFile(`${output}/preview.html`, `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${previewPolicy}"><link rel="stylesheet" href="kit.css"><style>main[hidden]{display:none!important}#history-comparison{display:flex;gap:16px}#history-comparison>section{flex:1;min-width:0;border:1px solid GrayText;padding:12px}#history-comparison h2{font:600 14px system-ui}</style></head><body><main></main><script src="preview.js"></script></body></html>`);
await writeFile(`${output}/canvas.css`, `:root{color-scheme:light dark;font:13px -apple-system,BlinkMacSystemFont,sans-serif}body{margin:0;background:Canvas;color:CanvasText}header{padding:12px;border-bottom:1px solid GrayText}#status{font-size:11px;color:GrayText;margin-left:16px}body{display:grid;grid-template-columns:300px minmax(0,1fr);grid-template-rows:45px calc(100vh - 45px)}header{grid-column:1/-1}#sidebar{overflow:auto;border-right:1px solid GrayText}#play{float:right}#play[aria-pressed=true]{background:Highlight;color:HighlightText}body[data-play]{grid-template-columns:minmax(0,1fr)}body[data-play] #sidebar{display:none}#history,#annotations{padding:12px}#annotations{border-top:1px solid GrayText}#annotations textarea{box-sizing:border-box;width:100%;min-height:54px}#annotations button{margin:4px 6px 4px 0}#annotations article{border-top:1px solid GrayText;margin-top:12px;padding-top:8px}#annotations p,#annotations pre,#annotations small{white-space:pre-wrap;overflow-wrap:anywhere}#annotations h2{font-size:16px}#history h2{margin:0 0 12px;font-size:16px}#history label{display:block;margin:8px 0}#history select,#history input:not([type=checkbox]){display:block;box-sizing:border-box;width:100%;margin-top:4px}#history button{margin:4px 6px 4px 0}#history pre{font:11px ui-monospace,monospace;white-space:pre-wrap;overflow-wrap:anywhere}#history p{white-space:pre-wrap;overflow-wrap:anywhere}iframe{width:100%;height:100%;border:0}`);
// Only audited CSS source files, without upstream JS, webfonts or symbol files. The
// preview owns this entire cascade; the native shell never imports it.
await build({ absWorkingDir:root, stdin:{contents:`@import './third-party/Puppertino/dist/css/buttons.css';@import './third-party/Puppertino/dist/css/forms.css';@import './src/kit/tokens.css';@import './src/kit/native-overrides.css';`,resolveDir:root,loader:'css'},bundle:true,write:true,outfile:`${output}/kit.css`,minify:true,target:'safari17',legalComments:'inline' });
const notices = await Promise.all(['zod', '@noble/hashes'].map(async name => `${name}\n${await readFile(`${root}node_modules/${name}/LICENSE`, 'utf8')}`));
notices.push(`Puppertino CSS, commit 71faf544f9815355d525c77d4af7f1ae32d5ce3c\n${await readFile(`${root}third-party/Puppertino/LICENSE`,'utf8')}`);
await writeFile(`${output}/NOTICES.txt`, notices.join('\n\n'));
await writeFile(`${output}/kit-catalog.json`,JSON.stringify(catalogMetadata(),null,2)+'\n');
for(const profile of PROFILE_IDS) await writeFile(`${output}/${profile}.json`,JSON.stringify({profile,metrics:profiles[profile]},null,2)+'\n');
const pins=[];
for(const {file,resourceId:id,version,kind} of bundledResourceDefinitions) {
  const bytes=await readFile(`${output}/${file}`);
  const metadata={resourceId:id,version,kind,dependencies:[]};
  const descriptor={resource:metadata,file,blobHash:createHash('sha256').update(bytes).digest('hex'),byteLength:bytes.length};
  pins.push({...descriptor,resource:{...metadata,hash:resourceDependencyHash(descriptor)}});
}
const kitManifest={schemaVersion:1,kitVersion:KIT_VERSION,rendererVersion:RENDERER_VERSION,profiles:Object.fromEntries(PROFILE_IDS.map(id=>[id,`builtin.profile.${id}`])),resources:pins};
validateKitManifest(kitManifest);
// A release version can acquire no new bytes, even with --update-kit-lock. New
// versions are registered explicitly; the existing ledger entries are append-only.
const releases=JSON.parse(await readFile(`${root}kit-releases.json`,'utf8').catch(error=>{if(error.code==='ENOENT' && process.argv.includes('--record-kit-release'))return '{"version":1,"resources":{}}';throw error;}));
for(const pin of pins) {
  const key=`${pin.resource.resourceId}@${pin.resource.version}`;
  const value={blobHash:pin.blobHash,dependencyHash:pin.resource.hash};
  if(releases.resources[key] && JSON.stringify(releases.resources[key])!==JSON.stringify(value)) throw new Error(`Immutable version changed: ${key}. Bump its version.`);
  if(!releases.resources[key]) {
    if(!process.argv.includes('--record-kit-release'))throw new Error(`Unregistered kit version: ${key}`);
    releases.resources[key]=value;
  }
}
if(process.argv.includes('--record-kit-release'))await writeFile(`${root}kit-releases.json`,JSON.stringify(releases,null,2)+'\n');
const lock=JSON.stringify(kitManifest,null,2)+'\n';
if(process.argv.includes('--update-kit-lock')) await writeFile(`${root}kit-lock.json`,lock);
else if(await readFile(`${root}kit-lock.json`,'utf8')!==lock) throw new Error('Immutable kit bytes changed. Bump the affected implementation/profile/kit versions and explicitly review --update-kit-lock.');
await writeFile(`${output}/kit-manifest.json`,lock);
const files = ['index.html', 'preview.html', 'shell.js', 'preview.js', 'canvas.css', 'kit.css', 'kit-catalog.json', 'kit-manifest.json',...PROFILE_IDS.map(id=>`${id}.json`),'NOTICES.txt'];
const hashes = {};
for (const name of files) hashes[name] = createHash('sha256').update(await readFile(`${output}/${name}`)).digest('hex');
await writeFile(`${output}/manifest.json`, JSON.stringify({ version: 1, files: hashes }, null, 2) + '\n');
console.log(`Canvas production bundle: ${files.length} allowlisted assets; immutable ${KIT_VERSION}; no spike/gallery/Vue runtime.`);
