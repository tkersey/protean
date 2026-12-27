import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {closeSync, copyFileSync, cpSync, existsSync, linkSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync,
  realpathSync, renameSync, rmSync, symlinkSync, unlinkSync, writeFileSync} from 'node:fs';
import {availableParallelism, totalmem} from 'node:os';
import {basename, dirname, isAbsolute, join, resolve} from 'node:path';
import {setImmediate as nextTurn} from 'node:timers/promises';
import {ownerConcurrencyGroups} from './qualification_inventory.mjs';
import {runQualificationCommand, runQualificationPair} from './qualification_process.mjs';
import {acquireWorkspace, gitEnvironment} from './qualification_workspace.mjs';
import {groupBudget, laneBudget, laneSeconds, promotionBuildSeconds} from './qualification_budget.mjs';

const started = performance.now();
const [cacheArg, globalArg, systemPackages, ...options] = process.argv.slice(2);
const zig = process.env.PROTEAN_ZIG_EXE;
const mac = process.platform === 'darwin' && process.arch === 'arm64';
const linux = process.platform === 'linux' && process.arch === 'x64';
assert(mac || linux, 'qualification requires an arm64 macOS or x86-64 Linux host');
assert(cacheArg && globalArg && (systemPackages === '' || isAbsolute(systemPackages)), 'invoke zig build qualify');
const localCache = resolve(cacheArg), globalCache = resolve(globalArg);
const env = gitEnvironment({...process.env, ZIG_GLOBAL_CACHE_DIR: globalCache});
delete env.ZIG_PROGRESS;
delete env.ZIG_LOCAL_PKG_DIR;
delete env.TAR_OPTIONS;
const usage = 'usage: zig build qualify [-- [--list] [--budget-seconds SECONDS] ' +
  '[--build-only DIRECTORY | --prebuilt DIRECTORY] [--group NAME[,NAME...] | --lane NAME]]';
const listing = options[0] === '--list';
const flagged = listing ? options.slice(1) : options;
const flags = new Map();
for (let index = 0; index < flagged.length; index += 2) {
  const [flag, value] = flagged.slice(index, index + 2);
  assert(['--group', '--lane', '--budget-seconds', '--build-only', '--prebuilt'].includes(flag) && value &&
    !flags.has(flag), usage);
  flags.set(flag, value);
}
const selection = flags.get('--group')?.split(',') ?? null;
const laneName = flags.get('--lane') ?? null;
const mode = flags.has('--build-only') ? 'build' : flags.has('--prebuilt') ? 'run' : 'full';
assert(zig || mode === 'run', 'invoke zig build qualify');
const artifacts = mode === 'full' ? null : resolve(flags.get('--build-only') ?? flags.get('--prebuilt'));
const explicitBudget = flags.has('--budget-seconds') ? Number(flags.get('--budget-seconds')) : null;
const budgetSeconds = explicitBudget ?? laneSeconds;
assert(!(selection && laneName) && !(flags.has('--build-only') && flags.has('--prebuilt')) &&
  (selection?.every(Boolean) ?? true) && Number.isInteger(budgetSeconds) && budgetSeconds > 0 &&
  budgetSeconds <= promotionBuildSeconds, usage);

const source = realpathSync(resolve(import.meta.dirname, '../..'));
const supportedHosts = ['macOS arm64', 'Linux x86-64'];
const measuredHost = mac ? supportedHosts[0] : supportedHosts[1];
const shard = process.env.PROTEAN_QUALIFICATION_SHARD;
if (shard !== undefined) assert(measuredHost === supportedHosts[1] && mode === 'run' &&
  selection?.length === 1 && ['owner-tasks', 'workspace-general'].includes(selection[0]),
  'a qualification shard requires one prebuilt Linux owner or workspace suite');
const recorded = JSON.parse(readFileSync(join(source, 'tools/native/qualification_groups.json')));
const measured = new Map(recorded.measured.filter(entry => entry.host === measuredHost)
  .map(entry => [entry.group, entry]));
