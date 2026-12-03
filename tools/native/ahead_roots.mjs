// The directory Kosmos compiles ahead of time holds the packaged core named by its SHA-256.
import {createHash} from 'node:crypto';
import {mkdirSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';

export function aheadRoots(kosmos, directory) {
  const core = readFileSync(join(kosmos, 'src/semantic-core.kar'));
  const name = createHash('sha256').update(core).digest('hex') + '.kar';
  rmSync(directory, {recursive: true, force: true});
  mkdirSync(directory, {recursive: true});
  writeFileSync(join(directory, name), core);
  return resolve(directory);
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [kosmos, directory] = process.argv.slice(2);
  if (!kosmos || !directory || process.argv.length !== 4)
    throw new Error('usage: ahead_roots.mjs KOSMOS_SOURCE DIRECTORY');
  console.log(aheadRoots(kosmos, directory));
}
