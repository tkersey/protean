import assert from 'node:assert/strict';
import {createHash, createPrivateKey, sign} from 'node:crypto';
import {readFileSync, writeFileSync} from 'node:fs';
import {join} from 'node:path';
import {createInterface} from 'node:readline';

const directory = process.argv[1];
const fixture = JSON.parse(readFileSync(join(directory, 'protocol.json')));
const key = createPrivateKey({
  key: Buffer.concat([Buffer.from('302e020100300506032b657004220420', 'hex'), Buffer.alloc(32, 74)]),
  type: 'pkcs8',
  format: 'der',
});
for await (const line of createInterface({input: process.stdin})) {
  const {id, method, params} = JSON.parse(line);
  let result;
  if (method === 'initialize') {
    result = {protocol_version: fixture.version};
  } else {
    assert.equal(method, 'placement');
    const {tag, value} = params.request;
    if (tag === 'challenge') {
      const digest = createHash('sha256').update('protean-placement/1/hello\0')
        .update(Buffer.from(fixture.prefix, 'hex')).update(Buffer.from(value)).digest();
      result = {value: {...fixture.hello, challenge: value}, signature: [...sign(null, digest, key)]};
    } else if (tag === 'notice') {
      result = fixture.notice;
    } else if (tag === 'status') {
      result = fixture.controller;
    } else if (tag === 'resolve_control') {
      assert.deepEqual(value.control.value.subject, fixture.subject);
      writeFileSync(join(directory, 'received.json'), JSON.stringify(value.control));
      process.stdout.write(JSON.stringify({id, error: {code: -32603, message: 'Recorded'}}) + '\n');
      break;
    } else {
      throw Error(tag);
    }
  }
  process.stdout.write(JSON.stringify({jsonrpc: '2.0', id, result}) + '\n');
}
