// Real native processes exchange a frozen continuation through the configured
// authenticated transport. No private production key or inference is used.
import assert from 'node:assert/strict';
import {createHash, createPrivateKey, createPublicKey} from 'node:crypto';
import {mkdirSync, readFileSync, writeFileSync, readdirSync} from 'node:fs';
import {join} from 'node:path';
import {deployment} from './native_deployment.mjs';
import {ProteanClient} from '../support/stdio-client.mts';
import {decodeSchema, encodeValue} from '../support/values.mjs';
import {readArchive} from './native_archive.mjs';
import {assertTransferOrigin, reapedTransport} from './runtime_placement_fixture.mjs';

function checkTransferDrops(bytes, {schema, manifest}) {
  const start = 32 + bytes.readUInt32LE(8);
  const tail = bytes.subarray(start + bytes.readUInt32LE(12));
  const read = drops => {
    const cert = [...manifest[10].slice(0, 4), drops];
    const payload = encodeValue(schema, [...manifest.slice(0, 10), cert]);
    const prefix = Buffer.from(bytes.subarray(0, start));
    prefix.writeUInt32LE(payload.length, 12);
    return readArchive(Buffer.concat([prefix, payload, tail])).manifest[10][4];
  };
  const none = {tag: 0, value: null}, some = value => ({tag: 1, value});
  const digest = n => Array(32).fill(n);
  const pair = [digest(1), digest(2), digest(3)];
  const drops = [none, ...[0, 1, 2].map(role => some([digest(0), role]))].map((publisher, i) =>
    [publisher, [1n, 0n, 0n, false, true], [pair, 2 + i % 2, some([[7n, 3n, digest(i)], BigInt(i)])]]);
  assert.deepEqual(read(drops), drops);
  const [root, work] = drops;
  const [, scope, [, reason, lost]] = root;
  const bad = [
    [work, root], [root, root],
    [[none, [...scope.slice(0, 4), false], root[2]]],
    [[none, scope, [pair, 0, lost]]],
    [[none, scope, [pair, reason, none]]],
    [[none, scope, [pair, reason, some([[7n, 0n, digest(0)], 0n])]]],
  ];
  for (const rows of bad) assert.throws(() => read(rows), assert.AssertionError);
}

function checkTransferGrants(bytes, transfer) {
  const archive = readArchive(bytes);
  checkTransferDrops(bytes, archive);
  const settled = archive.grant;
  assert.equal(settled.length, 5);
  assert.deepEqual(settled[0], transfer);
  const start = 32 + bytes.readUInt32LE(8) + bytes.readUInt32LE(12);
  const body = bytes.subarray(start + bytes.readUInt32LE(20));
  const descriptor = bytes.subarray(start + 4, start + 4 + bytes.readUInt32LE(start));
  const schema = decodeSchema(descriptor);
  const prefix = Buffer.from(bytes.subarray(0, start + 4));
  const key = [33n, 4n, Array(32).fill(2)], none = {tag: 0, value: null};
  const ledger = [settled[1][0], 10n, 0n, 10n, 0n, key, 0n, 1n, 0n, 2n, 1n, 0n, 0n];
  const pending = (selection, version = 11) => {
    const payload = encodeValue(schema, [transfer, ledger, none, selection, version]);
    prefix.writeUInt32LE(4 + descriptor.length + payload.length, 20);
    return readArchive(Buffer.concat([prefix, descriptor, payload, body])).grant;
  };
  for (const [hasWork, work] of [[0n, Array(32).fill(0)], [1n, Array(32).fill(9)]]) {
    const choice = {tag: 1, value: [key, hasWork, work]};
    for (const version of [6, 7, 8, 9, 10, 12]) assert.throws(() => pending(choice, version), assert.AssertionError);
    assert.deepEqual(pending(choice), [transfer, ledger, none, choice, 11]);
  }
  assert.throws(() => pending(none), assert.AssertionError);
  for (const other of [[33n, 5n, key[2]], [33n, 4n, Array(32).fill(3)]]) {
    assert.throws(() => pending({tag: 1, value: [other, 1n, transfer]}), assert.AssertionError);
  }
}

