import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync} from 'node:fs';
import {availableParallelism, totalmem} from 'node:os';
import {basename, dirname, isAbsolute, join, resolve} from 'node:path';
import {runQualificationCommand} from './qualification_process.mjs';
import {acquireWorkspace, gitEnvironment} from './qualification_workspace.mjs';

const started = performance.now();
const budget = 600_000;
const [cacheArg, globalArg, systemPackages, ...options] = process.argv.slice(2);
const zig = process.env.PROTEAN_ZIG_EXE;
const mac = process.platform === 'darwin' && process.arch === 'arm64';
const linux = process.platform === 'linux' && process.arch === 'x64';
assert(mac || linux, 'qualification requires an arm64 macOS or x86-64 Linux host');
assert(zig && cacheArg && globalArg && (systemPackages === '' || isAbsolute(systemPackages)), 'invoke zig build qualify');
const localCache = resolve(cacheArg), globalCache = resolve(globalArg);
const env = gitEnvironment({...process.env, ZIG_GLOBAL_CACHE_DIR: globalCache});
delete env.ZIG_PROGRESS;
delete env.ZIG_LOCAL_PKG_DIR;
const listing = options.length === 1 && options[0] === '--list';
const selection = options.length === 2 && options[0] === '--group' ? options[1].split(',') : null;
const laneName = options.length === 2 && options[0] === '--lane' ? options[1] : null;
assert(options.length === 0 || listing || selection?.every(Boolean) || laneName,
  'usage: zig build qualify [-- --list | -- --group NAME[,NAME...] | -- --lane NAME]');
const source = realpathSync(resolve(import.meta.dirname, '../..'));
const measuredHost = mac ? 'macOS arm64' : 'Linux x86-64';
const recorded = JSON.parse(readFileSync(join(source, 'tools/native/qualification_groups.json')));
const measured = new Map(recorded.measured.filter(entry => entry.host === measuredHost)
  .map(entry => [entry.group, entry]));
const hostLanes = recorded.lanes.filter(lane => lane.host === measuredHost);
const seconds = ms => (ms / 1000).toFixed(3) + 's';
const inputs = '.protean-native/inputs';
const controller = new AbortController();
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP'])
  process.once(signal, () => controller.abort(new Error(signal)));

function sharedDeadline() {
  let pid = process.ppid, age = 0;
  while (pid > 1) {
    let row;
    try { row = execFileSync('ps', ['-p', String(pid), '-o', 'ppid=,etime=,comm='], {encoding: 'utf8'}).trim(); }
    catch { break; }
    const match = row.match(/^(\d+)\s+([\d:-]+)\s+(.+)$/);
    if (!match || !['zig', 'maker', basename(zig)].includes(basename(match[3]))) break;
    const [time, days] = match[2].split('-').reverse();
    age = (Number(days ?? 0) * 86400 + time.split(':').reduce((a, b) => a * 60 + Number(b), 0) + 1) * 1000;
    pid = Number(match[1]);
  }
  return started + budget - age;
}
const deadline = sharedDeadline();
const origin = deadline - budget;
let activeDeadline = deadline;
const identityKeys = ['program_sha256', 'application_assets_sha256', 'dependencies', 'compiler', 'target',
  'artifact_zig_backend'];
const git = (cwd, ...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false', '-C', cwd, ...args],
  {env, encoding: 'utf8', timeout: Math.max(1, Math.ceil(Math.min(budget, activeDeadline - performance.now())))}).trimEnd();
const clean = cwd => {
  assert.equal(git(cwd, 'status', '--porcelain', '--untracked-files=all',
    '--ignore-submodules=none'), '', 'qualification requires the complete committed candidate');
  const flagged = git(cwd, 'ls-files', '-v').split('\n').filter(line => /^([a-z]|S) /.test(line));
  assert.equal(flagged.length, 0, 'index flags hide working-tree edits: ' + flagged.slice(0, 3).join(', '));
};

