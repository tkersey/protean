import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {copyFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';

const root = new URL('../..', import.meta.url).pathname;
const essential = ['tigerstyle', 'tigerstyle-integration', 'setup', 'product', 'native-smoke', 'native-placement',
  'realization-placement', 'concurrency', 'ahead', 'downstream-identity', 'realization-direct-tests',
  'realization-direct-recovery', 'realization-direct', 'realization-lockstep-tests',
  'realization-lockstep-recovery', 'realization-lockstep'];
const hosts = [
  {platform: 'darwin', arch: 'arm64', required: ['native-build-and-tests', 'promotion']},
  {platform: 'linux', arch: 'x64', required: ['authoring-https', 'laws', 'direct-smoke']},
];

function list({platform, arch}, ...options) {
  const scratch = mkdtempSync(join(tmpdir(), 'protean-plan-'));
  const host = `Object.defineProperty(process,'platform',{value:'${platform}'});` +
    `Object.defineProperty(process,'arch',{value:'${arch}'});`;
  try {
    return execFileSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(host),
      'tools/native/qualify.mjs', join(scratch, 'local'), join(scratch, 'global'), '', '--list', ...options],
    {cwd: root, encoding: 'utf8', env: {...process.env, PROTEAN_ZIG_EXE: 'zig'}});
  } finally {
    rmSync(scratch, {recursive: true, force: true});
  }
}

function lanes(output) {
  const pattern = /^(?:Full qualification lane|Lane) (\S+)(?: \((\d+) s\))? runs (.*)$/;
  return output.split('\n').filter(line => pattern.test(line)).map(line => {
    const [, name, seconds, groups] = line.match(pattern);
    return {name, seconds: Number(seconds), groups: groups.split(', ').map(entry => {
      const [, group, budget] = entry.match(/^(\S+)(?: \((\d+) s\))?$/);
      return {group, budget: Number(budget)};
    })};
  });
}

for (const host of hosts) {
  test(`full qualification on ${host.platform} ${host.arch} runs every required group`, () => {
    const planned = new Set(lanes(list(host)).flatMap(lane => lane.groups.map(entry => entry.group)));
    assert.deepEqual([...essential, ...host.required].filter(group => !planned.has(group)), []);
  });
}

function admitted(seconds) {
  const result = spawnSync(process.execPath, ['test/protean/installations.mjs'], {cwd: root, encoding: 'utf8',
    env: {...process.env, PROTEAN_QUALIFICATION_BUDGET_SECONDS: String(seconds),
      PROTEAN_ZIG_EXE: join(tmpdir(), 'protean-absent-zig')}});
  assert.notEqual(result.status, 0);
  return !result.stderr.includes('invalid qualification budget');
}

test('every group a promotion lane runs receives a budget it admits', () => {
  for (const host of hosts) {
    const [lane] = lanes(list(host, '--group', 'promotion,downstream-identity'));
    assert.equal(lane.seconds, 5400);
    for (const {group, budget} of lane.groups) {
      assert(budget <= lane.seconds, group);
      if (group === 'downstream-identity') assert(admitted(budget), `${group} refuses ${budget} s`);
    }
  }
});

test('only the promotion proof receives the extended budget', () => {
  const proof = new Set(['setup', 'promotion-fixture', 'promotion-export', 'promotion-tests', 'promotion']);
  for (const host of hosts) for (const lane of lanes(list(host))) {
    const extended = lane.groups.some(({group}) => group === 'promotion-tests');
    assert.equal(lane.seconds, extended ? 5400 : 600, lane.name);
    if (extended) assert.deepEqual(lane.groups.map(({group}) => group).filter(group => !proof.has(group)), [],
      `${lane.name} runs more than the promotion proof in its extended budget`);
  }
});

test('a selected group passes through the real qualification loop', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'protean-loop-'));
  const repo = join(scratch, 'repo');
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
    key === 'PROTEAN_QUALIFICATION_GROUPS' || !/^(GIT_|PROTEAN_(QUALIFICATION|PRODUCT|DOWNSTREAM|PROMOTION)_)/.test(key)));
  try {
    mkdirSync(join(repo, 'tools/native'), {recursive: true});
    for (const file of readdirSync(join(root, 'tools/native')).filter(name => /\.(mjs|json)$/.test(name)))
      copyFileSync(join(root, 'tools/native', file), join(repo, 'tools/native', file));
    writeFileSync(join(repo, 'tools/tiger-style.sh'), 'test "$1 $2" = "--all HEAD"\n');
    const git = (...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false',
      '-c', 'user.name=qualification', '-c', 'user.email=qualification@example.invalid', '-C', repo, ...args], {env});
    git('init', '--quiet');
    git('add', '.');
    git('commit', '--quiet', '-m', 'fixture');
    const result = spawnSync(process.execPath, ['tools/native/qualify.mjs', join(scratch, 'local'),
      join(scratch, 'global'), '', '--group', 'tigerstyle'],
    {cwd: repo, encoding: 'utf8', timeout: 120_000, env: {...env, PROTEAN_ZIG_EXE: 'zig'}});
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.match(result.stdout, /^Passed tigerstyle \d+\.\d{3}s$/m);
    assert.match(result.stdout, /^Passed lane selected \d+\.\d{3}s$/m);
    assert.match(result.stdout, /^Selected groups passed: tigerstyle$/m);
  } finally {
    rmSync(scratch, {recursive: true, force: true});
  }
});