const seconds = ms => (ms / 1000).toFixed(3) + 's';
const inputs = '.protean-native/inputs';
const controller = new AbortController();
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP'])
  process.once(signal, () => controller.abort(new Error(signal)));

function buildStart() {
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
  return started - age;
}
const origin = zig ? buildStart() : started;
let activeDeadline;
const identityKeys = ['program_sha256', 'application_assets_sha256', 'dependencies', 'compiler', 'target',
  'artifact_zig_backend'];
const git = (cwd, ...args) => execFileSync('git', ['-c', 'core.hooksPath=/dev/null', '-c', 'core.fsmonitor=false', '-C', cwd, ...args],
  {env, encoding: 'utf8', timeout: Math.max(1, Math.ceil(activeDeadline - performance.now()))}).trimEnd();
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
  for (const [file, expected] of [[`horos-${lock.boundary.commit}.tar.gz`, lock.boundary.archive],
    [`kosmos-${lock.world.commit}.tar.gz`, lock.world.archive], [native.sqlite.archive.root + '.zip', native.sqlite.archive]]) {
    const origin = join(source, inputs, file), target = join(work, inputs, file);
    if (existsSync(target) || !existsSync(origin)) continue;
    if (createHash('sha256').update(readFileSync(origin)).digest('hex') !== expected.sha256) continue;
    const partial = target + '.partial-' + process.pid;
    copyFileSync(origin, partial);
    renameSync(partial, target);
  }
}

const identityPath = process.env.PROTEAN_PRODUCT_IDENTITY;
const archivePath = process.env.PROTEAN_PRODUCT_ARCHIVE;
const productOutputs = [];
function stageOutput(destination) {
  const directory = mkdtempSync(join(dirname(resolve(destination)), '.protean-'));
  const partial = join(directory, 'output');
  productOutputs.push({directory, partial, destination});
  return partial;
}

async function publishOutputs(stamp, checkLane) {
  const rollback = [];
  try {
    for (const {directory, partial, destination} of productOutputs) {
      const previous = join(directory, 'previous');
      const replace = existsSync(destination);
      if (replace) linkSync(destination, previous);
      renameSync(partial, destination);
      rollback.push(() => replace ? renameSync(previous, destination) : unlinkSync(destination));
    }
    if (productOutputs.length) await checkLane();
    if (mode === 'build') {
      renameSync(stamp + '.partial', stamp);
      rollback.push(() => unlinkSync(stamp));
      await checkLane();
    }
  } catch (error) {
    for (const restore of rollback.reverse()) restore();
    throw error;
  }
}

async function stageProduct(work, prefix, stage, deadline) {
  if (!identityPath && !archivePath) return;
  const options = {signal: controller.signal, deadline};
  mkdirSync(stage);
  const binary = join(prefix, 'bin/protean');
  const manifest = join(stage, 'protean.build.json');
  const file = openSync(manifest, 'wx');
  try {
    await runQualificationCommand(binary, ['describe-build'], {...options, stdio: ['ignore', file, 'inherit']});
  } finally { closeSync(file); }
  if (identityPath) {
    const build = JSON.parse(readFileSync(manifest));
    const fields = Object.fromEntries(identityKeys.map(key => [key, build[key]]));
    writeFileSync(stageOutput(identityPath), JSON.stringify(fields), {mode: 0o600});
  }
  if (!archivePath) return;
  mkdirSync(join(stage, 'adaptive-example'));
  cpSync(binary, join(stage, 'protean'));
  cpSync(join(work, 'tools/native/install.mjs'), join(stage, 'install.mjs'));
  cpSync(join(work, 'docs/native-single-binary.md'), join(stage, 'RUNBOOK.md'));
  cpSync(join(work, 'examples/adaptive/README.md'), join(stage, 'ADAPTIVE.md'));
  cpSync(join(prefix, 'protean/adaptive'), join(stage, 'adaptive-program'), {recursive: true});
  cpSync(join(work, 'examples/adaptive/adaptive.example.json'),
    join(stage, 'adaptive-example/adaptive.example.json'));
  cpSync(join(work, 'examples/adaptive/skills'), join(stage, 'adaptive-example/skills'), {recursive: true});
  await runQualificationCommand('tar', ['-czf', stageOutput(archivePath), '-C', stage, 'protean', 'protean.build.json',
    'install.mjs', 'RUNBOOK.md', 'ADAPTIVE.md', 'adaptive-program', 'adaptive-example'], {...options, env});
}

