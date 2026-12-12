// Deterministic public fixture keys and operator-owned native process channels.
// This helper prepares peers; the prescribed model trace selects the moves.
import assert from 'node:assert/strict';
import {createHash, createPrivateKey, createPublicKey} from 'node:crypto';
import {execFile} from 'node:child_process';
import {copyFile, mkdir, mkdtemp, open, readFile, rm, writeFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {DatabaseSync} from 'node:sqlite';
import {setTimeout as delay} from 'node:timers/promises';
import {join} from 'node:path';
import {promisify} from 'node:util';
import {ProteanClient} from '../support/stdio-client.mts';
import {readArchive} from './native_archive.mjs';

const hex = bytes => Buffer.from(bytes).toString('hex');
export const placementRequest = (client, tag, value) => client.call('placement', {request: {tag, value}}, 120_000);

const hash = bytes => createHash('sha256').update(bytes).digest('hex');
export const reapedTransport = Symbol('reaped placement transport');

async function walHeader(state) {
  const file = await open(join(state, 'state.sqlite-wal'), 'r');
  try {
    const {buffer, bytesRead} = await file.read(Buffer.alloc(32));
    return buffer.subarray(0, bytesRead);
  } finally { await file.close(); }
}

function sealedHead(seal) {
  assert.equal(seal.length, 2 * 65536);
  const slots = [0, 65536].map(offset => seal.subarray(offset, offset + 112))
    .filter((slot, index) => slot.toString('latin1', 0, 8) === 'AGNHD002' &&
      slot.readBigUInt64LE(8) % 2n === BigInt(index) && hash(slot.subarray(0, 80)) === slot.subarray(80).toString('hex'));
  assert(slots.length);
  return slots.reduce((a, b) => a.readBigUInt64LE(8) > b.readBigUInt64LE(8) ? a : b);
}

function matchesHead(database, head, owner) {
  const query = database.prepare('SELECT generation, parent, head FROM meta WHERE singleton=1');
  query.setReadBigInts(true);
  const row = query.get();
  const generation = head.readBigUInt64LE(8), digest = head.subarray(48, 80);
  if (owner === reapedTransport && row.generation === generation + 1n) return digest.equals(row.parent);
  return row.generation === generation && head.subarray(16, 48).equals(row.parent) && digest.equals(row.head);
}

export async function retained(state, owner, read, deadline = performance.now() + 120_000) {
  const barrier = () => owner === reapedTransport ? null : owner.call('ping', {}, Math.max(1, Math.ceil(deadline - performance.now())));
  const head = async () => sealedHead(await readFile(join(state, 'seal')));
  while (performance.now() < deadline) {
    const directory = await mkdtemp(join(tmpdir(), 'protean-retained-'));
    try {
      const before = await head();
      await barrier();
      const wal = await walHeader(state);
      for (const name of ['state.sqlite-wal', 'state.sqlite'])
        await copyFile(join(state, name), join(directory, name));
      await barrier();
      if ((wal.length === 0 || wal.length === 32) && before.equals(await head()) &&
          wal.equals(await walHeader(state)) && wal.equals(await walHeader(directory))) {
        const database = new DatabaseSync(join(directory, 'state.sqlite'));
        try {
          database.exec('PRAGMA query_only=ON; BEGIN');
          if (matchesHead(database, before, owner) && performance.now() < deadline)
            return await read(database);
        } finally { database.close(); }
      }
    } finally { await rm(directory, {recursive: true, force: true}); }
    await delay(25);
  }
  throw new Error('No consistent retained SQLite snapshot before the deadline');
}

export async function assertTransferOrigin(site, custody, owner) {
  const row = await retained(site.state, owner, database => database.prepare("SELECT o.body, r.body AS digest FROM records r JOIN objects o ON o.digest=r.body WHERE r.kind='origin' AND r.id=? AND r.task=?")
    .get(Buffer.from(custody.offer.value.archive_digest), Buffer.from(custody.task)));
  assert(row, 'destination retains the origin of the exact signed transfer archive');
  assert.equal(hash(row.body), Buffer.from(row.digest).toString('hex'));
}

export async function runtimePlacementFixture(app, configuration, trust, sourceState) {
  const binary = createHash('sha256').update(await readFile(app.executable)).digest('hex');
  const directory = await mkdtemp(join(app.data, 'runtime-placement-'));
  const sites = [];
  for (const [index, name] of ['controller', 'executor', 'successor'].entries()) {
    const seed = Buffer.alloc(32, 51 + index);
    const privateKey = createPrivateKey({key: Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), seed]), format: 'der', type: 'pkcs8'});
    const key = join(directory, name + '-runtime.key'), config = join(directory, name + '-runtime-placement.json');
    const spool = join(directory, name + '-runtime-spool');
    const state = index === 0 ? sourceState : join(directory, name + '-runtime-state');
    await mkdir(spool, {mode: 0o700});
    await writeFile(key, seed.toString('hex'), {mode: 0o600});
    await writeFile(config, JSON.stringify({signing_key_file: key, transport_directory: spool, peers: []}), {mode: 0o600});
    sites.push({name, key, config, spool, state, publicKey: createPublicKey(privateKey).export({format: 'der', type: 'spki'}).subarray(-32).toString('hex')});
  }
  const flags = site => ['--state-dir', site.state, '--placement-config', site.config, '--config', configuration, '--authorize-inference', '--test-provider', '--trust-root', trust];
  // Compatibility names the semantic service, independently of the profile's
  // resources. Obtain it from the actual binary without any model request.
  const probe = new ProteanClient(app.command, ['--offline', '--state-dir', join(directory, 'probe'), '--placement-config', sites[0].config], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
  let compatibility, probeTask;
  try {
    await probe.initialize();
    const description = await probe.call('describe');
    const task = await probe.call('task.submit', {client_operation_id: 'compatibility-probe', application_id: 'adaptive-agent', profile_id: description.profile.id,
      input: {schema_id: 'adaptive-agent.input.v2', value: {task: 'Retain an offline compatibility witness.'}}});
    compatibility = await placementRequest(probe, 'compatibility', {task: [...Buffer.from(task.task_id, 'hex')], work: null});
    probeTask = task.task_id;
  } finally { assert.deepEqual(await probe.close(), {code: 0, signal: null}); }
  const probeArchive = join(directory, 'probe.par');
  await promisify(execFile)(app.command, ['export-checkpoint', '--offline', '--state-dir', join(directory, 'probe'), '--task-id', probeTask, '--output', probeArchive], {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
  const controlSchema = readArchive(await readFile(probeArchive)).schemas.get('placement_control');
  for (const site of sites) {
    const client = new ProteanClient(app.command, flags(site), {cwd: app.data, env: {PATH: '/nonexistent', HOME: app.data}});
    client.child.stderr.on('data', bytes => process.stderr.write(bytes));
    try {
      await client.initialize();
      site.identity = await placementRequest(client, 'identify', {});
      assert.equal(hex(site.identity.site.key), site.publicKey);
      assert.equal(hex(site.identity.native_build), binary);
    } finally { assert.deepEqual(await client.close(), {code: 0, signal: null}); }
  }
  for (const site of sites) {
    const peers = sites.filter(remote => remote !== site).map(remote => ({
      name: remote.name, public_key: remote.publicKey, namespace: hex(remote.identity.site.namespace), native_build: binary,
      resource_binding: hex(remote.identity.resource_binding),
      compatibility: Object.fromEntries(Object.entries(compatibility).map(([key, value]) => [key, value === null ? null : hex(value)])),
      disclosure: {allow_private: true}, command: [app.executable, 'serve', '--transport', 'stdio', ...flags(remote)],
      remote_name: site.name, timeout_ms: 120_000,
    }));
    await writeFile(site.config, JSON.stringify({signing_key_file: site.key, transport_directory: site.spool, peers}), {mode: 0o600});
  }
  return {source: sites[0], executor: sites[1], successor: sites[2], binary, controlSchema};
}
