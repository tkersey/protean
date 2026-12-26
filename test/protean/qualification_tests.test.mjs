import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test, {after} from 'node:test';

const directory = mkdtempSync(join(tmpdir(), 'protean-qualification-tests-'));
after(() => rmSync(directory, {recursive: true, force: true}));
mkdirSync(join(directory, 'test/protean'), {recursive: true});
const source = join(directory, 'test/protean/native_owner_tests.zig'), binary = join(directory, 'fixture');
const runner = join(import.meta.dirname, '../../tools/native/qualification_tests.mjs');
writeFileSync(source, `
const std = @import("std");
test "first" {
    std.debug.print("visited first\\n", .{});
    const mode = std.testing.environ.getPosix("PROTEAN_QUALIFICATION_TEST_MODE") orelse "";
    if (std.mem.eql(u8, mode, "close-input")) std.Io.File.stdin().close(std.testing.io);
}
test "second" {
    std.debug.print("visited second\\n", .{});
    if (std.testing.environ.getPosix("PROTEAN_REQUIRE_EXPLICIT_ROOTS") != null)
        return error.DefaultSelection;
}
test "third" {
    std.debug.print("visited third\\n", .{});
    const mode = std.testing.environ.getPosix("PROTEAN_QUALIFICATION_TEST_MODE") orelse "";
    if (std.mem.eql(u8, mode, "fail")) return error.IntentionalFailure;
    if (std.mem.eql(u8, mode, "skip")) return error.SkipZigTest;
    if (std.mem.eql(u8, mode, "log")) std.log.err("intentional logged error", .{});
    if (std.mem.eql(u8, mode, "leak")) _ = try std.testing.allocator.alloc(u8, 1);
    if (std.mem.eql(u8, mode, "exit")) std.process.exit(7);
}
`);
let binaryReady = false;
const groups = [['first'], ['second'], ['third']];
function run(selection = groups, mode = '', selectedGroups, independent, ownerLane, shard, progress) {
  if (!binaryReady) {
    execFileSync(process.env.PROTEAN_ZIG_EXE ?? 'zig', ['test', source, '-Osafe', '--test-no-exec', `-femit-bin=${binary}`], {timeout: 300_000});
    binaryReady = true;
  }
  const args = [runner, binary, selection === '--native-units' ? selection : JSON.stringify(selection)];
  if (selectedGroups !== undefined) args.push(JSON.stringify(selectedGroups));
  if (independent || ownerLane) {
    if (selectedGroups === undefined) args.push('all');
    args.push(JSON.stringify(independent ?? []));
    if (ownerLane) args.push(ownerLane);
  }
  if (shard !== undefined) args.push(shard);
  const result = spawnSync(process.execPath, args, {
    cwd: directory, encoding: 'utf8', timeout: 10_000,
    env: {...process.env, PROTEAN_QUALIFICATION_TEST_MODE: mode, PROTEAN_QUALIFICATION_PROGRESS: progress},
  });
  assert.ifError(result.error);
  assert.equal(result.signal, null);
  return result;
}

test('qualification executes every real Zig test exactly once across independent processes', () => {
  const result = run();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /^3\/3 tests passed across 3 independent groups\./);
  for (const name of ['first', 'second', 'third']) assert.equal(result.stderr.split(`visited ${name}\n`).length - 1, 1);
});

test('native unit progress identifies the interrupted test without marking it finished', () => {
  const progress = join(directory, 'progress');
  const result = run('--native-units', 'exit', undefined, undefined, undefined, undefined, progress);
  assert.notEqual(result.status, 0);
  const events = readFileSync(progress, 'utf8').trim().split('\n');
  assert.equal(events.length, 5);
  assert.match(events[0], /^Running Zig test native_owner_tests.test.first$/);
  assert.match(events[1], /^Finished Zig test native_owner_tests.test.first: \d+ ms, flags=0$/);
  assert.match(events[3], /^Finished Zig test native_owner_tests.test.second:/);
  assert.equal(events[4], 'Running Zig test native_owner_tests.test.third');
  for (const mode of ['fail', 'skip', 'log', 'leak']) assert.notEqual(run('--native-units', mode).status, 0);
});

