import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {appendFileSync, readFileSync} from 'node:fs';
import {declaredTests, linuxOwnerSelection, partition} from './qualification_inventory.mjs';

const [executable, encodedGroups, encodedSelection, encodedIndependent, lane, shard] = process.argv.slice(2);
const progress = process.env.PROTEAN_QUALIFICATION_PROGRESS;
function report(line) {
  process.stderr.write(line);
  if (progress) appendFileSync(progress, line);
}
const macOnlyUnits = new Set([
  'namespace.test.the ready write and creation unlink follow the seal entry and ready syncs',
  'namespace.test.a known full-sync device with two refusals stops before the ready write',
  'namespace.test.a degraded namespace drains a refused SQLite sync before writing the seal',
  'namespace.test.a refused full sync fails the WAL commit before its seal can lead its head',
  'namespace.test.directory refusal drains on the same device through the namespace lock',
]);
const nativeUnits = encodedGroups === '--native-units';
if (nativeUnits) assert.equal(process.argv.length, 4, 'native units run the full executable');
const groups = nativeUnits ? [['.test']] : JSON.parse(encodedGroups);
assert(groups.length > 0 && groups.every(group => group.length > 0 && group.every(filter => typeof filter === 'string' && filter.length > 0)));
const independent = JSON.parse(encodedIndependent ?? '[]');
assert(Array.isArray(independent) && independent.every(filter => typeof filter === 'string' && filter.length > 0));
const selectAll = encodedSelection === undefined || encodedSelection === 'all';
if (lane) assert(selectAll, 'Linux qualification lane requires its full assignment');
if (shard !== undefined) assert(['owner-tasks', 'workspace-general'].includes(lane),
  'only the Linux owner and workspace suites accept a shard');
const selectedGroups = selectAll ? groups.map((_, index) => index) : JSON.parse(encodedSelection);
assert(Array.isArray(selectedGroups) && selectedGroups.length > 0);
assert(selectedGroups.every(index => Number.isInteger(index) && index >= 0 && index < groups.length));
assert.equal(new Set(selectedGroups).size, selectedGroups.length, 'duplicate selected group');

async function* frames(stream) {
  let pending = Buffer.alloc(0);
  for await (const chunk of stream) {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 8) {
      const size = pending.readUInt32LE(4);
      if (pending.length < 8 + size) break;
      yield {tag: pending.readUInt32LE(0), body: pending.subarray(8, 8 + size)};
      pending = pending.subarray(8 + size);
    }
  }
  assert.equal(pending.length, 0, 'truncated Zig test message');
}

function client(explicit = false) {
  const env = {...process.env};
  if (explicit) env.PROTEAN_REQUIRE_EXPLICIT_ROOTS = '1';
  else delete env.PROTEAN_REQUIRE_EXPLICIT_ROOTS;
  const child = spawn(executable, ['--listen=-'], {env, stdio: ['pipe', 'pipe', 'pipe']});
  const messages = frames(child.stdout)[Symbol.asyncIterator]();
  child.stderr.pipe(process.stderr, {end: false});
  let writeError;
  child.stdin.on('error', error => {
    writeError = error;
    child.kill();
  });
  const closed = new Promise(resolve => {
    child.once('error', error => resolve({error}));
    child.once('close', (code, signal) => resolve({code, signal}));
  });
  async function send(tag, body = Buffer.alloc(0)) {
    const header = Buffer.alloc(8);
    header.writeUInt32LE(tag);
    header.writeUInt32LE(body.length, 4);
    await new Promise((resolve, reject) => child.stdin.write(Buffer.concat([header, body]), error => error ? reject(error) : resolve()));
  }
  async function receive(tag) {
    const next = await messages.next();
    if (next.done && writeError) throw writeError;
    assert(!next.done, `Zig test process ended before message ${tag}`);
    assert.equal(next.value.tag, tag, 'unexpected Zig test message');
    return next.value.body;
  }
  async function metadata() {
    assert.equal((await receive(0)).toString(), '0.17.1');
    await send(4);
    const body = await receive(3);
    const stringBytes = body.readUInt32LE(0), count = body.readUInt32LE(4);
    assert.equal(body.length, 8 + count * 8 + stringBytes);
    const strings = body.subarray(8 + count * 8);
    return Array.from({length: count}, (_, index) => {
      const offset = body.readUInt32LE(8 + index * 4), end = strings.indexOf(0, offset);
      assert(offset < strings.length && end >= offset);
      return strings.subarray(offset, end).toString();
    });
  }
  async function run(indices, names, group) {
    let passed = 0;
    for (const index of indices) {
      const started = performance.now();
      report(`Running Zig test ${names[index]}\n`);
      const request = Buffer.alloc(4);
      request.writeUInt32LE(index);
      await send(5, request);
      assert.equal((await receive(5)).length, 0);
      const result = await receive(4);
      assert.equal(result.length, 12);
      assert.equal(result.readUInt32LE(0), index);
      const flags = result.readBigUInt64LE(4);
      report(`Finished Zig test ${names[index]}: ${Math.round(performance.now() - started)} ms, flags=${flags}\n`);
      if ((flags & ~4n) === 0n) passed += 1;
      else if (nativeUnits && process.platform === 'linux' && (flags & ~4n) === 2n &&
          macOnlyUnits.has(names[index])) {
        skipped++;
        report(`Skipped Zig test ${names[index]}\n`);
      } else report(`Failed Zig test ${names[index]} (group ${group + 1}): flags=${flags}\n`);
    }
    await send(0);
    const exit = await closed;
    assert.equal(exit.code, 0, `Zig test process failed: ${exit.error ?? exit.signal}`);
    return passed;
  }
  return {child, closed, metadata, run};
}