function checkout(directory, candidate) {
  const work = join(directory, 'source');
  const prepare = () => {
    if (!existsSync(join(work, '.git', 'HEAD')) || existsSync(join(work, '.git', 'objects', 'info', 'alternates'))) {
      rmSync(work, {recursive: true, force: true});
      git(directory, '-c', 'init.defaultBranch=qualification', 'init', '--quiet', '--template=', '--', work);
    }
    git(work, 'fetch', '--quiet', '--no-tags', '--update-shallow', '--', source, '+HEAD:refs/qualification/candidate');
    assert.equal(git(work, 'rev-parse', 'refs/qualification/candidate'), candidate, 'source HEAD moved');
    mkdirSync(join(work, '.git', 'info'), {recursive: true});
    writeFileSync(join(work, '.git', 'info', 'attributes'), '* -text -eol -filter -ident\n');
    git(work, 'clean', '-ffdx', '-e', '/zig-pkg/');
    git(work, 'checkout', '--quiet', '--force', '--detach', candidate);
    assert.equal(git(work, 'rev-parse', 'HEAD'), candidate);
    clean(work);
  };
  try { prepare(); }
  catch (error) {
    if (error.message === 'source HEAD moved' || error.signal) throw error;
    console.warn('Rebuilding qualification checkout:', error.message.split('\n')[0]);
    rmSync(work, {recursive: true, force: true});
    prepare();
  }
  return work;
}

function seedArchives(work) {
  const read = file => JSON.parse(readFileSync(join(work, 'conformance/protean', file)));
  const lock = read('dependencies.lock.json'), native = read('native-dependencies.lock.json');
  mkdirSync(join(work, inputs), {recursive: true});
  for (const file of [`horos-${lock.boundary.commit}.tar.gz`, `kosmos-${lock.world.commit}.tar.gz`,
    native.sqlite.archive.root + '.zip']) {
    const origin = join(source, inputs, file), target = join(work, inputs, file);
    if (existsSync(target) || !existsSync(origin)) continue;
    const partial = target + '.partial-' + process.pid;
    copyFileSync(origin, partial);
    renameSync(partial, target);
  }
}

function packQualifiedProduct(work, prefix, archive) {
  const stage = join(prefix, 'qualified-product');
  rmSync(stage, {recursive: true, force: true});
  mkdirSync(join(stage, 'adaptive-example'), {recursive: true});
  const binary = join(prefix, 'bin/protean');
  cpSync(binary, join(stage, 'protean'));
  writeFileSync(join(stage, 'protean.build.json'), execFileSync(binary, ['describe-build']));
  cpSync(join(work, 'tools/native/install.mjs'), join(stage, 'install.mjs'));
  cpSync(join(work, 'docs/native-single-binary.md'), join(stage, 'RUNBOOK.md'));
  cpSync(join(work, 'examples/adaptive/README.md'), join(stage, 'ADAPTIVE.md'));
  cpSync(join(prefix, 'protean/adaptive'), join(stage, 'adaptive-program'), {recursive: true});
  cpSync(join(work, 'examples/adaptive/adaptive.example.json'),
    join(stage, 'adaptive-example/adaptive.example.json'));
  cpSync(join(work, 'examples/adaptive/skills'), join(stage, 'adaptive-example/skills'), {recursive: true});
  execFileSync('tar', ['-czf', archive, '-C', stage, 'protean', 'protean.build.json', 'install.mjs',
    'RUNBOOK.md', 'ADAPTIVE.md', 'adaptive-program', 'adaptive-example']);
}

