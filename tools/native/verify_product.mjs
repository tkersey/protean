import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, renameSync,
  rmdirSync, rmSync} from 'node:fs';
import {dirname, join, resolve} from 'node:path';

const [archive, product, destination] = process.argv.slice(2);
assert(archive && product && destination && process.argv.length === 5, 'usage: verify_product.mjs ARCHIVE PRODUCT DEST');
const source = resolve(import.meta.dirname, '../..');
const env = {...process.env};
delete env.TAR_OPTIONS;
const files = new Map([
  ['protean', join(product, 'bin/protean')],
  ['protean.build.json', null],
  ['install.mjs', join(source, 'tools/native/install.mjs')],
  ['RUNBOOK.md', join(source, 'docs/native-single-binary.md')],
  ['ADAPTIVE.md', join(source, 'examples/adaptive/README.md')],
  ['adaptive-program/application.json', join(product, 'protean/adaptive/application.json')],
  ['adaptive-program/program.bpi3', join(product, 'protean/adaptive/program.bpi3')],
  ['adaptive-example/adaptive.example.json', join(source, 'examples/adaptive/adaptive.example.json')],
]);
const directories = ['adaptive-program', 'adaptive-example', 'adaptive-example/skills'];
const skills = join(source, 'examples/adaptive/skills');
for (const name of readdirSync(skills, {recursive: true})) {
  const path = join(skills, name), entry = join('adaptive-example/skills', name);
  if (lstatSync(path).isDirectory()) directories.push(entry);
  else files.set(entry, path);
}
const members = execFileSync('tar', ['-tzf', archive], {env, encoding: 'utf8'}).split('\n');
assert.equal(members.pop(), '', 'unexpected release archive inventory');
assert.deepEqual(members.sort(), [...files.keys(), ...directories.map(name => name + '/')].sort(),
  'unexpected release archive inventory');

function verify(prefix) {
  const stage = join(prefix, 'archive');
  mkdirSync(stage);
  execFileSync('tar', ['-xzf', archive, '-C', stage], {env});
  for (const directory of directories) assert(lstatSync(join(stage, directory)).isDirectory(), directory);
  for (const [name, original] of files) {
    const path = join(stage, name), stat = lstatSync(path);
    assert(stat.isFile() && stat.nlink === 1, 'expected an independent regular file at ' + name);
    if (original) execFileSync('cmp', [original, path]);
  }

  execFileSync(process.execPath, [join(stage, 'install.mjs'), join(stage, 'protean'), prefix],
    {stdio: ['ignore', 'ignore', 'inherit']});
  const installed = join(prefix, 'bin/protean');
  const description = execFileSync(installed, ['describe-build'], {timeout: 30000, maxBuffer: 4 * 1024 * 1024});
  assert(description.equals(readFileSync(join(stage, 'protean.build.json'))), 'installed runtime differs from packaged manifest');
  const manifest = JSON.parse(description);
  const retained = join(prefix, 'lib/protean/runtimes', manifest.artifact_sha256);
  assert.equal(realpathSync(installed), realpathSync(join(retained, 'protean')));
  assert.deepEqual(JSON.parse(readFileSync(join(retained, 'describe-build.json'))), manifest);
  execFileSync('cmp', [join(stage, 'protean'), installed]);
  mkdirSync(join(prefix, 'protean'));
  renameSync(join(stage, 'adaptive-program'), join(prefix, 'protean/adaptive'));
  rmSync(stage, {recursive: true});
}

const prefix = mkdtempSync(join(dirname(resolve(destination)), '.protean-'));
try {
  verify(prefix);
  mkdirSync(destination);
  try {
    renameSync(prefix, destination);
  } catch (error) {
    rmdirSync(destination);
    throw error;
  }
} catch (error) {
  rmSync(prefix, {recursive: true, force: true});
  throw error;
}