function singleRoot(directory) {
  const entries = readdirSync(directory, {withFileTypes: true});
  assert.equal(entries.length, 1, 'ahead compilation requires exactly one root');
  assert(entries[0].isFile());
  assert.match(entries[0].name, /^[0-9a-f]{64}\.kar$/);
}

function inventory(work, prefix, host = measuredHost) {
  const batchNative = host === supportedHosts[0] && mode === 'full' && !selection &&
    (!laneName || laneName === 'native') && budgetSeconds <= laneSeconds;
  const shared = batchNative ? new Map([['concurrency-tests', 'native-checks'], ['ahead-tests', 'product']]) : new Map();
  const home = name => join(artifacts ?? prefix, shared.get(name) ?? name);
  const archive = mode === 'run' && archivePath;
  const [product, productReady] = archive ?
    [join(prefix, 'installed'), ['verify-product']] : [home('product'), ['product']];
  const groups = JSON.parse(readFileSync(join(work, 'tools/native/qualification_groups.json')));
  const direct = ['-Dtarget=x86_64-linux-musl', '-Dnative-direct=true'];
  const offline = systemPackages ? ['--system', systemPackages] : [];
  const jobs = Math.max(1, Math.min(availableParallelism(), Math.floor(totalmem() / 3 / 2 ** 30)));
  const workspaceCache = join(localCache, 'protean-build', createHash('sha256').update(work).digest('hex'));
  const buildIn = (dest, ...targets) => [zig, 'build', ...targets, '-Doptimize=safe', '-j' + jobs, '--prefix',
    dest, '--cache-dir', batchNative && dest === product ? join(workspaceCache, 'ahead') : workspaceCache,
    '--summary', 'all', ...offline];
  const build = (...targets) => buildIn(prefix, ...targets);
  const smoke = (root, backend) => [process.execPath, 'test/protean/native_adaptive.mjs', join(root, 'bin/protean'),
    join(root, 'protean/adaptive/application.json'), join(root, 'protean/adaptive/program.bpi3'), 'smoke', backend];
  const retained = (tests, name) => join(home(tests), 'verification', name);
  const matrices = [' L6 no refusal escapes the pump', ' L9 the fence matrix'];
  const grouped = (tests, name, filters, independent, ownerLane) => [process.execPath, 'tools/native/qualification_tests.mjs',
    retained(tests, name), JSON.stringify(filters), ...(independent ? ['all', JSON.stringify(independent)] : []),
    ...(host === supportedHosts[1] && ownerLane ? [ownerLane,
      ...(shard !== undefined && selection[0] === ownerLane ? [shard] : [])] : [])];
  const commands = new Map();
  const add = (name, command, needs = [], output = null) => commands.set(name, {name, command, needs, output});
  const built = (name, command) => add(name, command, ['setup'], home(name));
  const aheadRoots = join(prefix, 'ahead-roots');
  const generator = host === supportedHosts[1] ? ['-Ddirect-ahead-generator=true'] : [];
  const ahead = (name, command) => add(name, [...command, ...generator, '-Dahead=' + aheadRoots],
    ['ahead-roots'], home(name));
  const offlineArgs = systemPackages ? ['--offline'] : [];
  add('tigerstyle', [zig, 'run', 'tools/tiger_style.zig', '--cache-dir', localCache, '--',
    'audit', '--head', 'HEAD', ...offlineArgs]);
  add('tigerstyle-integration', [zig, 'test', 'tools/tiger_style.zig', '--cache-dir', localCache]);
  add('setup', [zig, 'run', 'tools/native/dependencies.zig', '--cache-dir', localCache, '--', 'setup',
    'conformance/protean/dependencies.lock.json', 'conformance/protean/native-dependencies.lock.json',
    inputs, zig, ...offlineArgs]);
  add('storage', build('check-native-units', 'check-native-recovery-crash',
    ...(host === supportedHosts[0] ? ['check-storage-power'] : []),
    '-Dqualify-storage=true'), ['setup']);
  add('authoring-https', build('check-protean', 'check-native-hash', 'check-native-https'), ['setup']);
  add('ahead-roots', [process.execPath, 'tools/native/ahead_roots.mjs', join(inputs, 'kosmos'), aheadRoots],
    ['setup']);
  ahead('product', buildIn(home('product'), 'protean'));
  if (archive) add('verify-product', [process.execPath, 'tools/native/verify_product.mjs',
    resolve(archive), home('product'), product], ['product']);
  ahead('ahead-tests', buildIn(home('ahead-tests'), 'build-native-ahead-check'));
  add('ahead', grouped('ahead-tests', 'native-ahead', [['ahead_certification.', 'native_ahead_tests.']]), ['ahead-tests']);
  const fixture = join(prefix, 'promotion-fixture');
  const link = join(prefix, 'promotion-link');
  const promotions = {
    'promotion-export': link + '/../generations',
    promotion: join(home('promotion-tests'), 'generations'),
  };
  const fixtureCommand = [process.execPath, 'tools/native/qualification_tests.mjs',
    join(fixture, 'verification/native-promotion-fixture'), JSON.stringify([['native_promotion.']])];
  add('promotion-fixture', buildIn(fixture, 'build-native-promotion-fixture-check'), ['setup']);
  add('promotion-export', () => {
    const child = join(mode === 'run' ? fixture : home('promotion-tests'), 'verification');
    mkdirSync(child, {recursive: true});
    symlinkSync(child, link);
    return fixtureCommand;
  }, ['promotion-fixture']);
  add('promotion-tests', () => {
    const generations = readdirSync(promotions.promotion);
    assert.equal(generations.length, 1, 'the fixture must export one generation');
    assert.match(generations[0], /^[0-9a-f]{64}$/);
    const roots = `${promotions['promotion-export']}/${generations[0]}/roots`;
    singleRoot(roots);
    return buildIn(home('promotion-tests'), 'build-native-promotion-proof-check', '-Dahead=' + roots);
  }, ['promotion-export'], home('promotion-tests'));
  add('promotion', grouped('promotion-tests', 'native-promotion-proof', [['native_promotion.']]), ['promotion-tests']);
  built('laws-tests', buildIn(home('laws-tests'), 'build-native-laws-check', 'check-realization-blind'));
  add('laws', grouped('laws-tests', 'native-laws', groups.laws, [], 'laws'), ['laws-tests']);
  if (host === supportedHosts[0]) add('native-build-and-tests', buildIn(home('native-checks'), 'check-protean', 'check-native-hash',
    'check-native-https', batchNative ? 'check-realization-blind' : 'check-native-laws'), ['setup']);
  if (host === supportedHosts[1]) {
    for (const [name, executable, filters] of [
      ['owner-tasks', 'native-owner-tasks', groups.owner],
      ['workspace-general', 'workspace-general', groups.workspace],
    ]) {
      const tests = name + '-tests';
      built(tests, buildIn(home(tests), 'build-' + executable + '-check'));
      const independent = name === 'owner-tasks' ?
        [...matrices, 'native_certification. runtime receipts and pages describe a work trace refusal'] : matrices;
      add(name, grouped(tests, executable, filters, independent, name), [tests]);
    }
    built('direct-product', buildIn(home('direct-product'), 'protean', 'check-native-direct-hash', ...direct));
    add('direct-smoke', smoke(home('direct-product'), 'stage2_x86_64'), ['direct-product']);
  }
  add('native-smoke', smoke(product, 'stage2_llvm'), productReady);
  add('native-placement', [process.execPath, 'test/protean/native_placement.mjs', join(product, 'bin/protean')], productReady);
  add('realization-placement', [process.execPath, 'test/protean/native_placement.mjs', join(product, 'bin/protean'),
    'direct'], productReady);
  const owner = groups.realization_owner.map(index => groups.owner[index]);
  for (const realization of ['direct', 'lockstep']) {
    const name = 'realization-' + realization, tests = name + '-tests';
    built(tests, buildIn(home(tests), 'build-native-owner-realization-check', 'build-native-recovery-crash-check',
      '-Dtest-realization=' + realization));
    add(name + '-recovery', [process.execPath, 'test/protean/native_recovery_crash.mjs',
      retained(tests, 'native-recovery-crash')], [tests]);
    const assignment = mode === 'run' || (!selection && !laneName) ? name : undefined;
    add(name, grouped(tests, 'native-owner-realization', owner, matrices, assignment), [tests, name + '-recovery']);
  }
  const ownerCheck = batchNative ? 'native-owner-laws-concurrency' : 'native-owner-concurrency';
  const concurrency = batchNative ? [...groups.laws, ...groups.concurrency.map(index => groups.owner[index])] :
    ownerConcurrencyGroups(groups);
  built('concurrency-tests', buildIn(home('concurrency-tests'), 'build-' + ownerCheck + '-check'));
  add('concurrency', grouped('concurrency-tests', ownerCheck, concurrency, [], 'concurrency'), ['concurrency-tests']);
  add('downstream-identity', [process.execPath, 'test/protean/installations.mjs', inputs, join(product, 'bin/protean')],
    ['setup', ...productReady]);
  add('downstream', [process.execPath, 'test/protean/installations.mjs', inputs], ['setup']);
  function combinedBuild(...groups) {
    const targets = [];
    let options;
    for (const group of groups) {
      const args = commands.get(group).command;
      assert.deepEqual(args.slice(0, 2), [zig, 'build']);
      const split = args.findIndex((arg, i) => i > 1 && arg.startsWith('-'));
      assert(split > 2);
      targets.push(...args.slice(2, split));
      options ??= args.slice(split);
      assert.deepEqual(args.slice(split), options, 'combined targets must share their build configuration');
    }
    const width = options.indexOf('-j' + jobs);
    assert(width >= 0);
    options[width] = '-j' + Math.min(4, jobs);
    return {groups, command: [zig, 'build', ...targets, ...options]};
  }
  const nativeBuilds = batchNative ? [combinedBuild('native-build-and-tests', 'concurrency-tests'),
    combinedBuild('product', 'ahead-tests')] : null;
  return {commands, full: fullLanes(host, commands), product, promotions, aheadRoots, nativeBuilds};
}

