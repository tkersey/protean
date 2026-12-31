import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test from 'node:test';
import {fileURLToPath} from 'node:url';

const root = fileURLToPath(new URL('../..', import.meta.url));
const essential = ['storage', 'tigerstyle', 'tigerstyle-integration', 'setup', 'product', 'native-smoke', 'native-placement',
  'realization-placement', 'concurrency', 'ahead', 'downstream-identity', 'realization-direct-tests',
  'realization-direct-recovery', 'realization-direct', 'realization-lockstep-tests',
  'realization-lockstep-recovery', 'realization-lockstep'];
const hosts = [
  {platform: 'darwin', arch: 'arm64', required: ['native-build-and-tests', 'promotion'],
    outputs: ['promotion-tests'], omitted: 'laws'},
  {platform: 'linux', arch: 'x64', required: ['authoring-https', 'laws', 'direct-smoke', 'owner-tasks', 'workspace-general'],
    outputs: ['laws-tests', 'direct-product', 'owner-tasks-tests', 'workspace-general-tests'], omitted: 'promotion'},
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

  test(`prebuilt listing on ${host.platform} ${host.arch} requires only the host plan's outputs`, t => {
    const directory = mkdtempSync(join(tmpdir(), 'protean-prebuilt-'));
    t.after(() => rmSync(directory, {recursive: true, force: true}));
    const prebuilt = (...options) => list(host, '--prebuilt', directory, ...options);
    const inventory = list(host);
    assert(inventory.includes('--group ' + host.omitted + ' runs '));
    for (const output of ['product', 'ahead-tests', 'concurrency-tests', 'realization-direct-tests',
      'realization-lockstep-tests', ...host.outputs]) mkdirSync(join(directory, output));
    const listed = prebuilt();
    const downstream = lanes(prebuilt('--group', 'downstream-identity'))[0].groups.map(row => row.group);
    assert(downstream.includes('setup') && downstream.indexOf('setup') < downstream.indexOf('downstream-identity'));
    assert.deepEqual(lanes(listed).map(lane => lane.name), lanes(inventory).map(lane => lane.name));
    assert.match(listed, /^--group concurrency runs concurrency$/m);
    assert.throws(() => prebuilt('--group', host.omitted), new RegExp('prebuilt ' + host.omitted + '-tests is missing'));
    mkdirSync(join(directory, host.omitted + '-tests'));
    assert.deepEqual(lanes(prebuilt('--group', host.omitted))[0].groups.map(row => row.group), [host.omitted]);
    rmSync(join(directory, 'product'), {recursive: true});
    assert.throws(() => prebuilt(), /prebuilt product is missing/);
    assert.throws(() => prebuilt('--lane', 'native'), /prebuilt product is missing/);
  });
}

test('hosted owner and workspace suites build once and run from the handed-off executable', () => {
  const directory = mkdtempSync(join(tmpdir(), 'protean-handoff-'));
  try {
    for (const suite of ['owner-tasks', 'workspace-general']) {
      const plan = (...mode) => lanes(list(hosts[1], ...mode, '--group', suite))[0].groups.map(row => row.group);
      assert.deepEqual(plan('--build-only', directory), ['setup', suite + '-tests']);
      mkdirSync(join(directory, suite + '-tests'));
      assert.deepEqual(plan('--prebuilt', directory), [suite]);
    }
  } finally {
    rmSync(directory, {recursive: true, force: true});
  }
});

test('every group a promotion lane runs receives a budget it admits', () => {
  for (const host of hosts) {
    const [lane] = lanes(list(host, '--group', 'promotion'));
    assert.equal(lane.seconds, 5400);
    for (const {group, budget} of lane.groups)
      assert(budget <= (group === 'promotion-tests' ? lane.seconds : 900), group);
  }
});

test('only a lane that builds the promotion proof receives the extended budget', () => {
  for (const host of hosts) {
    const [proof] = lanes(list(host, '--group', 'promotion'));
    const proven = new Set(proof.groups.map(({group}) => group));
    for (const lane of lanes(list(host))) {
      const extended = lane.groups.every(({group}) => proven.has(group));
      assert.equal(lane.seconds, extended ? 5400 : 600, lane.name);
    }
  }
});