test('only macOS durability cases may skip in Linux native units', () => {
  const unitSource = join(directory, 'namespace.zig'), units = join(directory, 'units');
  writeFileSync(unitSource, `
const std = @import("std");
test "a known full-sync device with two refusals stops before the ready write" {
    if (std.testing.environ.getPosix("LOG_ERROR") != null) std.log.err("logged", .{});
    return error.SkipZigTest;
}
test "namespace excludes a second owner and recovers the SQLite commit to seal gap" {
    if (std.testing.environ.getPosix("SKIP_RECOVERY") != null) return error.SkipZigTest;
}
`);
  execFileSync(process.env.PROTEAN_ZIG_EXE ?? 'zig',
    ['test', unitSource, '-Osafe', '--test-no-exec', `-femit-bin=${units}`], {timeout: 300_000});
  function check(platform, env) {
    const host = `Object.defineProperty(process, 'platform', {value: '${platform}'})`;
    const result = spawnSync(process.execPath, ['--import', 'data:text/javascript,' + encodeURIComponent(host),
      runner, units, '--native-units'], {encoding: 'utf8', timeout: 10_000,
      env: {...process.env, PROTEAN_QUALIFICATION_PROGRESS: undefined,
        LOG_ERROR: undefined, SKIP_RECOVERY: undefined, ...env}});
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    return result;
  }
  const linux = check('linux');
  assert.equal(linux.status, 0, linux.stderr);
  assert.match(linux.stdout, /Native unit tests skipped: 1\./);
  const recovery = check('linux', {SKIP_RECOVERY: '1'});
  assert.notEqual(recovery.status, 0);
  assert.match(recovery.stderr, /Failed Zig test namespace\.test\.namespace excludes a second owner/);
  assert.notEqual(check('linux', {LOG_ERROR: '1'}).status, 0);
  assert.notEqual(check('darwin').status, 0);
});

test('isolated cases execute once beside their siblings and respect group selection', () => {
  for (const selection of [undefined, [0]]) {
    const result = run([['first', 'second'], ['third']], '', selection, ['second', 'third']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, selection ? /^2\/2 tests passed across 2 independent groups/ :
      /^3\/3 tests passed across 3 independent groups/);
    for (const name of ['first', 'second', 'third'])
      assert.equal(result.stderr.split(`visited ${name}\n`).length - 1, selection && name === 'third' ? 0 : 1);
  }
});

function configureOwner({laws = [], concurrency = []} = {}) {
  mkdirSync(join(directory, 'tools/native'), {recursive: true});
  writeFileSync(join(directory, 'tools/native/qualification_groups.json'),
    JSON.stringify({owner: groups, fixed_core: [], laws, concurrency}));
}

test('Linux fixed-core assignments restrict ordinary and isolated clients, including the first', () => {
  configureOwner();
  for (const independent of [[], ['second']]) {
    writeFileSync(join(directory, 'tools/native/qualification_groups.json'),
      JSON.stringify({owner: groups, fixed_core: [1], laws: [], concurrency: []}));
    for (const shard of [undefined, independent.length ? '1/3' : '2/3']) {
      const rejected = run(groups, '', undefined, independent, 'owner-tasks', shard);
      assert.notEqual(rejected.status, 0);
      assert.match(rejected.stderr, /Failed Zig test native_owner_tests.test.second/);
    }
    configureOwner();
    const allowed = run(groups, '', undefined, independent, 'owner-tasks');
    assert.equal(allowed.status, 0, allowed.stderr);
  }
});

test('Linux owner qualification executes precisely its uncovered names', () => {
  configureOwner({laws: [['third']], concurrency: [0]});
  const owner = run(groups, '', undefined, ['second'], 'owner-tasks');
  assert.equal(owner.status, 0, owner.stderr);
  assert.match(owner.stdout, /1\/1 tests passed across 1 independent groups \(3 tests in complete inventory\)/);
  assert.deepEqual(owner.stderr.match(/visited \w+/g), ['visited second']);
  const partial = run(groups, '', [1], [], 'owner-tasks');
  assert.notEqual(partial.status, 0);
  assert.match(partial.stderr, /requires its full assignment/);
  for (const lane of ['concurrency', 'laws']) {
    const unexpected = run(groups, '', undefined, [], lane);
    assert.notEqual(unexpected.status, 0);
    assert.match(unexpected.stderr, /compiled owner inventory/);
    assert(!unexpected.stderr.includes('visited '));
  }
});

test('qualification rejects omissions overlaps and empty groups before execution', () => {
  for (const selection of [[['first'], ['second']], [['first', 'second'], ['second', 'third']], [...groups, ['absent']]]) {
    const result = run(selection);
    assert.notEqual(result.status, 0);
    assert(!result.stderr.includes('visited '));
  }
});