function fullLanes(host, commands) {
  const lanes = recorded.lanes.filter(lane => lane.host === host);
  assert(lanes.length > 0, 'no full qualification lanes are recorded for ' + host);
  const planned = new Set(lanes.flatMap(lane => selected(commands, lane.groups, 'full')));
  const omitted = new Set(recorded.omitted.filter(entry => entry.host === host).flatMap(entry => entry.groups));
  const unsettled = [...new Set([...commands.keys(), ...omitted])]
    .filter(name => !commands.has(name) || planned.has(name) === omitted.has(name));
  assert.deepEqual(unsettled, [], host + ' full qualification must run or explicitly omit each group');
  return lanes;
}

function selected(commands, names, selectionMode = mode) {
  const result = new Set();
  function include(group, building) {
    assert(commands.has(group), 'unknown qualification group: ' + group);
    const {needs, output} = commands.get(group);
    if (result.has(group)) return;
    if (selectionMode === 'run' && output) {
      assert(existsSync(output), 'prebuilt ' + group + ' is missing from ' + artifacts);
      return;
    }
    const runs = selectionMode !== 'build' || building || output !== null;
    for (const prerequisite of needs) include(prerequisite, runs);
    if (runs) result.add(group);
  }
  for (const name of names) include(name, false);
  if (selectionMode !== 'run' && (identityPath || archivePath) && names.includes('native-build-and-tests'))
    include('product', false);
  return [...result];
}