test('a hosted build job may extend its lane only to the budget of the build it runs', () => {
  const linux = hosts[1];
  const budget = (seconds, groups) => lanes(list(linux, '--budget-seconds', String(seconds), '--group', groups))[0];
  const product = budget(1500, 'native-smoke,native-placement,realization-placement');
  assert.equal(product.seconds, 1500);
  assert(product.groups.some(({group, budget}) => group === 'product' && budget === 1500));
  assert.equal(budget(5400, 'promotion').seconds, 5400);
  assert.equal(budget(900, 'concurrency').seconds, 900);
  assert.throws(() => list(linux, '--budget-seconds', '901', '--group', 'promotion,concurrency'));
  assert.throws(() => list(linux, '--budget-seconds', '1501', '--group', 'native-smoke'));
  for (const groups of ['concurrency', 'ahead', 'laws'])
    assert.throws(() => list(linux, '--budget-seconds', '901', '--group', groups), groups);
});

test('ahead roots can be imported without a script path', () => {
  const program = 'import {aheadRoots} from "./tools/native/ahead_roots.mjs"; console.log(typeof aheadRoots);';
  for (const args of [[], ['--eval', program]]) {
    const output = execFileSync(process.execPath, ['--input-type=module', ...args],
      {cwd: root, encoding: 'utf8', input: program});
    assert.equal(output, 'function\n');
  }
});

test('ahead roots preserve adjacent files, the source and prior outputs', t => {
  const source = mkdtempSync(join(tmpdir(), 'protean-ahead-'));
  t.after(() => rmSync(source, {recursive: true, force: true}));
  const core = Buffer.from([0, 42, 255]);
  const name = createHash('sha256').update(core).digest('hex') + '.kar';
  const write = directory => execFileSync(process.execPath, ['tools/native/ahead_roots.mjs', source, directory],
    {cwd: root, stdio: 'pipe'});
  mkdirSync(join(source, 'src'));
  writeFileSync(join(source, 'src/semantic-core.kar'), core);
  const output = join(source, 'build/roots');
  write(output);
  assert.deepEqual(readdirSync(output), [name]);
  writeFileSync(join(output, 'existing.kar'), 'other');
  write(output);
  assert.deepEqual(readFileSync(join(output, name)), core);
  assert.equal(readFileSync(join(output, 'existing.kar'), 'utf8'), 'other');
  write(source);
  assert.deepEqual(readFileSync(join(source, 'src/semantic-core.kar')), core);
  writeFileSync(join(source, name), 'conflict');
  assert.throws(() => write(source));
  assert.equal(readFileSync(join(source, name), 'utf8'), 'conflict');
});

test('ahead roots follow source and output aliases before parent components', t => {
  const cwd = mkdtempSync(join(tmpdir(), 'protean ahead '));
  t.after(() => rmSync(cwd, {recursive: true, force: true}));
  const actual = join(cwd, 'real parent');
  const core = Buffer.from([0, 42, 255]);
  const name = createHash('sha256').update(core).digest('hex') + '.kar';
  mkdirSync(join(actual, 'src'), {recursive: true});
  writeFileSync(join(actual, 'src/semantic-core.kar'), core);
  mkdirSync(join(cwd, 'src'));
  writeFileSync(join(cwd, 'src/semantic-core.kar'), 'other core');
  mkdirSync(join(cwd, 'build roots'));
  symlinkSync('real parent/src', join(cwd, 'source link'));
  const script = join(root, 'tools/native/ahead_roots.mjs');
  for (const source of ['./source link/..', cwd + '/source link/..']) {
    const output = execFileSync(process.execPath, [script, source, source + '/./build roots'], {cwd, encoding: 'utf8'});
    assert.equal(output, join(realpathSync(actual), 'build roots') + '\n');
    assert.deepEqual(readFileSync(join(actual, 'build roots', name)), core);
    assert.deepEqual(readdirSync(join(cwd, 'build roots')), []);
  }
});

