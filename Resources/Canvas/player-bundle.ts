import { build } from 'esbuild';
import type { Plugin } from 'esbuild';
import { fileURLToPath } from 'node:url';
const root = fileURLToPath(new URL('.', import.meta.url));
/** The exported player as one IIFE, with the same esbuild settings as the runtime bundles so the bytes are reproducible. `inputs` is what went into it. */
export async function buildPlayerBundle() {
  const result = await build({ absWorkingDir: root, metafile: true, write: false, entryPoints: { player: `${root}src/player/player.ts` }, outdir: `${root}production`, bundle: true, format: 'iife', target: 'safari17', minify: true, legalComments: 'none' });
  const [output] = Object.values(result.metafile.outputs);
  return { js: result.outputFiles[0].text, inputs: Object.entries(output.inputs).map(([path, { bytesInOutput }]) => ({ path, bytes: bytesInOutput })) };
}
/** `import js from 'virtual:player-js'` in the engine bundle: the player's script, built here and embedded as text so the engine can write it into an export. */
export async function playerModulePlugin(): Promise<Plugin> {
  const { js } = await buildPlayerBundle();
  return { name: 'player-js', setup(b) {
    b.onResolve({ filter: /^virtual:player-js$/ }, () => ({ path: 'player-js', namespace: 'fd-player' }));
    b.onLoad({ filter: /.*/, namespace: 'fd-player' }, () => ({ contents: `export default ${JSON.stringify(js)};`, loader: 'js' }));
  } };
}