function plan(commands, full) {
  const lanes = selection ? [{name: 'selected', groups: selection}] :
    laneName ? full.filter(lane => lane.name === laneName) : full;
  assert(lanes.length > 0, 'unknown qualification lane: ' + laneName);
  const proof = new Set(selected(commands, ['promotion'], 'full'));
  return lanes.map(lane => {
    const groups = selected(commands, lane.groups);
    if (!zig) for (const name of groups) {
      const command = commands.get(name).command;
      assert(command[0] === process.execPath && ['tools/native/qualification_tests.mjs',
        'tools/native/verify_product.mjs', 'test/protean/native_adaptive.mjs',
        'test/protean/native_placement.mjs', 'test/protean/native_recovery_crash.mjs'].includes(command[1]),
      name + ' is not a prebuilt executable check');
    }
    return {name: lane.name, groups, limit: laneBudget(groups, explicitBudget, proof)};
  });
}

for (const host of supportedHosts) inventory(source, '', host);

if (listing) {
  const {commands, full} = inventory(source, '');
  const planned = plan(commands, full);
  for (const lane of planned) {
    const {limit} = lane;
    console.log(`Lane ${lane.name} (${limit} s) runs ` +
      lane.groups.map(name => `${name} (${groupBudget(name, limit)} s)`).join(', '));
  }
  if (!selection && !laneName) {
    const groups = mode === 'run' ? new Set(planned.flatMap(lane => lane.groups)) : commands.keys();
    for (const name of groups) console.log('--group', name, 'runs', selected(commands, [name]).join(', '));
  }
  process.exit(0);
}