const app = deployment(process.argv[2], 'protean');
const realization = process.argv[3] ? ['--kosmos-realization', process.argv[3]] : [];
const sites = ['source', 'destination'].map((name, index) => {
  const seed = Buffer.alloc(32, index + 1);
  const privateKey = createPrivateKey({key: Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), seed]), format: 'der', type: 'pkcs8'});
  const key = join(app.data, `${name}.key`), config = join(app.data, `${name}.json`);
  const spool = join(app.data, `${name}-spool`), state = join(app.data, name);
  mkdirSync(spool, {mode: 0o700});
  writeFileSync(key, seed.toString('hex'), {mode: 0o600});
  return {name, key, config, spool, state, publicKey: createPublicKey(privateKey).export({format: 'der', type: 'spki'}).subarray(-32).toString('hex')};
});
const hex = bytes => Buffer.from(bytes).toString('hex');
const request = (client, tag, value, timeout = 120_000) => client.call('placement', {request: {tag, value}}, timeout);
const config = (site, peers = []) => writeFileSync(site.config, JSON.stringify({signing_key_file: site.key, transport_directory: site.spool, staging_limits: {bytes: 1073741824, files: 16}, peers}), {mode: 0o600});
const serviceArgs = site => ['--offline', '--state-dir', site.state, '--placement-config', site.config, ...realization];
const launch = async site => {
  const client = new ProteanClient(app.command, serviceArgs(site), {cwd: app.data, env: {PATH: '/nonexistent'}});
  client.child.stderr.on('data', bytes => process.stderr.write(bytes));
  const initialized = await client.initialize();
  assert.equal(initialized.capabilities.placement, true);
  if (realization.length) assert.equal(initialized.kosmos_realization, realization[1]);
  return client;
};
let active;
let passed = false;
try {
  const binary = createHash('sha256').update(readFileSync(app.executable)).digest('hex');
  for (const site of sites) {
    config(site);
    active = await launch(site);
    site.identity = await request(active, 'identify', {});
    assert.equal(hex(site.identity.site.key), site.publicKey);
    assert.equal(hex(site.identity.native_build), binary);
    await active.close(); active = null;
  }
  const [source, destination] = sites;
  active = await launch(source);
  const description = await active.call('describe');
  const transfer = Array(32).fill(31);
  const submission = {client_operation_id: hex(transfer), application_id: 'adaptive-agent', profile_id: description.profile.id,
    input: {schema_id: 'adaptive-agent.input.v2', value: {task: 'Retain this offline continuation for native process transfer.'}}};
  const submitted = await active.call('task.submit', submission, 120_000);
  await active.close(); active = null;
  active = await launch(source);
  const subject = {task: [...Buffer.from(submitted.task_id, 'hex')], work: null};
  const compatibility = await request(active, 'compatibility', subject);
  const cut = await request(active, 'cut', subject);
  await active.close(); active = null;
  const peer = (local, remote) => ({name: remote.name, public_key: remote.publicKey, namespace: hex(remote.identity.site.namespace), native_build: binary,
    resource_binding: hex(remote.identity.resource_binding), compatibility: Object.fromEntries(Object.entries(compatibility).map(([key, value]) => [key, value === null ? null : hex(value)])),
    disclosure: {allow_private: true}, command: [app.executable, 'serve', '--transport', 'stdio', ...serviceArgs(remote)],
    remote_name: local.name, timeout_ms: 120_000});
  config(source, [peer(source, destination)]);
  config(destination, [{...peer(destination, source), archive_limit: 1}]);
  active = await launch(source);
  const move = {subject, peer: 'destination', expected: cut, transfer};
  await request(active, 'freeze', move);
  const outgoing = join(source.spool, `outgoing-${hex(transfer)}.par`);
  const offer = await request(active, 'offer', {subject, peer: 'destination', path: outgoing});
  checkTransferGrants(readFileSync(outgoing), transfer);
  await active.close(); active = null;
  active = await launch(destination);
  await assert.rejects(request(active, 'stage', {peer: 'source', offer, offset: '0', bytes: ''}),
    error => error.data?.kind === 'Denied');
  assert.deepEqual(readdirSync(destination.spool), []);
  await active.close(); active = null;
  config(destination, [peer(destination, source)]);
  active = await launch(source);
  const decision = await request(active, 'move', move, 300_000);
  assert.equal(decision.value.verdict.tag, 'accepted');
  assert.deepEqual(readdirSync(source.spool), []);
  assert.deepEqual(readdirSync(destination.spool), []);
  assert.deepEqual(await request(active, 'move', move), decision, 'duplicate source transfer returns the committed signed decision');
  const away = await request(active, 'status', subject);
  assert.equal(away.phase, 'away');
  await assertTransferOrigin(destination, away, reapedTransport);
  await assert.rejects(active.call('task.resume', {client_operation_id: 'stale-source', task_id: submitted.task_id, expected_revision: cut.control}), error => error.data?.kind === 'StateConflict');
  await active.close(); active = null;
  writeFileSync(join(source.spool, `outgoing-${hex(transfer)}.par`), 'interrupted source retirement', {mode: 0o600});
  active = await launch(source);
  assert.deepEqual(readdirSync(source.spool), []);
  await active.close(); active = null;
  active = await launch(destination);
  const acquired = await request(active, 'status', subject);
  assert.equal(acquired.phase, 'local');
  const replay = await active.call('task.submit', submission, 120_000);
  assert.equal(replay.replayed, true);
  assert.equal(replay.receipt_id, submitted.receipt_id);
  assert.equal(replay.receipt_revision, submitted.receipt_revision);
  await assertTransferOrigin(destination, acquired, active);
  assert.deepEqual(acquired.owner, destination.identity.site);
  assert.equal(acquired.epoch, '1');
  const carried = await request(active, 'cut', subject);
  assert.deepEqual(carried.outer, cut.outer);
  assert.deepEqual(carried.checkpoint, cut.checkpoint);
  assert.equal(carried.execution, cut.execution);
  assert.deepEqual(await request(active, 'refuse', {peer: 'source', offer: acquired.offer, reason: 'withdrawn'}), decision, 'withdrawal cannot revoke a committed acceptance');
  assert.equal(await request(active, 'stage', {peer: 'source', offer: acquired.offer, offset: '0', bytes: ''}), acquired.offer.value.archive_bytes);
  assert.deepEqual(await request(active, 'accept_staged', {operation: 'accepted-retry', peer: 'source', offer: acquired.offer}), decision);
  assert.deepEqual(readdirSync(destination.spool), []);
  await active.close(); active = null;
  writeFileSync(join(destination.spool, `placement-${hex(decision.value.offer_digest)}.par`), 'interrupted retirement', {mode: 0o600});
  active = await launch(destination);
  assert.deepEqual(readdirSync(destination.spool), []);
  assert.deepEqual(await request(active, 'accept_staged', {operation: 'accepted-after-reopen', peer: 'source', offer: acquired.offer}), decision);
  const refusedTransfer = Array(32).fill(32);
  await request(active, 'freeze', {subject, peer: 'source', expected: await request(active, 'cut', subject), transfer: refusedTransfer});
  const refusedOffer = await request(active, 'offer', {subject, peer: 'source', path: join(destination.spool, `outgoing-${hex(refusedTransfer)}.par`)});
  await active.close(); active = null;
  active = await launch(source);
  assert.equal(await request(active, 'stage', {peer: 'destination', offer: refusedOffer, offset: '0', bytes: ''}), '0');
  assert.equal(readdirSync(source.spool).length, 1);
  const refusal = await request(active, 'refuse', {peer: 'destination', offer: refusedOffer, reason: 'withdrawn'});
  assert.equal(refusal.value.verdict.tag, 'refused');
  assert.deepEqual(readdirSync(source.spool), []);
  assert.deepEqual(await request(active, 'accept_staged', {operation: 'refused-retry', peer: 'destination', offer: refusedOffer}), refusal);
  assert.equal(await request(active, 'stage', {peer: 'destination', offer: refusedOffer, offset: '0', bytes: ''}), refusedOffer.value.archive_bytes);
  assert.deepEqual(readdirSync(source.spool), []);
  await active.close(); active = null;
  active = await launch(destination);
  await request(active, 'decision', {subject, decision: refusal});
  assert.deepEqual(readdirSync(destination.spool), []);
  assert.equal((await request(active, 'status', subject)).phase, 'local');
  assert.equal(createHash('sha256').update(readFileSync(app.executable)).digest('hex'), binary);
  await active.close(); active = null;
  passed = true;
  console.log(JSON.stringify({native_placement: 'authenticated process transfer', duplicate_acceptance: true, destination_reopened: true, staged_archives_retired: true, decided_restage_suppressed: true, retirement_recovered: true, refusal_retired: true, stale_source_rejected: true, native_binary_unchanged: true, live_provider: false}));
} finally {
  if (active) await active.close();
  await app.close(passed);
}