function inventory(work, prefix) {
  const directPrefix = join(prefix, 'direct');
  const direct = ['-Dtarget=x86_64-linux-musl', '-Dnative-direct=true'];
  const offline = systemPackages ? ['--system', systemPackages] : [];
  const jobs = Math.max(1, Math.min(availableParallelism(), Math.floor(totalmem() / 3 / 2 ** 30)));
  const buildIn = (dest, ...targets) => [zig, 'build', ...targets, '-Doptimize=safe', '-j' + jobs, '--prefix',
    dest, '--cache-dir', localCache, '--summary', 'all', ...offline];
  const build = (...targets) => buildIn(prefix, ...targets);
  const smoke = (root, backend) => [process.execPath, 'test/protean/native_adaptive.mjs', join(root, 'bin/protean'),
    join(root, 'protean/adaptive/application.json'), join(root, 'protean/adaptive/program.bpi3'), 'smoke', backend];
  const commands = new Map();
  const add = (name, command, needs = []) => commands.set(name, {name, command, needs});
  add('tigerstyle', ['bash', 'tools/tiger-style.sh', '--all', 'HEAD']);
  add('tigerstyle-integration', ['bash', 'tools/test-tiger-style.sh',
    ...(selection?.includes('tigerstyle-integration') ? [] : ['--if-changed', localCache])]);
  add('setup', [zig, 'run', 'tools/native/dependencies.zig', '--cache-dir', localCache, '--', 'setup',
    'conformance/protean/dependencies.lock.json', 'conformance/protean/native-dependencies.lock.json',
    inputs, zig, ...(systemPackages ? ['--offline'] : [])]);
  add('authoring-https', build('check-protean', 'check-native-hash', 'check-native-https'), ['setup']);
  add('product', build('protean'), ['setup']);
  add('laws', build('check-native-laws'), ['setup']);
  if (mac) add('native-build-and-tests', build('protean', 'check-protean', 'check-native-hash', 'check-native-https', 'check-native-laws'),
    ['setup']);
  if (linux) {
    add('direct-product', buildIn(directPrefix, 'protean', 'check-native-direct-hash', ...direct), ['setup']);
    add('direct-smoke', smoke(directPrefix, 'stage2_x86_64'), ['direct-product']);
  }
  add('native-smoke', smoke(prefix, 'stage2_llvm'), ['product']);
  add('native-placement', [process.execPath, 'test/protean/native_placement.mjs', join(prefix, 'bin/protean')], ['product']);
  add('realization-placement', [process.execPath, 'test/protean/native_placement.mjs', join(prefix, 'bin/protean'),
    'direct'], ['product']);
  for (const realization of ['direct', 'lockstep'])
    add('realization-' + realization, buildIn(join(prefix, 'realization-' + realization), 'check-native-owner-tasks',
      'check-native-owner-adaptive', 'check-native-recovery-crash', '-Dtest-realization=' + realization), ['setup']);
  add('downstream-identity', [process.execPath, 'test/protean/installations.mjs', inputs, join(prefix, 'bin/protean')], ['product']);
  add('downstream', [process.execPath, 'test/protean/installations.mjs', inputs], ['setup']);
  const full = hostLanes.length ? hostLanes : [{name: 'full', groups: ['tigerstyle', 'tigerstyle-integration',
    'setup', 'authoring-https', 'product', 'laws', 'direct-product', 'direct-smoke', 'native-smoke',
    'native-placement', 'realization-placement', 'downstream-identity']}];
  return {commands, full};
}

function selected(commands, names) {
  const result = new Set();
  function include(group) {
    assert(commands.has(group), 'unknown qualification group: ' + group);
    if (result.has(group)) return;
    for (const prerequisite of commands.get(group).needs) include(prerequisite);
    result.add(group);
  }
  names.forEach(include);
  return [...result];
}

function plan(commands, full) {
  if (selection) return [{name: 'selected', groups: selected(commands, selection)}];
  const lanes = laneName ? full.filter(lane => lane.name === laneName) : full;
  assert(lanes.length > 0, 'unknown qualification lane: ' + laneName);
  return lanes.map(lane => ({name: lane.name, groups: selected(commands, lane.groups)}));
}

if (listing) {
  const {commands, full} = inventory(source, '');
  for (const lane of plan(commands, full))
    console.log('Full qualification lane', lane.name, 'runs', lane.groups.join(', '));
  for (const name of commands.keys()) console.log('--group', name, 'runs', selected(commands, [name]).join(', '));
  process.exit(0);
}