let lease, pending = [], passed = 0;
const ran = new Set();
try {
  const initial = inventory(source, '');
  const planned = plan(initial.commands, initial.full);
  pending = planned.flatMap(lane => lane.groups);
  activeDeadline = origin + planned[0].limit * 1000;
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
  const {commands, full, product, promotions, aheadRoots, nativeBuilds} = inventory(work, lease.path);
  const lanes = plan(commands, full);
  pending = lanes.flatMap(lane => lane.groups);
  assert(pending.length > 0, 'the selection runs nothing in ' + mode + ' mode');
  const stamp = artifacts && join(artifacts, 'candidate');
  if (mode === 'run') assert.equal(readFileSync(stamp, 'utf8'), candidate, 'prebuilt outputs belong to another candidate');
  if (mode === 'build') {
    assert(!existsSync(artifacts) || readdirSync(artifacts).length === 0, 'build-only needs an empty ' + artifacts);
    assert(pending.some(name => commands.get(name).output), 'build-only selection builds nothing');
    mkdirSync(artifacts, {recursive: true});
  }
  console.log('Protean local qualification', candidate, process.platform, process.arch, mode);
  for (const [index, lane] of lanes.entries()) {
    const laneOrigin = index === 0 ? origin : performance.now();
    const {limit} = lane;
    const laneDeadline = laneOrigin + limit * 1000;
    activeDeadline = laneDeadline;
    const buildsProduct = lane.groups.includes('product') && !ran.has('product');
    const recordedLane = measured.get('lane-' + lane.name);
    console.log('Starting lane', lane.name,
      ...(recordedLane ? [`(recorded ${recordedLane.cold} s cold, ${recordedLane.warm} s warm)`] : []));
    async function run(groups, command, signal) {
      const start = performance.now();
      const name = groups[0], label = groups.join(' + ');
      const budget = groupBudget(name, limit);
      assert(groups.every(group => groupBudget(group, limit) === budget), 'combined targets must share a budget');
      const deadline = Math.min(laneDeadline, start + budget * 1000);
      const [program, ...args] = typeof command === 'function' ? command() : command;
      const groupEnv = {...env, PROTEAN_QUALIFICATION_BUDGET_SECONDS: String(budget)};
      if (promotions[name]) groupEnv.PROTEAN_PROMOTION_DIR = promotions[name];
      if (name === 'tigerstyle') {
        for (const key of ['TIGER_STYLE_AUDITOR_DIR', 'TIGER_STYLE_CACHE_DIR', 'TIGER_STYLE_ZIG_EXE']) {
          const path = groupEnv[key];
          if (key === 'TIGER_STYLE_ZIG_EXE' && !path?.includes('/')) continue;
          if (path && !isAbsolute(path)) groupEnv[key] = process.cwd() + '/' + path;
        }
      }
      if (name === 'setup') seedArchives(work);
      const recorded = measured.get(name);
      console.log('Starting', label,
        ...(recorded && groups.length === 1 ? [`(recorded ${recorded.cold} s cold, ${recorded.warm} s warm)`] : []));
      await runQualificationCommand(program, args, {cwd: work, env: groupEnv, signal, deadline});
      if (name === 'ahead-roots') singleRoot(aheadRoots);
      assert(performance.now() < deadline, label + ' deadline exceeded');
      passed += groups.length;
      console.log('Passed', label, seconds(performance.now() - start));
      for (const group of groups) ran.add(group);
    }
    for (const name of lane.groups) {
      if (ran.has(name)) { pending.shift(); continue; }
      if (nativeBuilds && lane.name === 'native' && name === 'tigerstyle') {
        assert(nativeBuilds.every(build => build.groups.every(group =>
          lane.groups.includes(group) && commands.get(group).needs.every(need => ran.has(need)))));
        await runQualificationPair(nativeBuilds.map(({groups, command}) => async signal => {
          if (groups.includes('native-build-and-tests')) {
            for (const group of ['tigerstyle', 'tigerstyle-integration']) {
              assert(lane.groups.includes(group));
              await run([group], commands.get(group).command, signal);
            }
          }
          await run(groups, command, signal);
          for (const group of lane.groups) {
            const test = commands.get(group);
            if (test.needs.length && test.needs.every(need => groups.includes(need)))
              await run([group], test.command, signal);
          }
        }), controller.signal);
      } else await run([name], commands.get(name).command, controller.signal);
      pending.shift();
    }
    async function checkLane() {
      await nextTurn();
      controller.signal.throwIfAborted();
      assert(performance.now() < laneDeadline, 'lane ' + lane.name + ' exceeded its ' + limit + ' s deadline');
    }
    if (buildsProduct) await stageProduct(work, product, join(lease.path, 'qualified-product'), laneDeadline);
    const last = index === lanes.length - 1;
    if (last) {
      clean(work);
      assert.equal(git(work, 'rev-parse', 'HEAD'), candidate, 'qualification checkout changed');
      lease.release();
      lease = undefined;
      if (mode === 'build') writeFileSync(stamp + '.partial', candidate, {flag: 'wx'});
    }
    await checkLane();
    if (last) await publishOutputs(stamp, checkLane);
    console.log(mode === 'build' ? 'Build-only lane' : 'Passed lane', lane.name, seconds(performance.now() - laneOrigin));
  }
  if (mode === 'build') console.log('Build-only complete for', candidate);
  else console.log(selection ? 'Selected groups passed:' : laneName ? 'Qualified lane ' + laneName + ':' : 'Qualified',
    selection?.join(', ') ?? candidate);
} catch (error) {
  console.error(error.message);
  console.error('Incomplete qualification. Remaining groups:', pending.filter(group => !ran.has(group)).join(', '));
  process.exitCode = 1;
} finally {
  try { lease?.release(); }
  finally { for (const {directory} of productOutputs) rmSync(directory, {recursive: true, force: true}); }
  console.log('Passed', passed, 'groups, skipped 0 in', seconds(performance.now() - origin));
}
