import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
const [executable, ...filters] = process.argv.slice(2);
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
}
const child = spawn(executable, ['--listen=-'], {stdio: ['pipe', 'pipe', 'pipe']});
const messages = frames(child.stdout)[Symbol.asyncIterator]();
child.stderr.pipe(process.stderr, {end: false});
const closed = new Promise(resolve => child.once('close', (code, signal) => resolve({code, signal})));
const send = (tag, body = Buffer.alloc(0)) => { const h = Buffer.alloc(8); h.writeUInt32LE(tag); h.writeUInt32LE(body.length, 4); child.stdin.write(Buffer.concat([h, body])); };
async function receive(tag) { const n = await messages.next(); assert(!n.done, `ended before ${tag}`); assert.equal(n.value.tag, tag); return n.value.body; }
await receive(0); send(4);
const body = await receive(3);
const stringBytes = body.readUInt32LE(0), count = body.readUInt32LE(4);
const strings = body.subarray(8 + count * 8);
const names = Array.from({length: count}, (_, i) => { const o = body.readUInt32LE(8 + i * 4); return strings.subarray(o, strings.indexOf(0, o)).toString(); });
let passed = 0, failed = 0;
for (let i = 0; i < names.length; i++) {
  if (!filters.some(f => names[i].includes(f))) continue;
  const t = performance.now();
  const r = Buffer.alloc(4); r.writeUInt32LE(i); send(5, r);
  await receive(5);
  const result = await receive(4);
  const flags = result.readBigUInt64LE(4);
  const ok = (flags & ~4n) === 0n;
  ok ? passed++ : failed++;
  process.stderr.write(`${ok ? 'PASS' : 'FAIL'} ${names[i]} ${Math.round(performance.now() - t)} ms flags=${flags}\n`);
}
send(0);
const exit = await closed;
process.stdout.write(`${passed} passed, ${failed} failed, exit ${exit.code}\n`);
process.exit(failed === 0 && exit.code === 0 ? 0 : 1);
