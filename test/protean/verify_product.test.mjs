import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {hash} from 'node:crypto';
import {chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync,
  rmSync, symlinkSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import test from 'node:test';

const source = resolve(import.meta.dirname, '../..');
const runtime = `#!/usr/bin/env node
if (process.argv[2] !== 'describe-build') process.exit(64);
const bytes = process.getBuiltinModule('fs').readFileSync(process.argv[1]);
console.log(JSON.stringify({artifact_sha256: process.getBuiltinModule('crypto').hash('sha256', bytes),
  artifact_bytes: String(bytes.length), program: 'fixture'}));
`;

function fixture(t) {
  const scratch = mkdtempSync(join(tmpdir(), 'protean release ü '));
  t.after(() => rmSync(scratch, {recursive: true, force: true}));
  const root = join(scratch, 'linked');
  mkdirSync(join(scratch, 'actual'));
  symlinkSync('actual', root, 'dir');
  const product = join(root, 'product'), stage = join(root, 'stage'), destination = join(root, 'installed');
  const archive = join(root, 'release.tar.gz'), binary = join(product, 'bin/protean');
  mkdirSync(join(product, 'bin'), {recursive: true});
  mkdirSync(join(product, 'protean/adaptive'), {recursive: true});
  mkdirSync(join(stage, 'adaptive-example'), {recursive: true});
  writeFileSync(binary, runtime, {mode: 0o755});
  writeFileSync(join(product, 'protean/adaptive/application.json'), '{}');
  writeFileSync(join(product, 'protean/adaptive/program.bpi3'), 'ABL_BPI3');
  copyFileSync(binary, join(stage, 'protean'));
  writeFileSync(join(stage, 'protean.build.json'), execFileSync(binary, ['describe-build'], {timeout: 10000}));
  cpSync(join(product, 'protean/adaptive'), join(stage, 'adaptive-program'), {recursive: true});
  copyFileSync(join(source, 'tools/native/install.mjs'), join(stage, 'install.mjs'));
  copyFileSync(join(source, 'docs/native-single-binary.md'), join(stage, 'RUNBOOK.md'));
  copyFileSync(join(source, 'examples/adaptive/README.md'), join(stage, 'ADAPTIVE.md'));
  for (const name of ['adaptive.example.json', 'skills'])
    cpSync(join(source, 'examples/adaptive', name), join(stage, 'adaptive-example', name), {recursive: true});
  function pack(members = readdirSync(stage)) {
    execFileSync('tar', ['-czf', archive, '-C', stage, ...members],
      {timeout: 10000, env: {...process.env, TAR_OPTIONS: undefined}});
  }
  function verify(options = {}) {
    const result = spawnSync(process.execPath, [join(source, 'tools/native/verify_product.mjs'), archive, product, destination],
      {cwd: root, timeout: 15000, encoding: 'utf8', env: {...process.env, PROTEAN_PRODUCT_SHA256: undefined, ...options}});
    assert.ifError(result.error);
    return result;
  }
  return {archive, product, stage, destination, pack, verify};
}

test('release checks use the installed runtime and extracted adaptive files and preserve the archive', t => {
  const {archive, product, stage, destination, pack, verify} = fixture(t);
  pack();
  const bytes = readFileSync(archive);
  const result = verify();
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(readFileSync(archive), bytes);
  rmSync(product, {recursive: true});
  rmSync(stage, {recursive: true});
  const installed = join(destination, 'bin/protean');
  const manifest = JSON.parse(execFileSync(installed, ['describe-build'], {timeout: 10000}));
  assert.equal(realpathSync(installed), join(realpathSync(destination), 'lib/protean/runtimes', manifest.artifact_sha256, 'protean'));
  assert.equal(readFileSync(join(destination, 'protean/adaptive/application.json'), 'utf8'), '{}');
  assert.equal(readFileSync(join(destination, 'protean/adaptive/program.bpi3'), 'utf8'), 'ABL_BPI3');
});

for (const file of ['protean', 'install.mjs', 'adaptive-program/application.json', 'adaptive-program/program.bpi3',
  'adaptive-example/skills/tool-construction/SKILL.md']) {
  test('refuses changed archive member ' + file, t => {
    const {stage, pack, verify} = fixture(t);
    writeFileSync(join(stage, file), 'changed');
    pack();
    const result = verify();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Command failed: cmp/);
    assert(result.stderr.includes(file));
  });
}

test('an installer pointing outside the archive fails even with matching contents', t => {
  const {stage, pack, verify} = fixture(t);
  const installer = join(stage, 'install.mjs');
  rmSync(installer);
  symlinkSync(join(source, 'tools/native/install.mjs'), installer);
  pack();
  const result = verify();
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /expected an independent regular file at install\.mjs/);
});