test('Linux suite shards partition the validated assignment and propagate test failures', () => {
  configureOwner();
  const execute = (shard, mode = '') => run([['first', 'second'], ['third']], mode,
    undefined, ['second'], 'owner-tasks', shard);
  const shards = ['1/2', '2/2'].map(shard => execute(shard));
  for (const result of shards) assert.equal(result.status, 0, result.stderr);
  const visits = shards.map(result => result.stderr).join('');
  for (const name of ['first', 'second', 'third']) assert.equal(visits.split(`visited ${name}\n`).length - 1, 1);
  const third = shards.findIndex(result => result.stderr.includes('visited third\n'));
  assert.notEqual(execute((third + 1) + '/2', 'fail').status, 0);
  for (const shard of ['', '0/2', '02/2', '3/2', '1/4', '1/2x']) {
    const result = execute(shard);
    assert.notEqual(result.status, 0, shard);
    assert(!result.stderr.includes('visited '));
  }
  const partial = run(groups, '', [0], [], 'owner-tasks', '1/2');
  assert.notEqual(partial.status, 0);
  assert(!partial.stderr.includes('visited '));
  const missing = run([['first'], ['second']], '', undefined, [], 'owner-tasks', '1/2');
  assert.notEqual(missing.status, 0);
  assert(!missing.stderr.includes('visited '));
});

test('owner and workspace shards distribute isolated matrices before regular tests', () => {
  writeFileSync(join(directory, 'test/protean/workspace_programs.zig'), 'const fixture = @import("native_owner_tests.zig");\n');
  configureOwner();
  for (const lane of ['owner-tasks', 'workspace-general']) {
    const mixed = run([['first', 'second', 'third']], '', undefined, ['first', 'third'], lane, '1/2');
    assert.equal(mixed.status, 0, mixed.stderr);
    assert.match(mixed.stdout, /^2\/2 tests passed across 2 independent groups/m);
    assert.deepEqual(mixed.stderr.match(/visited \w+/g).sort(), ['visited first', 'visited second']);
    for (const [index, expected] of ['second', 'third', 'first'].entries()) {
      const result = run(groups, '', undefined, ['second', 'third'], lane, (index + 1) + '/3');
      assert.equal(result.status, 0, result.stderr);
      assert.deepEqual(result.stderr.match(/visited \w+/g), ['visited ' + expected]);
    }
  }
});

test('separate group selections retain complete inventory and execute every selected test once', () => {
  const results = [[0, 2], [1]].map(selection => run(groups, '', selection));
  for (const result of results) {
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /3 tests in complete inventory/);
  }
  const visits = results.map(result => result.stderr).join('');
  for (const name of ['first', 'second', 'third']) assert.equal(visits.split(`visited ${name}\n`).length - 1, 1);
  assert(!results[0].stderr.includes('visited second'));
  assert.match(results[0].stdout, /^2\/2 tests passed across 2 independent groups/);
  assert.match(results[1].stdout, /^1\/1 tests passed across 1 independent groups/);
});

test('selected groups reject invalid selection and defects in the complete partition', () => {
  for (const selection of [[], [0, 0], [3], [-1], [0.5], ['0'], null, {}]) {
    const result = run(groups, '', selection);
    assert.notEqual(result.status, 0);
    assert(!result.stderr.includes('visited '));
  }
  for (const partition of [[['first'], ['second']], [['first'], ['second', 'third'], ['third']], [...groups, ['absent']]]) {
    const result = run(partition, '', [0]);
    assert.notEqual(result.status, 0);
    assert(!result.stderr.includes('visited '));
  }
  for (const mode of ['fail', 'skip', 'log', 'leak', 'exit']) {
    const result = run(groups, mode, [2]);
    assert.notEqual(result.status, 0, mode);
    assert.match(result.stderr, /incomplete Zig test qualification/, mode);
  }
});

test('failed skipped logged leaked and interrupted Zig tests cannot pass qualification', () => {
  for (const mode of ['fail', 'skip', 'log', 'leak', 'exit']) {
    const result = run(groups, mode);
    assert.notEqual(result.status, 0, mode);
    assert.match(result.stderr, /incomplete Zig test qualification/, mode);
  }
});

test('a closed test input pipe fails through awaited process cleanup', () => {
  const result = run([['first', 'second'], ['third']], 'close-input');
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /incomplete Zig test qualification/);
  assert(!result.stderr.includes("Unhandled 'error' event"));
});
