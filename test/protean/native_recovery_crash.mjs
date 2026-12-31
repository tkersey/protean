// SIGKILL is deliberately external to the owner. Each verifier is a new
// process opening the surviving namespace, never a graceful Service.close.
import assert from 'node:assert/strict';
import {spawn, spawnSync} from 'node:child_process';
import {appendFileSync, mkdtempSync, realpathSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {createInterface} from 'node:readline';
import {once} from 'node:events';

const executable = process.argv[2];
const progress = process.env.PROTEAN_QUALIFICATION_PROGRESS;
const phases = [
  'control-submitted', 'lease-issued', 'original-unpublished',
  'child-snapshot-dispatched', 'child-model-dispatched', 'child-malformed-dispatched',
  ...['ready', 'dispatched', 'invoked', 'acquired', 'captured', 'interpreted', 'settled', 'driven', 'completed'].map(cut => `original-${cut}`),
  ...['admitted', 'dispatched', 'invoked', 'acquired', 'captured', 'interpreted', 'settled', 'driven', 'completed'].map(cut => `lookup-${cut}`),
  ...['ready', 'commit', 'seal', 'activated'].map(cut => `controller-${cut}`),
];
const root = realpathSync(mkdtempSync(join(tmpdir(), 'protean-recovery-crash-')));
try {
  for (const phase of phases) {
    const started = performance.now();
    if (progress) appendFileSync(progress, `Running recovery test ${phase}\n`);
    const path = join(root, phase);
    const env = {...process.env, PROTEAN_CRASH_PATH: path, PROTEAN_CRASH_PHASE: phase};
    const child = spawn(executable, [], {env: {...env, PROTEAN_CRASH_MODE: 'crash'}, stdio: ['ignore', 'pipe', 'pipe']});
    const exited = once(child, 'exit');
    let stderr = '', witness;
    const invocations = [];
    child.stderr.setEncoding('utf8').on('data', chunk => stderr += chunk);
    const deadline = setTimeout(() => child.kill('SIGKILL'), 20_000);
    try {
      for await (const line of createInterface({input: child.stdout})) {
        const event = JSON.parse(line);
        if (event.invoked) invocations.push(event.invoked);
        if (event.cut) {
          assert.equal(event.cut, phase);
          witness = event.witness;
          assert(child.kill('SIGKILL'));
        }
      }
      const [code, signal] = await exited;
      assert(witness, `${phase}: no cut reached: ${code}/${signal}\n${stderr}`);
      assert.equal(signal, 'SIGKILL');
      const beforeInvocation = phase === 'control-submitted' || /-(ready|admitted|dispatched)$/.test(phase);
      assert.deepEqual(invocations, beforeInvocation || phase === 'lease-issued' || phase.startsWith('controller-') ? [] : [phase.split('-')[0]]);
      // Reopening twice also detects duplicate charges or recovery execution.
      let previousSequence;
      // Eager completeWork has already sealed the capture before the explicit barrier.
      const recovered = phase === 'original-unpublished' ? 'original-captured' : phase;
      for (let reopen = 0; reopen < 2; reopen++) {
        const expected = reopen === 1 && recovered.startsWith('controller-') ? 'controller-activated'
          : reopen === 1 && /-(captured|interpreted|settled|driven)$/.test(recovered)
            ? `${recovered.split('-')[0]}-completed` : recovered;
        const result = spawnSync(executable, [], {env: {...env, PROTEAN_CRASH_MODE: 'verify', PROTEAN_CRASH_PHASE: expected, PROTEAN_CRASH_WITNESS: JSON.stringify(witness)}, encoding: 'utf8', timeout: 20_000});
        assert.equal(result.status, 0, `${phase} reopen ${reopen}: ${result.error ?? result.stderr}`);
        const {sequence, ...report} = JSON.parse(result.stdout);
        assert.deepEqual(report, {verified: expected});
        if (phase === 'lease-issued') {
          const issued = BigInt(sequence);
          const lowerBound = previousSequence ?? BigInt(witness.lease_end);
          assert(issued > lowerBound, `reopen ${reopen + 1} issued ${issued} after ${lowerBound}`);
          previousSequence = issued;
        } else assert.equal(sequence, undefined);
      }
    } finally {
      clearTimeout(deadline);
      if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL');
      await exited.catch(() => {});
    }
    if (progress) appendFileSync(progress,
      `Finished recovery test ${phase}: ${Math.round(performance.now() - started)} ms\n`);
  }
  console.log(JSON.stringify({recovery_process_crashes: phases.length, reopen_checks: phases.length * 2, original_reinvocations: 0, automatic_lookups: 0}));
} finally { rmSync(root, {recursive: true, force: true}); }
