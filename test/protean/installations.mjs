// Independent downstream build witness. The controller uses Node; every
// acquisition/build/install command runs behind a native executable allowlist.
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {copyFileSync, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, symlinkSync, writeFileSync} from 'node:fs';
import {basename, dirname, join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import {admittedBudget} from '../../tools/native/qualification_budget.mjs';
import {acquireWorkspace, gitEnvironment} from '../../tools/native/qualification_workspace.mjs';
import {ProteanClient} from '../support/stdio-client.mts';

const usage = 'usage: installations.mjs [ARCHIVE_SEED_DIRECTORY [REFERENCE_EXECUTABLE]]';
if (process.argv.length === 3 && process.argv[2] === '--help') { console.log(usage); process.exit(0); }
if (process.argv.length > 4 || process.argv.slice(2).some(arg => arg.startsWith('-'))) throw new Error(usage);

const root = resolve(import.meta.dirname, '../..');
// Linux CI reserves its final minute for identity publication and cleanup.
// macOS runs the same correctness checks without a wall-time performance gate.
const budget = admittedBudget(process.env.PROTEAN_QUALIFICATION_BUDGET_SECONDS, 120_000);
const deadline = process.platform === 'linux' ? performance.now() + budget - 60_000 : null;
const zig = realpathSync(process.env.PROTEAN_ZIG_EXE ?? execFileSync('which', ['zig'], {encoding: 'utf8'}).trim());
const description = execFileSync(zig, ['env'], {encoding: 'utf8'});
const zigPath = key => JSON.parse(description.match(new RegExp(`^\\s*\\.${key} = (".*"),$`, 'm'))[1]);
const library = realpathSync(zigPath('lib_dir'));
assert.equal(execFileSync(zig, ['version'], {encoding: 'utf8'}).trim(), '0.17.1');
const cache = resolve(zigPath('global_cache_dir'));
using workspace = acquireWorkspace(join(cache, 'downstream-workspaces', 'leased'), 'Protean downstream ü');
const scratch = workspace.path;
const local = join(cache, workspace.slot ? 'downstream-local-' + workspace.slot : 'downstream-local');
const inputs = join(scratch, 'inputs');
const sandboxPath = value => process.platform === 'linux' ? value.replaceAll(scratch, '/tmp/Protean downstream ü') : value;
mkdirSync(local, {recursive: true}); mkdirSync(inputs);
// Package managers may expose the selected library through a directory link.
const libraryAlias = join(scratch, 'selected-zig-lib');
symlinkSync(library, libraryAlias, 'dir');
const env = {...gitEnvironment(), PATH: '/usr/bin:/bin', ZIG_GLOBAL_CACHE_DIR: sandboxPath(cache), ZIG_LOCAL_CACHE_DIR: sandboxPath(local), ZIG_LIB_DIR: sandboxPath(libraryAlias)};
delete env.NODE_OPTIONS; delete env.NODE_TEST_CONTEXT; delete env.TAR_OPTIONS;
let prefix;
if (process.platform === 'darwin') {
  const profile = join(scratch, 'build.sb');
  // Zig discovers the installed macOS SDK through these native system tools.
  // Denying them changes compiler bootstrap behavior inside this fixture.
  writeFileSync(profile, `(version 1)\n(allow default)\n(deny process-exec)\n(allow process-exec (literal ${JSON.stringify(zig)}) (literal ${JSON.stringify(realpathSync("/usr/bin/tar"))}) (literal "/usr/bin/unzip") (literal "/usr/bin/xcode-select") (literal "/usr/bin/xcrun") (subpath ${JSON.stringify(scratch)}) (subpath ${JSON.stringify(cache)}))\n`);
  prefix = ['/usr/bin/sandbox-exec', '-f', profile];
} else if (process.platform === 'linux') {
  prefix = ['/usr/bin/bwrap', '--unshare-user', '--die-with-parent', '--new-session', '--proc', '/proc', '--dev', '/dev', '--tmpfs', '/tmp'];
  for (const path of ['/usr/lib', '/lib', '/lib64', '/etc/ssl', '/etc/resolv.conf', '/etc/hosts', '/etc/nsswitch.conf', '/usr/bin/tar', '/usr/bin/gzip', '/usr/bin/unzip', zig, library, root])
    if (existsSync(path)) prefix.push('--ro-bind', path, path);
  // Native metadata reads Zig's license beside its executable or library.
  // Expose those regular sidecar files without mounting an executable directory.
  for (const path of new Set([join(dirname(zig), 'LICENSE'), resolve(dirname(zig), '../LICENSE'), resolve(library, '../LICENSE'), resolve(library, '../../LICENSE')]))
    if (lstatSync(path, {throwIfNoEntry: false})?.isFile()) prefix.push('--ro-bind', path, path);
  prefix.push('--bind', scratch, sandboxPath(scratch));
  if (!cache.startsWith(scratch + '/')) prefix.push('--bind', cache, cache);
  if (root.startsWith(cache + '/')) prefix.push('--ro-bind', root, root);
} else throw new Error('unsupported downstream qualification platform');

function run(executable, args, cwd = scratch, {failure = false, diagnostic, timeout = 300000} = {}) {
  timeout = deadline === null ? undefined : Math.min(timeout, Math.floor(deadline - performance.now()));
  assert(timeout === undefined || timeout > 0, 'independent installation exceeded its budget');
  const command = [...prefix, ...(process.platform === 'linux' ? ['--chdir', sandboxPath(cwd)] : []), sandboxPath(executable), ...args.map(sandboxPath)];
  const operation = `${basename(executable)} ${args[0] ?? ''}${failure ? ' negative' : ''}`;
  const started = performance.now();
  console.error(`downstream ${operation}: started`);
  const result = spawnSync(command[0], command.slice(1), {cwd, env, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, timeout});
  console.error(`downstream ${operation}: ${Math.round(performance.now() - started)} ms, status ${result.status}, signal ${result.signal}`);
  if (result.error || result.signal) {
    if (result.stdout) process.stdout.write(result.stdout);
    if (result.stderr) process.stderr.write(result.stderr);
  }
  if (executable === zig && args[0] === 'build' && result.status === 0) process.stderr.write(result.stderr);
  assert.equal(result.error, undefined, result.error?.message);
  assert.equal(result.signal, null, result.stderr);
  if (failure) {
    assert.notEqual(result.status, 0, 'negative witness unexpectedly succeeded');
    if (diagnostic) assert(result.stderr.includes(diagnostic), result.stderr);
  } else assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
}

async function verify() {
  // An absolute interpreter path also fails, not only PATH lookup.
  run(process.execPath, ['--version'], scratch, {failure: true});
  if (existsSync('/usr/bin/python3')) run('/usr/bin/python3', ['--version'], scratch, {failure: true});
  const started = performance.now();
  const git = (...args) => execFileSync('git', args, {cwd: root, env: gitEnvironment()});
  const requested = process.env.PROTEAN_QUALIFICATION_COMMIT;
  if (requested !== undefined) assert.match(requested, /^[a-f0-9]{40}$/);
  const commit = git('rev-parse', '--verify', (requested ?? 'HEAD') + '^{commit}').toString().trim();
  if (requested !== undefined) assert.equal(commit, requested);
  const objects = join(scratch, 'objects.git');
  git('clone', '--template=', '--quiet', '--bare', '--shared', '--no-tags', '--', root, objects);
  mkdirSync(join(objects, 'info'), {recursive: true});
  writeFileSync(join(objects, 'info/attributes'), '* -export-ignore -export-subst -text -eol -filter -ident\n');
  const archive = join(scratch, 'candidate.tar');
  git('--git-dir', objects, '-c', 'tar.umask=0002', 'archive', '--format=tar', '--prefix=source/', '--output=' + archive, commit);

  const consumer = scratch;
  for (const file of ['build.zig', 'entry.zig', 'ordinary.zig', 'ordinary_types.zig', 'package_surface.zig', 'build.zig.zon']) {
    let bytes = git('--git-dir', objects, 'cat-file', 'blob', commit + ':test/consumers/adaptive/' + file);
    if (file === 'build.zig.zon') {
      const template = bytes.toString('utf8');
      const empty = template.replace('.protean = .{ .path = "../../.." }', '');
      assert.notEqual(empty, template, 'expected the independent consumer template dependency');
      bytes = empty;
    }
    writeFileSync(join(consumer, file), bytes);
  }
  const archiveUrl = pathToFileURL(sandboxPath(archive)).href;
  run(zig, ['fetch', '--save=protean', archiveUrl], consumer);
  const manifestText = readFileSync(join(consumer, 'build.zig.zon'), 'utf8');
  assert(manifestText.includes('.url = ' + JSON.stringify(archiveUrl)), 'consumer lost its source archive');
  const packageHash = manifestText.match(/\.hash = "(protean-9\.3\.0-[A-Za-z0-9_-]+)"/)?.[1];
  assert(packageHash, 'consumer did not save its Protean package hash');
  const fetched = join('zig-pkg', packageHash);
  const source = join(consumer, fetched);
  const packageAlias = 'package-source';
  symlinkSync(fetched, join(consumer, packageAlias), 'dir');
  assert.equal(realpathSync(join(consumer, packageAlias)), realpathSync(source));
  assert(existsSync(join(source, 'build.zig')));
  const zigSources = git('--git-dir', objects, 'cat-file', 'blob', commit + ':repo_zig_paths.txt');
  for (const path of [...zigSources.toString('utf8').trimEnd().split('\n'), 'ty.toml',
    'tools/check-python-types.sh', 'tools/check_zig_paths.sh', 'tools/check_turn_writers.sh',
    'tools/check_cut_causes.sh', 'tools/check_kosmos_calls.sh'])
    assert(lstatSync(join(source, path)).isFile(), `missing package input: ${path}`);
  // Resolve the native qualifier's full module graph from the published bytes.
  // Loading its fixture helpers performs no provider or native execution.
  await import(pathToFileURL(join(source, 'test/protean/adaptive_native_peer.mjs')).href);
  for (const retired of ['runtime/model.mjs', 'runtime/mobility', 'examples/native-minimal', 'examples/repository-agent', 'tools/agent4/setup.mjs',
    'src/react.zig', 'src/conversation.zig', 'src/decision.zig', 'src/observation.zig',
    'src/scopes.zig', 'src/sets.zig', 'src/approval.zig', 'src/deliberation.zig',
    'src/clarification.zig', 'src/value_equality.zig', 'src/authoring_imports.zig'])
    assert(!existsSync(join(source, retired)), `retired package member: ${retired}`);
  const sourceLock = join(source, 'conformance/protean/dependencies.lock.json');
  const nativeLock = join(source, 'conformance/protean/native-dependencies.lock.json');
  const lock = JSON.parse(readFileSync(sourceLock)), sqlite = JSON.parse(readFileSync(nativeLock)).sqlite;
  const seed = resolve(process.argv[2] ?? join(root, '.protean-native/inputs'));
  for (const name of [`horos-${lock.boundary.commit}.tar.gz`, `kosmos-${lock.world.commit}.tar.gz`, `${sqlite.archive.root}.zip`])
    if (existsSync(join(seed, name))) copyFileSync(join(seed, name), join(inputs, name));
  run(zig, ['run', join(source, 'tools/native/dependencies.zig'), '--', 'setup', sourceLock, nativeLock, inputs, zig]);
  const prefixDir = join(scratch, 'installed');
  const jobs = process.platform === 'darwin' && process.env.PROTEAN_QUALIFICATION_COMMIT ? ['-j4'] : [];
  const buildArgs = ['build', '--fork', packageAlias, ...jobs, '-Doptimize=safe', `-Dsqlite-source=${join(inputs, 'sqlite')}`, '--prefix', prefixDir, '--prefix-exe-dir', 'executables', '--summary', 'all'];
  run(zig, buildArgs, consumer, {timeout: budget - 120_000});
  const assets = choice => {
    const dest = join(scratch, choice);
    const args = buildArgs.map(arg => arg === prefixDir ? dest : arg);
    const rejected = choice.startsWith('bad_');
    run(zig, [...args, 'assets', `-Dchoice=${choice}`], consumer,
      rejected ? {failure: true, diagnostic: 'UnsupportedCompilationOption'} : {});
    return ['program.bpi3', 'application.json'].map(file => {
      const path = join(dest, file);
      if (rejected) return assert(!existsSync(path), path);
      return readFileSync(path);
    });
  };
  assert.deepEqual(assets('omitted'), assets('defaults'));
  const [program, application] = assets('ordinary');
  assert(program.length > 0);
  assert.equal(JSON.parse(application).application_id, 'ordinary');
  assets('bad_contract');
  assets('bad_objective');
  for (const path of [join(consumer, 'zig-pkg', lock.boundary.package.zigHash, 'src/root.zig'),
    join(consumer, 'zig-pkg', lock.world.package.zigHash, 'build.zig')]) {
    const original = readFileSync(path);
    try {
      writeFileSync(path, Buffer.concat([original, Buffer.from('\n')]));
      run(zig, buildArgs, consumer, {failure: true, diagnostic: 'IdentityMismatch'});
    } finally { writeFileSync(path, original); }
  }
  const originalLock = readFileSync(sourceLock);
  try {
    const changed = structuredClone(lock);
    changed.boundary.package.zigHash = lock.boundary.package.zigHash.replace(/.$/, c => c === 'A' ? 'E' : 'A');
    writeFileSync(sourceLock, JSON.stringify(changed));
    run(zig, buildArgs, consumer, {failure: true, diagnostic: 'IdentityMismatch'});
  } finally { writeFileSync(sourceLock, originalLock); }
  const sourceManifest = join(source, 'build.zig.zon');
  const originalManifest = readFileSync(sourceManifest);
  try {
    const pinned = lock.boundary.package.zigHash;
    const repinned = originalManifest.toString('utf8').replace(JSON.stringify(pinned), JSON.stringify(pinned.replace(/.$/, c => c === 'A' ? 'E' : 'A')));
    assert.notEqual(repinned, originalManifest.toString('utf8'), 'expected the published Horos pin');
    writeFileSync(sourceManifest, repinned);
    run(zig, buildArgs, consumer, {failure: true, diagnostic: 'KosmosHorosPinMismatch'});
  } finally { writeFileSync(sourceManifest, originalManifest); }
  const executable = join(prefixDir, 'executables/protean');
  const manifest = JSON.parse(run(executable, ['describe-build']));
  assert.equal(manifest.application_id, 'adaptive-agent');
  assert.equal(manifest.artifact_zig_backend, 'stage2_llvm');
  const cCompiler = manifest.dependencies.sqlite.compiler;
  assert.equal(cCompiler.family, 'clang');
  assert.equal(cCompiler.zig_executable_sha256, manifest.compiler.executable_sha256);
  for (const field of ['sqlite_object_sha256', 'posix_shim_object_sha256']) {
    assert.match(cCompiler[field], /^[0-9a-f]{64}$/);
  }
  assert.equal(manifest.dependencies.world, lock.world.commit);
  assert.equal(manifest.dependencies.boundary, lock.boundary.commit);
  const identity = Object.fromEntries(['program_sha256', 'application_assets_sha256', 'dependencies', 'compiler', 'target', 'artifact_zig_backend'].map(key => [key, manifest[key]]));
  const reference = process.argv[3];
  if (reference) {
    const expected = JSON.parse(execFileSync(resolve(reference), ['describe-build'], {encoding: 'utf8'}));
    for (const key of Object.keys(identity)) assert.deepEqual(identity[key], expected[key], key);
  }
  const launch = join(scratch, 'installed-launch');
  const quote = value => `'${value.replaceAll("'", "'\\''")}'`;
  const command = [...prefix, ...(process.platform === 'linux' ? ['--chdir', sandboxPath(scratch)] : []), sandboxPath(executable)];
  writeFileSync(launch, `#!/bin/sh\nexec ${command.map(quote).join(' ')} "$@"\n`, {mode: 0o700});
  const client = new ProteanClient(launch, ['--offline', '--state-dir', sandboxPath(join(scratch, 'state'))], {cwd: scratch, env});
  const executionDeadline = Math.min(performance.now() + 30_000, deadline ?? Infinity);
  const request = (method, params) => {
    const remaining = Math.floor(executionDeadline - performance.now());
    assert(remaining > 0, 'installed execution exceeded its bounded witness budget');
    return client.call(method, params, remaining);
  };
  const executionStarted = performance.now();
  let installedExecution;
  try {
    const initialized = await request('initialize', {protocol_versions: ['agent-host/2.2'], client_info: {name: 'installed-witness', version: '1'}});
    assert.equal(initialized.protocol_version, 'agent-host/2.2');
    const description = await request('describe');
    const task = await request('task.submit', {client_operation_id: 'installed-start', application_id: 'adaptive-agent', profile_id: description.profile.id,
      input: {schema_id: 'adaptive-agent.input.v2', value: {task: 'Exercise the independently installed application.'}}});
    let current;
    do {
      current = await request('task.status', {task_id: task.task_id});
      assert.equal(current.blocker, null);
      assert.equal(current.result_available, false);
      if (BigInt(current.revision) > BigInt(task.revision)) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    } while (true);
    await request('task.cancel', {client_operation_id: 'installed-cancel', task_id: task.task_id});
    let cancelled;
    do {
      cancelled = await request('task.result', {task_id: task.task_id});
      if (cancelled.ready && cancelled.associated_work_disposed) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    } while (true);
    assert.equal(cancelled.status, 'cancelled');
    assert.equal(cancelled.outcome.cleanup_complete, true);
    assert.deepEqual(await client.close(), {code: 0, signal: null});
    installedExecution = {admission_revision: task.revision, execution_revision: current.revision, cancellation_revision: cancelled.revision, elapsed_ms: performance.now() - executionStarted};
    console.error(`downstream installed execution: ${Math.round(installedExecution.elapsed_ms)} ms`);
  } finally { await client.close(); }
  if (process.env.PROTEAN_DOWNSTREAM_IDENTITY) writeFileSync(process.env.PROTEAN_DOWNSTREAM_IDENTITY, JSON.stringify(identity));
  console.log(JSON.stringify({downstream: 'public addNativeSystem', node_free_acquisition_build_install: true, commit, package: packageHash, target: manifest.target, program: manifest.program_sha256, identity, installed_execution: installedExecution, elapsed_seconds: (performance.now() - started) / 1000}));
}

await verify();
