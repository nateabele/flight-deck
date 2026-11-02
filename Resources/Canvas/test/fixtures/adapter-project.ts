import { readdirSync, readFileSync, statSync } from 'node:fs';
import type { Files } from './project.ts';
// The checked-in prebuilt project (adapter-project/), as the in-memory project the TS tests discover.
const root = new URL('./adapter-project/', import.meta.url);
export function adapterProjectFiles(): Files {
  const files: Files = {};
  const walk = (dir: string) => {
    for (const name of readdirSync(new URL(dir, root)).sort()) {
      const rel = dir + name, info = statSync(new URL(rel, root));
      if (info.isDirectory()) walk(rel + '/'); else files[rel] = readFileSync(new URL(rel, root), 'utf8');
    }
  };
  walk('');
  return files;
}