let lease, pending = [], passed = 0, skipped = 0;
let planned, invalidSelection;
try {
  const {commands, full} = inventory(source, '');
  planned = plan(commands, full).flatMap(lane => lane.groups);
} catch (error) { invalidSelection = error; }
const ran = new Set();
try {
  if (invalidSelection) throw invalidSelection;
  const candidate = git(source, 'rev-parse', '--verify', 'HEAD^{commit}');
  clean(source);
  env.PROTEAN_QUALIFICATION_COMMIT = candidate;
  env.PROTEAN_QUALIFICATION_GIT_SOURCE = source;
  const key = createHash('sha256').update(source).digest('hex');
  const slots = join(globalCache, 'protean-qualification', key);
  lease = acquireWorkspace(slots, 'run');
  const directory = join(slots, 'checkout-' + lease.slot);
  mkdirSync(directory, {recursive: true});
  const work = checkout(directory, candidate);
  const {commands, full} = inventory(work, lease.path);
  const lanes = plan(commands, full);
  pending = lanes.flatMap(lane => lane.groups);
  planned = undefined;
  console.log('Protean local qualification', candidate, process.platform, process.arch,
    '600 s per lane (owner decision 2026-11-26)');
  for (const [index, lane] of lanes.entries()) {
    const laneStart = performance.now();
    const laneDeadline = index === 0 ? deadline : laneStart + budget;
    activeDeadline = laneDeadline;
    const recordedLane = measured.get('lane-' + lane.name);
    console.log('Starting lane', lane.name,
      ...(recordedLane ? [`(recorded ${recordedLane.cold} s cold, ${recordedLane.warm} s warm)`] : []));
    for (const name of lane.groups) {
      if (ran.has(name)) { pending.shift(); continue; }
      const [program, ...args] = commands.get(name).command;
      const start = performance.now();
      const conditional = name === 'tigerstyle-integration' && !selection?.includes(name);
      if (name === 'setup') seedArchives(work);
      const recorded = measured.get(name);
      console.log('Starting', name,
        ...(recorded ? [`(recorded ${recorded.cold} s cold, ${recorded.warm} s warm)`] : []));
      const code = await runQualificationCommand(program, args, {cwd: work, env, signal: controller.signal,
        deadline: laneDeadline, allowedExitCodes: conditional ? [0, 77] : [0]});
      if (code === 77) { skipped++; console.log('Skipped', name, '(launcher inputs unchanged)'); }
      else { passed++; console.log('Passed', name, seconds(performance.now() - start)); }
      ran.add(name);
      pending.shift();
    }
    assert(performance.now() < laneDeadline, 'lane ' + lane.name + ' exceeded its 600 s deadline');
    const laneOrigin = index === 0 ? origin : laneStart;
    console.log('Passed lane', lane.name, seconds(performance.now() - laneOrigin));
  }
  const identityPath = process.env.PROTEAN_PRODUCT_IDENTITY;
  if (identityPath && (ran.has('product') || ran.has('native-build-and-tests'))) {
    const manifest = JSON.parse(execFileSync(join(lease.path, 'bin/protean'), ['describe-build'], {encoding: 'utf8'}));
    writeFileSync(identityPath, JSON.stringify(Object.fromEntries(identityKeys.map(key => [key, manifest[key]]))));
  }
  const productArchive = process.env.PROTEAN_PRODUCT_ARCHIVE;
  if (productArchive && (ran.has('product') || ran.has('native-build-and-tests')))
    packQualifiedProduct(work, lease.path, resolve(productArchive));
  clean(work);
  assert.equal(git(work, 'rev-parse', 'HEAD'), candidate, 'qualification checkout changed');
  lease.release();
  lease = undefined;
  controller.signal.throwIfAborted();
  console.log(selection ? 'Selected groups passed:' : laneName ? 'Qualified lane ' + laneName + ':' : 'Qualified',
    selection?.join(', ') ?? candidate);
} catch (error) {
  console.error(error.message);
  console.error('Incomplete qualification. Remaining groups:', (planned ?? pending).join(', '));
  process.exitCode = 1;
} finally {
  lease?.release();
  console.log('Passed', passed, 'groups, skipped', skipped, 'in', seconds(performance.now() - origin),
    'since zig build started');
}