let skipped = 0;
const clients = [client()];
const stop = () => { for (const {child} of clients) if (child.exitCode === null) child.kill(); };
for (const signal of ['SIGINT', 'SIGTERM']) process.once(signal, () => {
  stop();
  process.exit(signal === 'SIGINT' ? 130 : 143);
});
try {
  const names = await clients[0].metadata();
  const partitions = partition(names, groups);
  if (lane === 'workspace-general') assert.deepEqual(names.toSorted(),
    declaredTests('test/protean/workspace_programs.zig').toSorted(), 'compiled workspace inventory');
  const owner = lane && lane !== 'workspace-general' &&
    JSON.parse(readFileSync('tools/native/qualification_groups.json', 'utf8'));
  const assigned = owner && linuxOwnerSelection(names, declaredTests('test/protean/native_owner_tests.zig'), owner, lane);
  if (lane === 'owner-tasks' && owner.fixed_core.length)
    assert.deepEqual(groups, owner.owner, 'owner group order must match fixed-core assignments');
  const planned = selectedGroups.flatMap(group => partitions[group]).filter(index => !assigned || assigned.has(names[index]));
  const isolated = index => independent.some(filter => names[index].includes(filter));
  let selected = new Set(planned);
  if (shard !== undefined) {
    const match = /^([1-9]\d*)\/([1-9]\d*)$/.exec(shard);
    assert(match, 'invalid qualification shard');
    const part = Number(match[1]), count = Number(match[2]);
    assert(part <= count && count <= planned.length, 'qualification shard outside the suite');
    planned.sort((a, b) => Number(isolated(b)) - Number(isolated(a)));
    selected = new Set(planned.filter((_, ordinal) => ordinal % count === part - 1));
    console.log(`Qualification shard ${shard}: ${selected.size} of ${planned.length} assigned tests`);
  }
  const selectedCount = selected.size;
  const batches = [];
  for (const group of selectedGroups) {
    const regular = [];
    for (const test of partitions[group]) {
      if (!selected.has(test)) continue;
      if (isolated(test)) batches.push({group, indices: [test]});
      else regular.push(test);
    }
    if (regular.length) batches.push({group, indices: regular});
  }
  const explicit = ({group}) => lane === 'owner-tasks' && owner.fixed_core.includes(group);
  if (explicit(batches[0])) {
    await clients[0].run([], names);
    clients.pop();
  }
  const first = clients.length;
  for (const batch of batches.slice(first)) clients.push(client(explicit(batch)));
  await Promise.all(clients.slice(first).map(async runner => assert.deepEqual(await runner.metadata(), names)));
  const queue = batches.entries();
  const results = new Array(batches.length);
  const width = process.platform === 'darwin' && process.env.PROTEAN_QUALIFICATION_COMMIT ? 4 : clients.length;
  async function runGroups() {
    for (const [index, {group, indices}] of queue) {
      const [result] = await Promise.allSettled([clients[index].run(indices, names, group)]);
      results[index] = result;
    }
  }
  await Promise.all(Array.from({length: Math.min(width, clients.length)}, runGroups));
  for (const [i, result] of results.entries()) if (result.status === 'rejected')
    process.stderr.write(`Zig test group ${batches[i].group + 1}: ${result.reason}\n`);
  const passed = results.reduce((sum, result) => sum + (result.status === 'fulfilled' ? result.value : 0), 0);
  const inventory = selectAll && selectedCount === names.length ? '' : ` (${names.length} tests in complete inventory)`;
  process.stdout.write(`${passed}/${selectedCount} tests passed across ${batches.length} independent groups${inventory}.\n`);
  if (skipped) process.stdout.write(`Native unit tests skipped: ${skipped}.\n`);
  assert(results.every(result => result.status === 'fulfilled') && passed + skipped === selectedCount, 'incomplete Zig test qualification');
} finally {
  stop();
  await Promise.all(clients.map(value => value.closed));
}