function checkDeadlines(repo, scratch, env, zig) {
  const clock = `
    import child from 'node:child_process';
    import fs from 'node:fs';
    import {syncBuiltinESMExports} from 'node:module';
    let elapsed = 0;
    performance.now = () => elapsed;
    const {spawn} = child, {rmSync, renameSync} = fs;
    child.spawn = (program, args, options) => {
      const command = spawn(program, args, options);
      command.once('exit', () => {
        if (args.includes('tools/native/dependencies.zig')) elapsed += Number(process.env.SETUP_MS);
        if (args.includes('-czf')) elapsed += Number(process.env.ARCHIVE_MS);
        else if (args.includes('protean')) elapsed += Number(process.env.PRODUCT_MS);
      });
      return command;
    };
    fs.rmSync = (path, options) => {
      if (path.endsWith('/run 0') && fs.existsSync(path)) {
        if (process.env.RELEASE_MS === 'fail') throw Error('workspace release failed');
        if (process.env.RELEASE_MS === 'abort') process.kill(process.pid, 'SIGTERM');
        else elapsed += Number(process.env.RELEASE_MS);
      }
      return rmSync(path, options);
    };
    fs.renameSync = (from, to) => {
      renameSync(from, to);
      if (to === process.env.DELAY_OUTPUT) elapsed += 1500000;
    };
    syncBuiltinESMExports();
  `;
  for (const [setup, product, release, failure, packaging = 0, delay] of [
    [899999, 500000, 99999, null],
    [900000, 1, 0, /deadline/],
    [0, 1490000, 0, null],
    [1, 1499999, 0, /deadline/],
    [1, 1, 0, /deadline/, 1499998],
    [1, 1, 0, /deadline/, 0, 'release.tar.gz'],
    [1, 1, 0, /deadline/, 0, 'candidate'],
    [1, 1, 1499998, /deadline/],
    [1, 1, 'fail', /workspace release failed/],
    [1, 1, 'abort', /SIGTERM/],
  ]) {
    const artifacts = mkdtempSync(join(scratch, 'timed-'));
    const archive = join(artifacts, 'release.tar.gz'), identity = artifacts + '.json';
    if (delay) writeFileSync(identity, 'previous');
    const build = spawnSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(clock),
      'tools/native/qualify.mjs', join(scratch, 'local'), mkdtempSync(join(scratch, 'timed-global-')), '',
      '--build-only', artifacts, '--group', 'product', '--budget-seconds', '1500'],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: zig,
      PROTEAN_PRODUCT_ARCHIVE: archive, PROTEAN_PRODUCT_IDENTITY: identity, ARCHIVE_MS: String(packaging),
      DELAY_OUTPUT: delay && join(artifacts, delay),
      SETUP_MS: String(setup), PRODUCT_MS: String(product), RELEASE_MS: String(release)}});
    const log = build.stdout + build.stderr;
    if (failure) {
      assert.notEqual(build.status, 0, log);
      assert.match(build.stderr, failure, log);
      assert.doesNotMatch(build.stdout, /^(Passed lane|Selected groups passed|Qualified|Build-only complete)/m);
    } else assert.equal(build.status, 0, log);
    assert.equal(existsSync(join(artifacts, 'candidate')), !failure, log);
    assert.equal(existsSync(archive), !failure, log);
    if (delay) assert.equal(readFileSync(identity, 'utf8'), 'previous', log);
    else assert.equal(existsSync(identity), !failure, log);
    if (release) assert(existsSync(join(artifacts, 'product/bin/protean')), log);
  }
}