test('checks the whole build manifest even when executable hash and length match', t => {
  const {stage, destination, pack, verify} = fixture(t);
  const path = join(stage, 'protean.build.json'), original = readFileSync(path);
  const manifest = JSON.parse(original);
  writeFileSync(path, JSON.stringify({...manifest, program: 'different'}) + '\n');
  pack();
  const result = verify();
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /installed runtime differs from packaged manifest/);
  assert(!existsSync(destination));
  writeFileSync(path, original);
  pack();
  const retry = verify();
  assert.equal(retry.status, 0, retry.stderr);
});

test('inventory and installation use the same archive when its path is replaced', t => {
  const {archive, stage, destination, pack, verify} = fixture(t);
  const root = resolve(archive, '..'), manifest = join(stage, 'protean.build.json');
  const extra = join(stage, 'old.bak'), original = readFileSync(manifest);
  writeFileSync(extra, 'unexpected');
  pack();
  copyFileSync(archive, archive + '.next');
  rmSync(extra);
  writeFileSync(manifest, '{}');
  pack();
  writeFileSync(join(root, 'tar'), `#!/bin/sh
PATH="$TAR_PATH" tar "$@" || exit 1
if [ "$1" = "-tvzf" ]; then mv "$RELEASE.next" "$RELEASE"; fi
`, {mode: 0o755});
  const result = verify({PATH: root + ':' + process.env.PATH, TAR_PATH: process.env.PATH, RELEASE: archive});
  assert(!existsSync(archive + '.next'));
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /installed runtime differs from packaged manifest/);
  assert(!existsSync(destination));
  writeFileSync(manifest, original);
  pack();
  const retry = verify();
  assert.equal(retry.status, 0, retry.stderr);
});

test('the digest handed to the terminal job must match the verified archive', t => {
  const {archive, destination, pack, verify} = fixture(t);
  pack();
  const expected = hash('sha256', readFileSync(archive));
  const wrong = verify({PROTEAN_PRODUCT_SHA256: '0'.repeat(64)});
  assert.notEqual(wrong.status, 0);
  assert.match(wrong.stderr, /release archive digest mismatch/);
  assert(!existsSync(destination));
  const result = verify({PROTEAN_PRODUCT_SHA256: expected});
  assert.equal(result.status, 0, result.stderr);
});

test('read-only archive directories leave a reusable qualification workspace', t => {
  const {stage, destination, pack, verify} = fixture(t);
  const directories = ['adaptive-program', 'adaptive-example/skills/tool-construction'];
  const manifest = join(stage, 'protean.build.json'), original = readFileSync(manifest);
  const workspace = resolve(destination, '..');
  pack();
  const before = readdirSync(workspace).sort();
  for (const valid of [false, true]) {
    writeFileSync(manifest, valid ? original : '{}');
    try {
      for (const name of directories) chmodSync(join(stage, name), 0o555);
      pack();
    } finally {
      for (const name of directories) chmodSync(join(stage, name), 0o755);
    }
    const result = verify();
    if (valid) {
      assert.equal(result.status, 0, result.stderr);
      rmSync(destination, {recursive: true});
    } else {
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /installed runtime differs from packaged manifest/);
    }
    assert.deepEqual(readdirSync(workspace).sort(), before);
  }
});

test('archive verification ignores ambient tar exclusions', t => {
  const {stage, destination, pack, verify} = fixture(t);
  const options = {TAR_OPTIONS: '--exclude=*.bak'};
  writeFileSync(join(stage, 'old.bak'), 'stale');
  pack();
  const result = verify(options);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /unexpected release archive inventory/);
  assert(!existsSync(destination));
  rmSync(join(stage, 'old.bak'));
  pack();
  const accepted = verify({TAR_OPTIONS: '--exclude=protean'});
  assert.equal(accepted.status, 0, accepted.stderr);
});

test('verification leaves an existing destination and its siblings alone', t => {
  const {destination, pack, verify} = fixture(t);
  mkdirSync(destination);
  writeFileSync(destination + '.archive', 'untouched');
  pack();
  assert.notEqual(verify().status, 0);
  assert.deepEqual(readdirSync(destination), []);
  assert.equal(readFileSync(destination + '.archive', 'utf8'), 'untouched');
  rmSync(destination, {recursive: true});
  const result = verify();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(readFileSync(destination + '.archive', 'utf8'), 'untouched');
});

for (const name of ['extra', ' ']) {
  test('refuses unexpected final archive member ' + JSON.stringify(name), t => {
    const {stage, destination, pack, verify} = fixture(t);
    const members = readdirSync(stage);
    writeFileSync(join(stage, name), '');
    pack([...members, name]);
    const result = verify();
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /unexpected release archive inventory/);
    assert(!existsSync(destination + '.archive'));
    assert(!existsSync(destination));
  });
}
