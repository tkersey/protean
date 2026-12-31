// Exercise the authored adaptive loop through the copied native product.
import assert from 'node:assert/strict';
import {spawnSync, execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {join} from 'node:path';
import {deployment} from './native_deployment.mjs';
import {readFileSync, writeFileSync, mkdirSync, existsSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {DatabaseSync} from 'node:sqlite';
import {ProteanClient} from '../support/stdio-client.mts';
import {verifyAdaptiveNative} from './adaptive_native_peer.mjs';

const image = readFileSync(process.argv[4]), application = JSON.parse(readFileSync(process.argv[3], 'utf8'));
assert.equal(image.subarray(0, 8).toString(), 'ABL_BPI3');
assert.equal(createHash('sha256').update(image).digest('hex'), application.program_sha256);

const app = deployment(process.argv[2], 'protean');
const group = process.argv[5] ?? 'all';
assert(['all', 'controls', 'workspace', 'smoke'].includes(group));
let passed = false;
try {
  const invoke = (...args) => {
    const timeout = 30_000;
    const result = spawnSync(app.command, args, {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}, encoding: 'utf8', timeout, maxBuffer: 4 * 1024 * 1024});
    assert.equal(result.status, 0, `${args[0]}: ${result.error ?? result.stderr}\n${result.stdout}`);
    return JSON.parse(result.stdout);
  };
  const manifest = invoke('describe-build');
  const expectedBackend = process.argv[6];
  if (expectedBackend) {
    assert.equal(manifest.artifact_zig_backend, expectedBackend);
    const compiler = manifest.dependencies.sqlite.compiler;
    assert.equal(compiler.family, 'clang');
    assert.equal(compiler.zig_executable_sha256, manifest.compiler.executable_sha256);
    for (const field of ['sqlite_object_sha256', 'posix_shim_object_sha256'])
      assert.match(compiler[field], /^[0-9a-f]{64}$/);
  }
  if (group === 'smoke' || group === 'all') {
    const home = join(app.data, 'host home'), snapshot = join(app.data, 'source snapshot');
    mkdirSync(home); mkdirSync(snapshot);
    writeFileSync(join(snapshot, 'entry.zig'), 'pub fn main() void {}\n');
    const config = JSON.parse(readFileSync(new URL('../../examples/adaptive/adaptive.chatgpt.example.json', import.meta.url)));
    config.adaptive.snapshot_root = snapshot;
    config.adaptive.skills = [];
    const configPath = join(app.data, 'plan.json'), absent = join(app.data, 'absent');
    writeFileSync(configPath, JSON.stringify(config));
    const probe = (...args) => {
      const result = spawnSync(app.command, args, {
        cwd: app.data, env: {PATH: '/nonexistent', HOME: home}, encoding: 'utf8', timeout: 30_000,
      });
      assert.ifError(result.error);
      assert.equal(result.signal, null, result.stderr);
      return result;
    };
    for (const args of [[], ['--chatgpt-account', 'personal', '--siwc-bin', absent], ['--siwc-auth-dir', absent]]) {
      const result = probe('validate', '--config', configPath, ...args);
      assert.equal(result.status, 0, JSON.stringify({stderr: result.stderr, stdout: result.stdout}));
    }
    assert(!existsSync(join(home, '.config')), 'validation does not create a default store');
    assert(!existsSync(absent), 'validation does not create a selected store');
    const key = join(home, 'api-key'), leakedConfig = join(app.data, 'leaked-key.json');
    writeFileSync(key, 'synthetic-validation-secret\n', {mode: 0o600});
    const leaked = structuredClone(config);
    leaked.adaptive.workspace = 'synthetic-validation-secret';
    writeFileSync(leakedConfig, JSON.stringify(leaked));
    const leak = probe('validate', '--config', leakedConfig, '--credential-file', key);
    assert.notEqual(leak.status, 0);
    assert.match(leak.stderr, /UnsafeCredentialFile/);
    assert(!`${leak.stdout}${leak.stderr}`.includes('synthetic-validation-secret'));
    const base = ['run', '--config', absent, '--state-dir', join(app.data, 'source admission'), '--task', 'fixture', '--authorize-inference'];
    const conflict = probe(...base, '--credential-file', absent, '--chatgpt-account', 'personal', '--siwc-bin', absent);
    assert.notEqual(conflict.status, 0);
    assert.match(conflict.stderr, /mutually exclusive/);
    const missing = probe(...base);
    assert.notEqual(missing.status, 0);
    assert.match(missing.stderr, /select --credential-file/);
    const override = probe(...base, '--siwc-bin', absent);
    assert.notEqual(override.status, 0);
    assert.match(override.stderr, /requires --chatgpt-account/);
    for (const selector of [['--chatgpt-account', 'personal'], ['--credential-file', absent]]) {
      const result = probe(...base, '--offline', ...selector);
      assert.notEqual(result.status, 0);
      assert.equal(result.stdout, '');
    }
    const protectedRoot = join(home, '.config', 'siwc');
    mkdirSync(protectedRoot, {recursive: true});
    const protectedConfig = join(protectedRoot, 'input.json');
    writeFileSync(protectedConfig, JSON.stringify(config));
    const rejected = probe('validate', '--config', protectedConfig);
    assert.notEqual(rejected.status, 0);
    assert.match(rejected.stderr, /protected authentication directory/);
    const promotions = join(app.data, 'promotions'), unopened = join(app.data, 'unopened state');
    for (const state of [unopened, join(unopened, 'state'), unopened + '/.']) {
      const promote = probe('promote', 'export', promotions, '--offline', '--state-dir', state);
      assert.equal(promote.status, 74, JSON.stringify({
        signal: promote.signal, stderr: promote.stderr, stdout: promote.stdout,
      }));
      assert.equal(promote.stdout, '');
      assert.match(promote.stderr, /--state-dir names no namespace/);
      assert(!existsSync(unopened), 'promote export does not create a state directory');
      assert(!existsSync(promotions), 'promote export does not create its destination');
    }
  }
  assert.equal(manifest.format, 'agent-native-build/v2');
  assert.equal(manifest.application_id, 'adaptive-agent');
  assert.equal(manifest.protocol, 'agent-host/2.2');
  assert.equal(manifest.client_mapping, 'agent-client-values/1.1');
  assert.equal(application.client_mapping, 'agent-client-values/1.1');
  if (group !== 'workspace') {
    const retiredState = join(app.data, 'retired client');
    const retired = new ProteanClient(app.command, ['--offline', '--state-dir', retiredState], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
    try {
      await assert.rejects(retired.initialize(['agent-host/2.0']), error => {
        assert.equal(error.data?.kind, 'ProtocolState');
        assert.deepEqual(error.data.supported_versions, ['agent-host/2.2']);
        return true;
      });
    } finally { await retired.close(); }
    // A rejection fixture, not a historical task or migration witness. Exercise
    // the executable's namespace-open error path before any task is admitted.
    const retiredDb = new DatabaseSync(join(retiredState, 'state.sqlite'));
    try { retiredDb.exec('PRAGMA ignore_check_constraints=ON; UPDATE meta SET format=11;'); }
    finally { retiredDb.close(); }
    const unsupported = spawnSync(app.command, ['status', '--offline', '--state-dir', retiredState], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}, encoding: 'utf8', timeout: 30_000});
    assert.equal(unsupported.status, 74, unsupported.error ?? unsupported.stderr);
    assert.equal(unsupported.stdout, '');
    assert.equal(unsupported.stderr, 'protean: unsupported state format; use a fresh state directory for this release\n');
  }

  const expectedRealization = process.argv[7] ?? 'core';
  assert.equal(manifest.kosmos_realization, expectedRealization);
  const launchRealization = selected => spawnSync(app.command, ['serve', '--transport', 'stdio', '--offline',
    '--kosmos-realization', selected], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}, input: '',
    encoding: 'utf8', timeout: 30_000});
  for (const selected of ['core', 'direct']) {
    const accepted = launchRealization(selected);
    assert.equal(accepted.status, 0, `${selected}: ${accepted.error ?? accepted.stderr}`);
  }
  for (const [selection, expected] of [[[], expectedRealization], ...['core', 'direct'].map(selected =>
    [['--kosmos-realization', selected], selected])]) {
    const launched = new ProteanClient(app.command, ['--offline', '--state-dir', join(app.data, 'realization state'),
      ...selection], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
    try { assert.equal((await launched.initialize()).kosmos_realization, expected, selection.join(' ')); }
    finally { await launched.close(); }
  }
  const discovery = new ProteanClient(app.command, ['--offline', '--kosmos-realization', 'direct'],
    {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
  try { assert.equal((await discovery.initialize()).kosmos_realization, null); }
  finally { await discovery.close(); }
  const lockstep = launchRealization('lockstep');
  assert.equal(lockstep.status, 64);
  assert.equal(lockstep.stderr, 'protean: UnsupportedRealization\n');
  assert.equal(manifest.compiler.version, '0.17.1');
  assert.equal(manifest.artifact_sha256, createHash('sha256').update(readFileSync(app.executable)).digest('hex'));
  assert.equal(manifest.program_sha256, application.program_sha256);
  assert.equal(manifest.application_assets_sha256, createHash('sha256').update(readFileSync(process.argv[3])).digest('hex'));
  assert.equal(manifest.dependencies.sqlite.version, '3.53.4');
  assert.deepEqual(manifest.licenses.map(item => item.component).sort(), ['Protean', 'Kosmos', 'Horos', 'Zig standard library', 'SQLite', ...(manifest.target.includes('linux') ? ['musl libc'] : [])].sort());
  assert(manifest.licenses.some(item => item.component === 'SQLite' && item.text.includes('disclaims copyright')));
  assert(!JSON.stringify(manifest).includes(process.cwd()));
  const demo = async () => {
    const {stdout} = await promisify(execFile)(app.command, ['demo', '--offline', '--state-dir', join(app.data, 'adaptive state')],
      {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}, encoding: 'utf8', maxBuffer: 4 * 1024 * 1024});
    const result = JSON.parse(stdout);
    assert.equal(result.mode, 'offline-demo');
    assert.equal(result.output.result.tag, 'report');
    assert.equal(result.output.model_calls, '14');
    assert.equal(result.output.work_calls, '5');
    assert.equal(result.output.control.selection.profile_id, 'analysis');
    assert.equal(result.output.control.selection.effective_effort, 'medium');
    assert.equal(result.output.control.selection.control_revision, '8');
    assert.equal(result.output.control.skills.length, 0);
    assert.equal(result.output.receipts.length, 8);
    assert.equal(result.output.evidence.length, 1);
    assert.equal(result.output.evidence[0].tag, 'source');
    assert.equal(result.output.evidence[0].value.path, 'src/main.zig');
    assert.deepEqual(result.output.receipts.map(item => item.next_revision), ['1', '2', '3', '4', '5', '6', '7', '8']);
    assert.equal(result.output.receipts[3].context_epoch, result.output.receipts[2].context_epoch, 'resident deactivation retains the epoch');
    assert.equal(BigInt(result.output.receipts[4].context_epoch), BigInt(result.output.receipts[3].context_epoch) + 1n, 'physical unload creates a new projection');
    assert.equal(BigInt(result.output.control.eviction_generation), 2n);
    console.log(JSON.stringify({adaptive: 'authored control scenario', model_calls: result.output.model_calls, controls: result.output.receipts.length, live_provider: false}));
  };
  // Independent state directories let the selected provider fixtures and demo
  // progress together. Await every cleanup before closing deployment.
  const outcomes = await Promise.allSettled([
    ...(['all', 'controls'].includes(group) ? [demo()] : []),
    ...(group === 'smoke' ? [] : [verifyAdaptiveNative({app, applicationPath: process.argv[3], group})]),
  ]);
  const failures = outcomes.filter(value => value.status === 'rejected').map(value => value.reason);
  if (failures.length) throw new AggregateError(failures, 'native adaptive qualification failed');
  passed = true;
} finally {
  await app.close(passed);
}