test('the qualification loop preserves selected groups, Linux owner assignments and macOS native configurations', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'protean-loop-'));
  const repo = join(scratch, 'repo');
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
    key === 'PROTEAN_QUALIFICATION_GROUPS' || !/^(GIT_|PROTEAN_(QUALIFICATION|PRODUCT|DOWNSTREAM|PROMOTION)_)/.test(key)));
  try {
    mkdirSync(join(repo, 'tools/native'), {recursive: true});
    for (const file of readdirSync(join(root, 'tools/native')).filter(name => /\.(mjs|json)$/.test(name)))
      copyFileSync(join(root, 'tools/native', file), join(repo, 'tools/native', file));
    mkdirSync(join(repo, 'conformance/protean'), {recursive: true});
    const archives = ['horos-a.tar.gz', 'kosmos-b.tar.gz', 'sqlite.zip'];
    const digest = name => createHash('sha256').update(name).digest('hex');
    writeFileSync(join(repo, 'conformance/protean/dependencies.lock.json'), JSON.stringify({
      boundary: {commit: 'a', archive: {sha256: digest(archives[0])}},
      world: {commit: 'b', archive: {sha256: digest(archives[1])}},
    }));
    writeFileSync(join(repo, 'conformance/protean/native-dependencies.lock.json'),
      JSON.stringify({sqlite: {archive: {root: 'sqlite', sha256: digest(archives[2])}}}));
    writeFileSync(join(repo, '.gitignore'), archives.map(name => '/.protean-native/inputs/' + name).join('\n'));
    mkdirSync(join(repo, '.protean-native/inputs/kosmos/src'), {recursive: true});
    writeFileSync(join(repo, '.protean-native/inputs/kosmos/src/semantic-core.kar'), 'fixture');
    for (const name of archives) writeFileSync(join(repo, '.protean-native/inputs', name), name);
    mkdirSync(join(repo, 'test/protean'), {recursive: true});
    mkdirSync(join(repo, 'docs'));
    mkdirSync(join(repo, 'examples/adaptive/skills'), {recursive: true});
    for (const file of ['docs/native-single-binary.md', 'examples/adaptive/README.md',
      'examples/adaptive/adaptive.example.json', 'examples/adaptive/skills/example'])
      writeFileSync(join(repo, file), 'fixture');
    writeFileSync(join(repo, 'tools/native/verify_product.mjs'), `import {mkdirSync, writeFileSync} from 'node:fs';
mkdirSync(process.argv[4] + '/bin', {recursive: true});
writeFileSync(process.argv[4] + '/bin/protean', 'installed');
console.log('verify archive', process.argv[2]);
`);
    writeFileSync(join(repo, 'test/protean/installations.mjs'), `import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';
import {join} from 'node:path';
for (const name of ${JSON.stringify(archives)}) assert.equal(readFileSync(join(process.argv[2], name), 'utf8'), name);
console.log('downstream reference', readFileSync(process.argv[3], 'utf8'));
`);
    for (const file of ['native_placement', 'native_adaptive'])
      writeFileSync(join(repo, 'test/protean', file + '.mjs'), "console.log('product probe', process.argv.slice(1));\n");
    writeFileSync(join(repo, 'test/protean/native_recovery_crash.mjs'), "console.log('recovery probe', process.argv[2]);\n");
    writeFileSync(join(repo, 'tools/native/qualification_tests.mjs'),
      "console.log('owner assignment', process.argv[6]); console.log('partition', process.argv[6], process.argv[7]); console.log('suite binary', process.argv[2], process.argv[3]);\n");
    const git = (...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false',
      '-c', 'user.name=qualification', '-c', 'user.email=qualification@example.invalid', '-C', repo, ...args], {env});
    git('init', '--quiet');
    git('add', '.');
    git('commit', '--quiet', '-m', 'fixture');
    const artifacts = join(scratch, 'artifacts');
    const assignments = ['owner-tasks', 'workspace-general', 'laws', 'concurrency'];
    for (const lane of assignments) mkdirSync(join(artifacts, lane + '-tests'), {recursive: true});
    writeFileSync(join(artifacts, 'candidate'), git('rev-parse', 'HEAD').toString().trimEnd());
    const linux = "Object.defineProperty(process,'platform',{value:'linux'});Object.defineProperty(process,'arch',{value:'x64'});";
    const built = execFileSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(linux),
      'tools/native/qualify.mjs', join(scratch, 'local'), join(scratch, 'global'), '',
      '--build-only', join(scratch, 'owner-build'), '--group', 'owner-tasks'],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: '/usr/bin/true'}});
    assert.match(built, /^Passed owner-tasks-tests /m);
    assert.doesNotMatch(built, /^(owner assignment|Selected groups passed|Qualified|Passed lane)/m);
    assert(built.includes('Build-only complete for ' + git('rev-parse', 'HEAD').toString().trimEnd()));
    for (const [prebuilt, actions] of [[false, ''], [true, ''], [true, 'true']]) {
      const output = execFileSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(linux),
        'tools/native/qualify.mjs', join(scratch, 'local'), join(scratch, 'global'), '',
        ...(prebuilt ? ['--prebuilt', artifacts] : []), '--group', assignments.join(',')],
      {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: prebuilt ? undefined : '/usr/bin/true', GITHUB_ACTIONS: actions}});
      assert.deepEqual([...output.matchAll(/^owner assignment (.+)$/gm)].map(row => row[1]), assignments);
    }
    const qualifyShard = (lane, prebuilt) => execFileSync(process.execPath, ['--import',
      'data:text/javascript,' + encodeURIComponent(linux), 'tools/native/qualify.mjs',
      join(scratch, 'local'), join(scratch, 'global'), '', ...(prebuilt ? ['--prebuilt', artifacts] : []),
      '--group', lane], {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: prebuilt ? undefined : '/usr/bin/true',
        PROTEAN_QUALIFICATION_SHARD: '2/3'}});
    for (const lane of ['owner-tasks', 'workspace-general']) {
      assert(qualifyShard(lane, true).includes('partition ' + lane + ' 2/3'));
      assert.throws(() => qualifyShard(lane, false), /requires one prebuilt Linux/);
    }
    assert.throws(() => qualifyShard('laws', true), /requires one prebuilt Linux/);
    for (const lane of ['realization-direct', 'realization-lockstep']) {
      mkdirSync(join(artifacts, lane + '-tests'), {recursive: true});
      for (const prebuilt of [false, true]) {
        const output = execFileSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(linux),
          'tools/native/qualify.mjs', join(scratch, 'local'), join(scratch, 'global'), '',
          ...(prebuilt ? ['--prebuilt', artifacts] : []), '--group', lane],
        {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: '/usr/bin/true'}});
        assert.match(output, /recovery probe .*native-recovery-crash/);
        assert(output.includes('owner assignment ' + (prebuilt ? lane : 'undefined')));
      }
    }
    mkdirSync(join(artifacts, 'product/bin'), {recursive: true});
    writeFileSync(join(artifacts, 'product/bin/protean'), 'raw');
    const runPrebuilt = (group, overrides, flag = '--group') => execFileSync(process.execPath, ['--import',
      'data:text/javascript,' + encodeURIComponent(linux), 'tools/native/qualify.mjs',
      join(scratch, 'local'), join(scratch, 'global'), scratch, '--prebuilt', artifacts, flag, group],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: undefined,
      PROTEAN_PRODUCT_ARCHIVE: join(artifacts, 'release.tar.gz'), ...overrides}});
    const release = runPrebuilt('native-smoke,native-placement,realization-placement');
    assert.doesNotMatch(release, /^Passed setup /m);
    assert.match(release, /verify archive .*release.tar.gz/);
    assert.equal([...release.matchAll(/installed\/bin\/protean/g)].length, 3);
    assert.throws(() => runPrebuilt('storage'), /not a prebuilt executable check/);
    assert.throws(() => runPrebuilt('downstream-identity'), /not a prebuilt executable check/);
    const compiler = {PROTEAN_ZIG_EXE: '/usr/bin/true'};
    for (const output of [runPrebuilt('downstream', compiler, '--lane'),
      runPrebuilt('downstream-identity,native-smoke', compiler)]) {
      assert.equal([...output.matchAll(/^verify archive /gm)].length, 1);
      assert.equal([...output.matchAll(/^Passed setup /gm)].length, 1);
      assert.match(output, /downstream reference installed/);
    }
    const raw = runPrebuilt('downstream-identity', {...compiler, PROTEAN_PRODUCT_ARCHIVE: undefined});
    assert.doesNotMatch(raw, /verify archive/);
    assert.match(raw, /^Passed setup /m);
    assert.match(raw, /downstream reference raw/);
    const fakeZig = join(scratch, 'zig.mjs');
    writeFileSync(fakeZig, `#!${process.execPath}
import {existsSync, mkdirSync, writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
const args = process.argv.slice(2);
if (args[1] === 'tools/tiger_style.zig') {
  console.log('tiger args', JSON.stringify(args));
  if (args[0] === 'test') process.exitCode = Number(process.env.TIGER_EXIT ?? 0);
  else console.log('audit paths', JSON.stringify([process.env.TIGER_STYLE_AUDITOR_DIR, process.env.TIGER_STYLE_CACHE_DIR,
    process.env.TIGER_STYLE_ZIG_EXE]));
} else if (args[0] === 'build') {
  console.log('zig args', JSON.stringify(args));
  if (args.includes('check-native-units') && process.env.FAIL_STORAGE) throw Error('storage failed');
  if (args.includes('protean')) {
    const directory = join(args[args.indexOf('--prefix') + 1], 'bin');
    mkdirSync(directory, {recursive: true});
    mkdirSync(join(directory, '../protean/adaptive'), {recursive: true});
    writeFileSync(join(directory, 'protean'), '#!/bin/sh\\necho \\'{"compiler":"fixture"}\\'\\n', {mode: 0o755});
  }
  if (process.env.PAIR) {
    const core = args.includes('check-realization-blind');
    writeFileSync(join(process.env.PAIR, String(core)), '');
    const end = Date.now() + 3000;
    while (!existsSync(join(process.env.PAIR, String(!core)))) {
      if (Date.now() > end) throw Error('the two native builds never overlapped');
      await delay(10);
    }
  }
}
`);
    chmodSync(fakeZig, 0o755);
    const runner = ['tools/tiger_style.zig', '--cache-dir', join(scratch, 'local')];
    const audit = ['run', ...runner, '--', 'audit', '--head', 'HEAD'];
    const tigerCalls = output => [...output.matchAll(/^tiger args (.+)$/gm)].map(row => JSON.parse(row[1]));
    for (const packages of ['', scratch]) {
      const result = spawnSync(process.execPath, ['tools/native/qualify.mjs', join(scratch, 'local'),
        join(scratch, 'global'), packages, '--group', 'tigerstyle'],
      {cwd: repo, encoding: 'utf8', timeout: 120_000, env: {...env, PROTEAN_ZIG_EXE: fakeZig,
        TIGER_STYLE_AUDITOR_DIR: 'mirror', TIGER_STYLE_CACHE_DIR: 'audit cache',
        TIGER_STYLE_ZIG_EXE: packages ? 'bin/zig' : 'zig'}});
      assert.equal(result.status, 0, result.stdout + result.stderr);
      assert.deepEqual(tigerCalls(result.stdout), [packages ? [...audit, '--offline'] : audit]);
      assert.deepEqual(JSON.parse(result.stdout.match(/^audit paths (.+)$/m)[1]),
        [join(realpathSync(repo), 'mirror'), join(realpathSync(repo), 'audit cache'),
          packages ? join(realpathSync(repo), 'bin/zig') : 'zig']);
      assert.match(result.stdout, /^Passed tigerstyle \d+\.\d{3}s$/m);
      assert.match(result.stdout, /^Passed lane selected \d+\.\d{3}s$/m);
      assert.match(result.stdout, /^Selected groups passed: tigerstyle$/m);
      assert.match(result.stdout, /^Passed 1 groups, skipped 0 /m);
    }
    const delivery = mkdtempSync(join(scratch, 'delivery-'));
    const archive = join(delivery, 'release.tar.gz'), identity = join(delivery, 'identity.json');
    const qualify = failStorage => spawnSync(process.execPath, ['--import',
      'data:text/javascript,' + encodeURIComponent(linux), 'tools/native/qualify.mjs',
      join(scratch, 'local'), join(scratch, 'global'), ''],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: fakeZig, FAIL_STORAGE: failStorage,
      PROTEAN_PRODUCT_ARCHIVE: archive, PROTEAN_PRODUCT_IDENTITY: identity}});
    writeFileSync(archive, 'prior archive');
    writeFileSync(identity, 'prior identity');
    const failed = qualify('1');
    assert.notEqual(failed.status, 0);
    assert.match(failed.stdout, /^Passed lane native /m);
    assert.match(failed.stderr, /storage failed/);
    assert.deepEqual(readdirSync(delivery).sort(), ['identity.json', 'release.tar.gz']);
    assert.equal(readFileSync(identity, 'utf8'), 'prior identity');
    assert(readFileSync(archive).equals(Buffer.from('prior archive')));
    const success = qualify('');
    assert.equal(success.status, 0, success.stdout + success.stderr);
    assert.deepEqual(readdirSync(delivery).sort(), ['identity.json', 'release.tar.gz']);
    assert.deepEqual(JSON.parse(readFileSync(identity)), {compiler: 'fixture'});
    assert.deepEqual(JSON.parse(execFileSync('tar', ['-xOzf', archive, 'protean.build.json'],
      {env: {...env, TAR_OPTIONS: undefined}})), {compiler: 'fixture'});
    checkDeadlines(repo, scratch, env, fakeZig);
    const darwin = "Object.defineProperty(process,'platform',{value:'darwin'});Object.defineProperty(process,'arch',{value:'arm64'});";
    const mac = (options, opts) => execFileSync(process.execPath, ['--import', 'data:text/javascript,' +
      encodeURIComponent(darwin), 'tools/native/qualify.mjs', join(scratch, 'local'), join(scratch, 'global'), '', ...options],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: fakeZig, ...opts}});
    const calls = output => [...output.matchAll(/^zig args (.+)$/gm)].map(row => JSON.parse(row[1]));
    const linuxBuilds = group => calls(execFileSync(process.execPath, ['--import',
      'data:text/javascript,' + encodeURIComponent(linux), 'tools/native/qualify.mjs',
      join(scratch, 'local'), join(scratch, 'global'), '', '--group', group],
    {cwd: repo, encoding: 'utf8', env: {...env, PROTEAN_ZIG_EXE: fakeZig}}));
    const generator = '-Ddirect-ahead-generator=true';
    const packaged = linuxBuilds('product,ahead-tests');
    assert.equal(packaged.length, 2);
    assert(packaged.every(args => args.includes(generator) && !args.includes('-Dnative-direct=true')));
    const storage = linuxBuilds('storage')[0];
    assert(storage.includes('check-native-units') && storage.includes('check-native-recovery-crash'));
    assert(!storage.includes('check-storage-power') && !storage.includes(generator));
    const macStorage = calls(mac(['--lane', 'storage']))[0];
    assert([storage, macStorage].every(args => args.includes('-Dqualify-storage=true')));
    assert(macStorage.includes('check-storage-power') && macStorage.includes('check-native-units') &&
      macStorage.includes('check-native-recovery-crash'));
    const output = mac(['--lane', 'native'], {PAIR: scratch});
    const builds = calls(output);
    assert.equal(builds.length, 2);
    assert(builds.every(args => !args.includes(generator)));
    const core = builds.find(args => args.includes('check-realization-blind'));
    const ahead = builds.find(args => args.includes('protean'));
    assert.deepEqual(core.slice(1, core.indexOf('-Doptimize=safe')), ['check-protean', 'check-native-hash',
      'check-native-https', 'check-realization-blind', 'build-native-owner-laws-concurrency-check']);
    assert.deepEqual(ahead.slice(1, ahead.indexOf('-Doptimize=safe')), ['protean', 'build-native-ahead-check']);
    assert.deepEqual(tigerCalls(output), [audit, ['test', ...runner]]);
    let previous = -1;
    for (const message of ['Passed ahead-roots ', 'Starting product + ahead-tests', 'Passed tigerstyle ',
      'Passed tigerstyle-integration ', 'Starting native-build-and-tests']) {
      const current = output.indexOf(message);
      assert(current > previous, message);
      previous = current;
    }
    const cache = args => args[args.indexOf('--cache-dir') + 1];
    assert.notEqual(cache(core), cache(ahead));
    assert(!core.some(arg => arg.startsWith('-Dahead=')));
    assert(ahead.some(arg => arg.startsWith('-Dahead=')));
    const suite = output.match(/^suite binary .*native-checks\/verification\/native-owner-laws-concurrency (.*)$/m);
    assert(suite);
    const groups = JSON.parse(readFileSync(join(root, 'tools/native/qualification_groups.json')));
    assert.deepEqual(JSON.parse(suite[1]), [...groups.laws, ...groups.concurrency.map(index => groups.owner[index])]);
    for (const code of ['1', '77']) {
      assert.throws(() => mac(['--lane', 'native'], {TIGER_EXIT: code}), error =>
        error.stderr.includes('exit ' + code) && /^Starting tigerstyle-integration$/m.test(error.stdout) &&
        !/^(Passed lane native |Passed tigerstyle-integration |Starting native-build-and-tests)/m.test(error.stdout));
    }
    assert.match(output, /suite binary .*product\/verification\/native-ahead/);
    for (const group of ['native-smoke', 'native-placement', 'realization-placement', 'concurrency', 'ahead'])
      assert.equal([...output.matchAll(new RegExp('^Passed ' + group + ' ', 'gm'))].length, 1, group);
    const checks = calls(mac(['--group', 'native-build-and-tests']));
    assert.equal(checks.length, 1);
    const [explicit] = checks;
    assert(explicit.includes('check-native-laws') && !explicit.includes('check-realization-blind'));
    for (const [deliverIdentity, deliverArchive] of [[true, false], [false, true], [true, true]]) {
      writeFileSync(archive, 'prior archive');
      writeFileSync(identity, 'prior identity');
      const requested = calls(mac(['--group', 'native-build-and-tests'], {
        PROTEAN_PRODUCT_IDENTITY: deliverIdentity ? identity : undefined,
        PROTEAN_PRODUCT_ARCHIVE: deliverArchive ? archive : undefined,
      }));
      assert.equal(requested.filter(args => args.includes('check-native-laws')).length, 1);
      assert.equal(requested.filter(args => args.includes('protean')).length, 1);
      if (deliverIdentity) assert.deepEqual(JSON.parse(readFileSync(identity)), {compiler: 'fixture'});
      else assert.equal(readFileSync(identity, 'utf8'), 'prior identity');
      if (deliverArchive) assert.deepEqual(JSON.parse(execFileSync('tar', ['-xOzf', archive, 'protean.build.json'],
        {env: {...env, TAR_OPTIONS: undefined}})), {compiler: 'fixture'});
      else assert.equal(readFileSync(archive, 'utf8'), 'prior archive');
    }
    const individual = calls(mac(['--group', 'concurrency-tests,ahead-tests']));
    assert.equal(individual.length, 2);
    const ordinaryJobs = Number(individual[0].find(arg => /^-j[0-9]+$/.test(arg)).slice(2));
    const pairedJobs = '-j' + Math.min(4, ordinaryJobs);
    assert(builds.every(args => args.includes(pairedJobs)));
    assert(individual.every(args => !args.includes('check-native-laws') && !args.includes('protean')));
    assert(individual[0].includes('build-native-owner-concurrency-check'));
    assert(individual[0].some(arg => arg.endsWith('/concurrency-tests')));
    assert(individual[1].some(arg => arg.endsWith('/ahead-tests')));
  } finally {
    rmSync(scratch, {recursive: true, force: true});
  }
});
