import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {mkdtempSync, rmSync} from 'node:fs';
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
