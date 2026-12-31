import {createHash} from 'node:crypto';
import {closeSync, lstatSync, mkdirSync, openSync, readFileSync, realpathSync, unlinkSync, writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {pathToFileURL} from 'node:url';

export function aheadRoots(kosmos, directory) {
  const core = readFileSync(join(realpathSync.native(kosmos), 'src/semantic-core.kar'));
  const name = createHash('sha256').update(core).digest('hex') + '.kar';
  mkdirSync(directory, {recursive: true});
  const roots = realpathSync.native(directory);
  const target = join(roots, name);
  let file;
  try {
    file = openSync(target, 'wx');
  } catch (error) {
    if (error.code !== 'EEXIST' || !lstatSync(target).isFile() || !readFileSync(target).equals(core)) throw error;
    return roots;
  }
  try {
    try { writeFileSync(file, core); } finally { closeSync(file); }
  } catch (error) {
    unlinkSync(target);
    throw error;
  }
  return roots;
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  const [kosmos, directory] = process.argv.slice(2);
  if (!kosmos || !directory || process.argv.length !== 4)
    throw new Error('usage: ahead_roots.mjs KOSMOS_SOURCE DIRECTORY');
  console.log(aheadRoots(kosmos, directory));
}
