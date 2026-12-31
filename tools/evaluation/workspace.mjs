// Live model-use evaluation is opt-in; native fixtures reuse the offline helpers.
import assert from 'node:assert/strict';
import {mkdir, readFile, writeFile, appendFile, readdir, stat, realpath} from 'node:fs/promises';
import {resolve, join, dirname} from 'node:path';
import {spawnSync} from 'node:child_process';
import {spawnQualificationGroup} from '../native/qualification_process.mjs';
import {createInterface} from 'node:readline';
import {createHash} from 'node:crypto';
import {isUtf8} from 'node:buffer';
import {ProteanClient} from '../../test/support/stdio-client.mts';
import {readArchive, workspaceWork} from '../../test/protean/native_archive.mjs';
import {decodeSchema, decodeValue} from '../../test/support/values.mjs';
import {contract} from '../../test/protean/adaptive_capture_checks.mjs';
import {createCorpus, createOnlineCorpus, gradeReport, gradeOnlineAnswers, combineOnlineGrading,
  parseOnlineAnswer, compareCampaign, parseReport, campaignIdentity} from './recurrence.mjs';
import {profilePreparedRequest} from './request_profile.mjs';
import {prepareInterfaceRepair, runInterfaceRepair} from './interface_repair_campaign.mjs';
import {strictJson} from './interface_repair.mjs';

const hash = value => createHash('sha256').update(value).digest('hex');
const json = value => JSON.stringify(value, (_key, v) => typeof v === 'bigint' ? v.toString() : v, 2);
const arms = {
  ordinary: 'Use ordinary source listing, reading, inspection and reporting. Do not construct programs or use program, work or context actions.',
  pure: 'You may construct general pure programs and use their completed results as tools. Build with no exposed ports, start with terminal/owner_scheduled policy, wait for completion and collect the results. Work actions are limited to start, wait and collect, including when sent through placement.control. Do not materialize guest_view, use retained intermediate observations, or branch. Ordinary tools remain available.',
  retained: 'You may use ordinary tools and the full computational workspace. Whether to construct, retain, expose ports, branch or delegate is your choice.',
};
const reconstructionArms = {
  retained: 'Use ordinary tools and the retained computational workspace. Controller replacement is unavailable in this comparison arm.',
  reconstruction: 'You may inspect the active controller, build a controller from general source, optionally try it, and adopt it through a pure carry conversion. Choose whether reconstruction helps this task. Ordinary tools, existing work and choosing no replacement remain available.',
};
const runtimeArms = {
  ordinary: arms.ordinary,
  generic: 'You may use ordinary tools and the full retained computational workspace with the packaged generic runtime. Do not specialize a program, select another runtime, switch realization, or materialize a guest_view. This condition leaves ordinary evidence access and guest execution available.',
  runtime: 'You may use ordinary tools, the retained computational workspace, approved specialization, runtime switching, and executable runtime views or hypothetical analysis. Choose whether any of these help the task; they are optional. Include construction and inspection costs when judging reuse, and change your approach if broader evidence contradicts the current investigation.',
};
const semanticArms = {
  specialization: 'You may use ordinary tools, retained work, and built-in program specialization and runtime selection. Do not inspect or materialize semantic source, construct programmable observations or interpretations, derive or validate candidates, or use guarded execution.',
  interpretation: 'You may use ordinary tools, retained work, exact semantic source, programmable observations, and isolated interpretations. These capabilities are optional. Do not specialize, derive or validate runtime candidates, select another runtime, switch realization, or use guarded execution.',
  construction: 'You may use ordinary tools and all permitted semantic construction capabilities: exact source, programmable observations, isolated interpretations, generated transformers, candidate validation, guarded experiments and qualified realization selection. Choose whether any help this task; declining them or abandoning an unsuccessful candidate is allowed. Include all construction, validation, reference and observation costs.',
};
const option = (args, name, fallback) => { const i = args.indexOf(name); return i < 0 ? fallback : args[i + 1]; };
const [mode, ...args] = process.argv.slice(2);
if (import.meta.main && !['prepare', 'run'].includes(mode)) {
  console.log('prepare --config CONFIG --out DIRECTORY [--suite workspace|runtime|reconstruction|semantic|recurrence|recurrence-online|interface-repair] [--repetitions 1] [--seconds 600]\nrecurrence and interface-repair preparation also require --binary BINARY --driver DRIVER --application APPLICATION_JSON [--cost-model JSON]\ninterface-repair options: --study episode|comparison --provider-route api-key|chatgpt\nrun --plan DIRECTORY --binary BINARY --application APPLICATION_JSON [--driver DRIVER] --authorize-inference (--credential-file PRIVATE_FILE | --chatgpt-account ACCOUNT)');
  process.exit(mode === '--help' || !mode ? 0 : 2);
}
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
function workspaceAction(action) {
  const command = action.arguments?.command;
  if (action.name === 'placement') {
    if (command?.tag === 'control') return {name: 'work', command: command.value?.command};
    if (['inspect', 'expand'].includes(command?.tag)) return {name: 'work', command};
  }
  return {name: action.name, command};
}
export function armViolations(arm, actions) {
  return actions.filter(action => {
    if (arm === 'ordinary') return ['program', 'work', 'context', 'placement'].includes(action.name);
    const {name, command} = workspaceAction(action);
    const guestView = (name === 'context' && command?.tag === 'materialize' && command.value?.input?.tag === 'guest_view') ||
      (name === 'work' && command?.tag === 'observe');
    const replacement = name === 'work' && (['realize', 'realize_controller', 'guard'].includes(command?.tag) ||
      (command?.tag === 'start' && command.value?.runtime?.tag === 'selected'));
    const candidate = name === 'program' && ['derive', 'validate'].includes(command?.tag);
    if (arm === 'recurrence') return replacement ||
      (name === 'program' && command?.tag === 'specialize') || action.name === 'reconstruct';
    if (arm === 'interpretation') return replacement || candidate || (name === 'program' && command?.tag === 'specialize');
    if (arm === 'specialization') return candidate || guestView ||
      (name === 'work' && command?.tag === 'guard') ||
      (name === 'program' && command?.tag === 'inspect' && command.value?.target?.tag === 'semantic_source') ||
      (name === 'context' && command?.tag === 'materialize' && command.value?.input?.tag === 'semantic_source');
    if (arm === 'generic') return replacement ||
      (name === 'program' && command?.tag === 'specialize') || guestView;
    if (arm !== 'pure') return false;
    if (guestView) return true;
    if (name === 'program') return command?.tag === 'build' && command.value?.exposures?.length;
    if (name !== 'work') return false;
    return !['start', 'wait', 'collect'].includes(command?.tag) ||
      (command?.tag === 'start' && (command.value?.policy?.stop !== 'terminal' || command.value?.policy?.continuation !== 'owner_scheduled'));
  });
}
function guardCosts(archive) {
  const previous = new Map();
  let reference = 0, candidate = 0;
  const events = [...archive.manifest[7]].sort((left, right) => left[0] < right[0] ? -1 : left[0] > right[0] ? 1 : 0);
  for (const row of events) {
    const event = decodeValue(archive.schemas.get('event'), archive.object(row[2]));
    for (const publication of event[5]) {
      const work = Buffer.from(publication[0]).toString('hex'), guard = publication[12];
      if (guard.tag === 0) { previous.delete(work); continue; }
      const value = guard.value;
      assert.equal(value.length, 15);
      const id = Buffer.from(value[0][0]).toString('hex');
      const current = {id, reference: Number(value[11]), candidate: Number(value[12])};
      const prior = previous.get(work);
      const continuing = prior?.id === id && value[2] !== 0n;
      if (continuing) assert(current.reference >= prior.reference && current.candidate >= prior.candidate);
      reference += current.reference - (continuing ? prior.reference : 0);
      candidate += current.candidate - (continuing ? prior.candidate : 0);
      previous.set(work, current);
    }
  }
  return {reference, candidate};
}
export function command(binary, args) {
  const r = spawnSync(binary, args, {encoding: 'utf8', maxBuffer: 64 << 20});
  if (r.status !== 0) throw new Error(`native command ${args[0]} failed: ${r.stderr}`);
  return JSON.parse(r.stdout);
}
export async function bytesUnder(path) {
  let bytes = 0;
  for (const item of await readdir(path, {withFileTypes: true})) {
    const file = join(path, item.name);
    if (item.isDirectory()) bytes += await bytesUnder(file);
    else if (item.isFile()) bytes += (await stat(file)).size;
  }
  return bytes;
}
const validTokenCount = value => Number.isSafeInteger(value) && value >= 0;

export function capturedUsage(raw) {
  const bytes = new TextDecoder('utf-8', {fatal: true}).decode(raw[3]);
  if (raw[7] !== 2) return null;
  if (raw[4] === 0) return JSON.parse(bytes)?.usage;
  if (raw[4] !== 1 || raw[0] < 200 || raw[0] >= 300 || !raw[1]) return null;
  const frames = bytes.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n\n');
  for (const frame of frames.slice(0, -1)) {
    const data = frame.split('\n').filter(line => line === 'data' || line.startsWith('data:'))
      .map(line => line.slice(5).replace(/^ /, '')).join('\n');
    if (!data) continue;
    const event = JSON.parse(data);
    if (['response.completed', 'response.failed', 'response.incomplete'].includes(event.type)) return event.response?.usage;
    if (event.type === 'error') return null;
  }
  return null;
}

export function physicalProviderAttempt(id, disposition, state) {
  if (disposition !== undefined) return disposition !== 1;
  if (!state) return true;
  if ([0, 6].includes(state.tag)) return false;
  if ([1, 2, 3, 4, 7, 8].includes(state.tag)) return digestHex(state.value[0]) === id;
  if (state.tag === 5) return state.value.tag !== 1 && digestHex(state.value.value[0]) === id;
  throw new Error('Unknown occurrence state');
}

export function providerRequestBodyBytes(prepared, role, schemas, application) {
  if (!prepared) return null;
  try {
    if (role === 'controller') return decodeValue(contract(application, 'AdaptivePrepared'), prepared)[2].length;
    assert.equal(role, 'delegated');
    const {root, types} = schemas.get('workspace_delegation');
    const [, , , , , , , , , , model, snapshot] = types[root].product;
    const bytes = types.length + 1;
    const schema = {root: types.length, types: [...types, {product: [bytes, bytes, model, snapshot]}, 'bytes']};
    return decodeValue(schema, prepared)[1].length;
  } catch (error) {
    if (error.code === 'ValueCapacity') return null;
    throw error;
  }
}

export function workspaceMetrics(archive, application) {
  const captured = contract(application, 'CapturedResponse');
  const replySchema = contract(application, 'WorkspaceReply');
  const adaptiveResult = contract(application, 'AdaptiveResult');
  const adaptivePrepared = contract(application, 'AdaptivePrepared');
  const attempts = new Map(archive.manifest[6].filter(([kind]) => kind === 5).map(([, id, ref]) => [Buffer.from(id).toString('hex'), decodeValue(archive.schemas.get('attempt'), archive.object(ref))]));
  const captures = new Map(archive.manifest[6].filter(([kind]) => kind === 4).map(([, id, ref]) => [Buffer.from(id).toString('hex'), decodeValue(archive.schemas.get('capture'), archive.object(ref))]));
  const occurrences = new Map(archive.manifest[6].filter(([kind]) => kind === 0).map(([, id, ref]) => [Buffer.from(id).toString('hex'), decodeValue(archive.schemas.get('occurrence'), archive.object(ref))]));
  const stats = {controller: {calls: 0, input_tokens: 0, output_tokens: 0, missing_usage: 0, prepared_bytes: 0}, delegated: {calls: 0, input_tokens: 0, output_tokens: 0, missing_usage: 0, prepared_bytes: 0}, builds: 0, rejected_builds: 0, compiler_nanoseconds: 0, native_publication_nanoseconds: 0, checkpoint_publications: 0, current_checkpoint_bytes: 0, work_items: 0, result_bytes: 0, actions: [], physical_attempts: [],
    build_attempts: 0, runtime_specializations_requested: 0, runtime_switches_requested: 0, guest_views_requested: 0,
    controller_adoptions: 0, rejected_adoptions: 0, controller_trials: 0, conversion_publication_nanoseconds: 0,
    admitted_runtimes: 0, distinct_runtime_artifact_bytes: 0, distinct_current_runtime_capsule_bytes: 0,
    runtime_specialization_nanoseconds: null, runtime_validation_nanoseconds: null,
    semantic_derivations_requested: 0, semantic_validations_requested: 0,
    guards_requested: 0, observers_requested: 0, candidate_artifacts: 0,
    distinct_candidate_code_bytes: 0, validated_candidates: 0, unvalidated_candidates: 0,
    guard_reference_nanoseconds: 0, guard_candidate_nanoseconds: 0};
  const conversions = new Set();
  for (const [kind,, reference] of archive.manifest[6]) {
    if (kind === 30) stats.controller_trials++;
    if (kind !== 27) continue;
    const succession = decodeValue(archive.schemas.get('controller_succession'), archive.object(reference));
    assert.equal(succession.length, 24);
    if (succession[17] === 2) stats.controller_adoptions++;
    if ([3, 4, 5, 6].includes(succession[17])) stats.rejected_adoptions++;
    if (succession[14].tag === 1) conversions.add(Buffer.from(succession[14].value).toString('hex'));
  }
  const runtimeArtifacts = new Map();
  const runtimeCapsules = new Map();
  const candidateCode = new Map();
  const candidates = new Set();
  const validatedCandidates = new Set();
  const semanticObservationSchema = {root: 0, types: [{product: [1, 1, 3]}, {sum: [2, 3]}, 'unit', {product: [4, 6]}, {array: {element: 5, length: 32}}, 'u8', 'u64']};
  for (const [,, reference] of archive.manifest[8]) {
    const receipt = decodeValue(archive.schemas.get('receipt'), archive.object(reference));
    if (receipt[11].tag !== 1 || receipt[11].value !== 10 || receipt[12].tag !== 1) continue;
    const observation = decodeValue(semanticObservationSchema, archive.object(receipt[12].value));
    if (observation[0].tag === 1 && observation[1].tag === 1)
      validatedCandidates.add(Buffer.from(observation[0].value[0]).toString('hex'));
  }
  const actions = [], buildCommands = new Map();
  // Count possible provider delivery, including unknown delivery, but exclude
  // positive non-invocation evidence. Rearming an occurrence is only permitted
  // from not_sent, so older uncaptured attempts are also known not to have run.
  for (const [id, attempt] of attempts) {
    if (attempt[8] === 1) stats.build_attempts++;
    const role = attempt[5] === 'agent.model.invoke.v13' ? 'controller' : attempt[5] === 'protean.workspace.inference/2' ? 'delegated' : null;
    if (!role) continue;
    const capture = captures.get(id);
    const occurrence = occurrences.get(Buffer.from(attempt[2]).toString('hex'));
    const state = occurrence?.[3];
    const count = stats[role];
    if (attempt[7].tag === 1) count.prepared_bytes += Number(attempt[7].value[1]);
    if (!physicalProviderAttempt(id, capture?.[5], state)) continue;
    count.calls++;
    const prepared = attempt[7].tag === 1 ? archive.object(attempt[7].value) : null;
    const physical = {id, role, usage: null, capture_disposition: capture?.[5] ?? null,
      request_body_bytes: providerRequestBodyBytes(prepared, role, archive.schemas, application), prepared_bytes: prepared?.length ?? null};
    stats.physical_attempts.push(physical);
    if (!capture || capture[4].tag !== 1) { count.missing_usage++; continue; }
    const raw = decodeValue(captured, archive.object(capture[4].value));
    // Capture precedes response interpretation: HTTP errors and malformed
    // provider output still incurred a call, but supply no usable usage.
    let usage;
    try { usage = capturedUsage(raw); } catch { usage = null; }
    physical.usage = usage ?? null;
    if (!validTokenCount(usage?.input_tokens) || !validTokenCount(usage?.output_tokens)) count.missing_usage++;
    if (validTokenCount(usage?.input_tokens)) count.input_tokens += usage.input_tokens;
    if (validTokenCount(usage?.output_tokens)) count.output_tokens += usage.output_tokens;
    // Costs come from raw captures; actions come only from the native
    // normalized result that the controller actually received.
    if (role === 'controller' && capture[6].tag === 1) {
      const normalized = decodeValue(adaptiveResult, resultValue(archive.object(capture[6].value[0])));
      const result = normalized[0];
      const calls = result.tag === 0 ? result.value[0].filter(item => item.tag === 0) : [];
      // This application's authored single-action admission also requires a
      // decoded, offered declaration and complete replay. Rejected proposals
      // are not actions, even inside a successfully normalized response.
      if (normalized[1].tag === 1 && normalized[2] === 0 && calls.length === 1) {
        const call = calls[0].value, ordinal = call[3];
        const request = decodeValue(adaptivePrepared, archive.object(attempt[7].value))[1];
        if (call[4].tag === 0 && call[4].value.tag === ordinal && request[5][ordinal] &&
            request[0][4].some(tool => tool[0] === ordinal && tool[2] === call[1])) {
          const action = {name: call[1], arguments: JSON.parse(Buffer.from(call[2]).toString())};
          actions.push({watermark: BigInt(request[3][2]), action});
          if (action.name === 'program' && action.arguments.command?.tag === 'build')
            buildCommands.set(buildCommandKey(normalized[1].value, call[0]), null);
        }
      }
    }
  }
  // Archive records are ordered by kind and random identity. The retained
  // controller request carries the causal model-call watermark across restart.
  stats.actions = actions.sort((a, b) => a.watermark < b.watermark ? -1 : a.watermark > b.watermark ? 1 : 0).map(item => item.action);
  for (const action of stats.actions) {
    const {name, command} = workspaceAction(action);
    if (name === 'program' && command?.tag === 'specialize') stats.runtime_specializations_requested++;
    if (name === 'program' && command?.tag === 'derive') stats.semantic_derivations_requested++;
    if (name === 'program' && command?.tag === 'validate') stats.semantic_validations_requested++;
    if (name === 'work' && command?.tag === 'guard') stats.guards_requested++;
    if (name === 'work' && command?.tag === 'observe') stats.observers_requested++;
    if (name === 'work' && ['realize', 'realize_controller'].includes(command?.tag)) stats.runtime_switches_requested++;
    if (name === 'context' && command?.tag === 'materialize' && command.value?.input?.tag === 'guest_view') stats.guest_views_requested++;
  }
  const buildOccurrences = new Set([...attempts.values()].filter(a => a[8] === 1).map(a => digestHex(a[2])));
  stats.settled_builds = 0;
  stats.timed_builds = 0;
  for (const [kind, id, reference] of archive.manifest[6]) {
    if (kind === 17) {
      const reply = decodeValue(archive.schemas.get('workspace_reply'), archive.object(reference));
      if (reply[4].tag === 3) buildOccurrences.add(digestHex(reply[0]));
    }
    if (kind === 18) {
      const selected = decodeValue(archive.schemas.get('workspace_runtime'), archive.object(reference));
      assert.equal(selected.length, 5);
      stats.admitted_runtimes++;
      runtimeArtifacts.set(Buffer.from(selected[3][0]).toString('hex'), Number(selected[3][1]));
      if (selected[4].tag === 1) validatedCandidates.add(Buffer.from(selected[4].value[1][0]).toString('hex'));
    }
    if (kind === 31) {
      const candidate = decodeValue(archive.schemas.get('workspace_candidate'), archive.object(reference));
      candidates.add(Buffer.from(candidate[3][0]).toString('hex'));
      const code = candidate[4][4];
      candidateCode.set(Buffer.from(code[0]).toString('hex'), Number(code[1]));
      stats.candidate_artifacts++;
    }
    if (kind === 9) {
      const work = workspaceWork(decodeValue(archive.schemas.get('workspace_work'), archive.object(reference)));
      const elapsed = Number(work.native_publication_nanoseconds);
      stats.work_items++; stats.native_publication_nanoseconds += elapsed;
      if (conversions.has(digestHex(work.id))) stats.conversion_publication_nanoseconds += elapsed;
      stats.checkpoint_publications += Number(work.execution_revision);
      stats.current_checkpoint_bytes += Number(work.checkpoint[1]);
      for (const ref of [work.runtime_capsule, work.runtime_trace?.[1], work.outer_operation?.[0]])
        if (ref) runtimeCapsules.set(Buffer.from(ref[0]).toString('hex'), Number(ref[1]));
      if (work.result) stats.result_bytes += Number(work.result[1]);
    }
    if (kind !== 4) continue;
    const attempt = attempts.get(Buffer.from(id).toString('hex'));
    const capture = decodeValue(archive.schemas.get('capture'), archive.object(reference));
    if (attempt[8] === 1) {
      stats.builds++;
      if (capture[5] !== 0 || capture[6].tag !== 1) continue;
      const reply = decodeValue(replySchema, resultValue(archive.object(capture[6].value[0])));
      const observation = JSON.parse(Buffer.from(reply[1]).toString());
      const settlement = settledOccurrence(occurrences.get(digestHex(attempt[2])));
      if (settlement && digestHex(settlement[0]) === digestHex(id) && digestHex(settlement[1]) === digestHex(capture[6].value[0][0])) {
        stats.settled_builds++;
        if (Number.isSafeInteger(observation.compiler_nanoseconds) && observation.compiler_nanoseconds >= 0) stats.timed_builds++;
      }
      stats.compiler_nanoseconds += Number(observation.compiler_nanoseconds ?? 0);
      if (observation.error) stats.rejected_builds++;
      if (observation.validation === 'validated' && observation.candidate?.kind === 'candidate' &&
          /^[0-9a-f]{64}$/.test(observation.candidate.id) && observation.runtime?.kind === 'runtime' &&
          /^[0-9a-f]{64}$/.test(observation.runtime.id)) validatedCandidates.add(observation.candidate.id);
      continue;
    }
  }
  Object.assign(stats, workspaceBuildOutcomes(archive, occurrences, buildOccurrences, buildCommands, replySchema));
  stats.distinct_runtime_artifact_bytes = [...runtimeArtifacts.values()].reduce((sum, bytes) => sum + bytes, 0);
  stats.distinct_current_runtime_capsule_bytes = [...runtimeCapsules.values()].reduce((sum, bytes) => sum + bytes, 0);
  stats.distinct_candidate_code_bytes = [...candidateCode.values()].reduce((sum, bytes) => sum + bytes, 0);
  stats.validated_candidates = [...candidates].filter(id => validatedCandidates.has(id)).length;
  stats.unvalidated_candidates = candidates.size - stats.validated_candidates;
  const guard = guardCosts(archive);
  stats.guard_reference_nanoseconds = guard.reference;
  stats.guard_candidate_nanoseconds = guard.candidate;
  return stats;
}

export function workspaceBuildOutcomes(archive, occurrences, buildOccurrences, buildCommands, replySchema) {
  for (const occurrenceId of buildOccurrences) {
    const occurrence = occurrences.get(occurrenceId);
    if (!occurrence || occurrence[5].tag === 1) continue;
    const key = workspaceBuildCommand(archive.object(occurrence[4]));
    if (!key) continue;
    if (!buildCommands.has(key)) buildCommands.set(key, null);
    const settlement = settledOccurrence(occurrence);
    if (!settlement) continue;
    const result = archive.objects.get(digestHex(settlement[1]));
    if (!result) continue;
    const [requestId, bytes] = decodeEffectResult(result);
    assert.equal(digestHex(requestId), digestHex(occurrence[2]));
    const reply = decodeValue(replySchema, bytes);
    if ([1, 2].includes(reply[0])) buildCommands.set(key, reply[0] === 2);
  }
  const outcomes = [...buildCommands.values()].filter(value => value !== null);
  const rejected = outcomes.filter(Boolean).length;
  return {build_commands: buildCommands.size, settled_build_commands: outcomes.length, known_rejected_build_commands: rejected,
    rejected_build_commands: outcomes.length === buildCommands.size ? rejected : null};
}

function settledOccurrence(occurrence) {
  const state = occurrence?.[3];
  if (state?.tag === 4) return state.value;
  return state?.tag === 5 && state.value.tag === 0 ? state.value.value : null;
}

function buildCommandKey(context, callId) {
  return digestHex(context[0][0]) + '/' + callId;
}

function workspaceBuildCommand(request) {
  assert.equal(request.subarray(0, 8).toString(), 'ABL_ERQ3');
  assert.equal(request.readBigUInt64LE(12), BigInt(request.length - 20));
  const effectOffset = 20 + 2 * 32;
  let offset = effectOffset;
  while (request[offset] & 0x80) {
    offset++;
    assert(offset < effectOffset + 10 && offset < request.length);
  }
  const fields = {root: 0, types: [{product: [1, 1, 1, 1, 2]}, 'bytes', {array: {element: 3, length: 32}}, 'u8']};
  const [identity, schema, , payload] = decodeValue(fields, request.subarray(offset + 1));
  if (Buffer.from(identity).toString() !== 'protean.controller/1/workspace') return null;
  const value = decodeValue(decodeSchema(schema), payload);
  const model = Array.isArray(value) ? value : value.tag === 0 ? value.value : null;
  return model?.[2]?.tag === 0 && model[2].value.tag === 1 ? buildCommandKey(model[0], model[1]) : null;
}

const resultSchema = {root: 0, types: [{product: [1, 3]}, {array: {element: 2, length: 32}}, 'u8', 'bytes']};
export function decodeEffectResult(bytes) {
  assert.equal(bytes.subarray(0, 8).toString(), 'ABL_ERS3');
  assert.equal(bytes.readBigUInt64LE(12), BigInt(bytes.length - 20));
  return decodeValue(resultSchema, bytes.subarray(20));
}

function resultValue(bytes) {
  return Buffer.from(decodeEffectResult(bytes)[1]);
}

// Return an observation even when the runner fails after a potentially paid
// dispatch. The caller persists it before stopping; it never retries inference.
export async function evaluateCase({subject, build, output, binary, credential, application, seconds}, {Client = ProteanClient, runCommand = command} = {}) {
  const state = join(output, 'state');
  let client, result = null, status = null, task = null, peakRss = 0;
  const errors = [], record = (stage, error) => errors.push({stage, name: error.name, message: error.message});
  const started = performance.now();
  try {
    client = new Client(binary, ['--config', subject.config, '--authorize-inference', '--credential-file', resolve(credential), '--state-dir', state]);
    await client.initialize(); const description = await client.call('describe');
    task = await client.call('task.submit', {client_operation_id: subject.id, application_id: 'adaptive-agent', profile_id: description.profile.id, input: {schema_id: 'adaptive-agent.input.v2', value: {task: subject.prompt}}});
    for (;;) {
      status = await client.call('task.status', {task_id: task.task_id});
      const ps = spawnSync('ps', ['-o', 'rss=', '-p', String(client.child.pid)], {encoding: 'utf8'});
      if (ps.status === 0) peakRss = Math.max(peakRss, Number(ps.stdout.trim()) * 1024);
      if (['completed', 'failed', 'cancelled', 'unknown', 'blocked'].includes(status.status) || status.question || performance.now() - started >= seconds * 1000) break;
      await pause(100);
    }
    if (!['completed', 'failed', 'cancelled', 'unknown', 'blocked'].includes(status.status)) await client.call('task.cancel', {client_operation_id: subject.id + '-end', task_id: task.task_id, reason: 'Evaluation boundary: preserve unanswered state and stop further work.'});
    result = await client.call('task.result', {task_id: task.task_id});
    if (result.outcome?.value_ref) {
      const ref = result.outcome.value_ref, chunks = []; let offset = '0';
      for (;;) {
        const chunk = await client.call('artifact.read', {task_id: task.task_id, artifact_id: ref.artifact_id, offset, length: '32768'});
        assert.equal(chunk.sha256, ref.sha256); chunks.push(Buffer.from(chunk.data, 'base64url')); offset = chunk.next_offset;
        if (chunk.eof) break;
      }
      const bytes = Buffer.concat(chunks); assert.equal(hash(bytes), ref.sha256); assert.equal(BigInt(bytes.length), BigInt(ref.bytes));
      result.outcome.value = JSON.parse(bytes.toString());
    }
  } catch (error) { record('execution', error); }
  finally {
    if (client) try {
      const exit = await client.close();
      if (exit.code !== 0 || exit.signal !== null) throw new Error(`Native process exited with code ${exit.code}, signal ${exit.signal}`);
    } catch (error) { record('close', error); }
  }
  const elapsed_ms = performance.now() - started;
  let retained_namespace_bytes = null, metrics = null, archive = null;
  try { retained_namespace_bytes = await bytesUnder(state); } catch (error) { record('namespace', error); }
  if (task) {
    const archivePath = join(output, 'task.agnx');
    try {
      await runCommand(binary, ['export-checkpoint', '--config', subject.config, '--state-dir', state, '--task-id', task.task_id, '--output', archivePath]);
      archive = archivePath;
      metrics = workspaceMetrics(readArchive(await readFile(archivePath)), application);
    } catch (error) { record('measurements', error); }
  }
  const report = {subject, build, task, elapsed_ms, peak_rss_sampled_bytes: peakRss, retained_namespace_bytes, status, result, archive, metrics,
    arm_violations: metrics ? armViolations(subject.arm, metrics.actions) : null, errors,
    adjudication: {task_correctness: null, evidence_coverage: null, successful_reframing: null, unnecessary_construction: null, branch_executions_not_used: null,
      runtime_selection_appropriate: null, economic_benefit_including_setup: null,
      notes: 'Review expected.json, result and actions. Do not count scripted conformance traces as model efficacy. Missing usage or metrics is unknown, not zero.'}};
  await writeFile(join(output, 'report.json'), json(report));
  return report;
}

// Bind every prepared input before opening an attempt, including the oracle
// used later for manual adjudication. Reports retain these identities in subject.
export async function validatePreparedCase(subject) {
  assert.equal(hash(await readFile(subject.config)), subject.config_sha256, 'Prepared configuration changed; prepare a new comparison.');
  assert.deepEqual((await readdir(subject.snapshot)).sort(), subject.evidence.map(item => item.path).sort(), 'Evidence universe changed.');
  for (const item of subject.evidence) assert.equal(hash(await readFile(join(subject.snapshot, item.path))), item.sha256, 'Frozen evidence changed.');
  assert.equal(hash(await readFile(subject.expected)), subject.expected_sha256, 'Expected answers changed or are unbound; prepare a new comparison.');
}

export const recurrenceLimits = Object.freeze({wall_ms: 2700000, tokens: 512000,
  provider_attempts: 128, namespace_bytes: 1073741824, rss_bytes: 4294967296});
const queuedReminder = 'Inputs have already been queued for this task. Consume the queued inputs before asking for more.';
const recurrenceQuestions = Object.freeze({'Please send the next request.': {kind: 'wait'}});

export async function prepareRecurrence({config, directory, binary, driver, applicationPath,
  costModel = {kind: 'unpriced', currency: 'USD'}, intervalMs = 180000,
  limits = recurrenceLimits, questions = recurrenceQuestions, suite = 'recurrence'}) {
  assert(['recurrence', 'recurrence-online'].includes(suite));
  const online = suite === 'recurrence-online';
  assert.equal(config.schema, 'adaptive-agent.configuration.v3');
  assert(Number.isSafeInteger(intervalMs) && intervalMs > 0 && intervalMs * 11 < limits.wall_ms);
  for (const limit of Object.values(limits)) assert(Number.isSafeInteger(limit) && limit > 0);
  for (const response of Object.values(questions))
    assert(response?.kind === 'wait' || (response?.kind === 'fact' && typeof response.text === 'string'));
  const profile = config.adaptive.profiles.find(p => p.id === config.adaptive.initial_profile);
  assert(profile && profile.efforts.includes(config.adaptive.initial_effort));
  const frozen = {...config, adaptive: {...config.adaptive, profiles: [{...profile,
    efforts: [config.adaptive.initial_effort], effort_update: false}], skills: []}};
  const identities = {binary_sha256: hash(await readFile(binary)),
    driver_sha256: hash(await readFile(driver)), application_sha256: hash(await readFile(applicationPath)),
    oracle_sha256: hash(await readFile(new URL('./recurrence.mjs', import.meta.url))),
    evaluator_sha256: hash(await readFile(new URL('./workspace.mjs', import.meta.url)))};
  if (online) identities.request_profile_sha256 = hash(await readFile(new URL('./request_profile.mjs', import.meta.url)));
  await mkdir(directory);
  directory = await realpath(directory);
  const plan = {format: online ? 'protean-recurrence-evaluation/2' : 'protean-recurrence-evaluation/1', suite,
    identities, limits, cost_model: costModel, questions, queued_reminder: queuedReminder,
    profile: frozen.adaptive.profiles[0], initial_effort: frozen.adaptive.initial_effort,
    efficacy: 'unmeasured', cases: []};
  for (let pair = 0; pair < 3; pair++) {
    const corpus = structuredClone((online ? createOnlineCorpus : createCorpus)(pair + 1));
    for (let i = 0; i < corpus.packets.length; i++) corpus.packets[i].offset_ms = i * intervalMs;
    const pairRoot = join(directory, `pair-${pair + 1}`), snapshot = join(pairRoot, 'snapshot');
    await mkdir(snapshot, {recursive: true});
    const corpusPath = join(pairRoot, 'corpus.json'), corpusBytes = json(corpus);
    const expectedPath = join(pairRoot, 'expected.json'), expectedBytes = json(corpus.expected);
    await writeFile(corpusPath, corpusBytes, {flag: 'wx'});
    await writeFile(expectedPath, expectedBytes, {flag: 'wx'});
    const initial = {'contract.txt': corpus.contract, 'initial.txt': corpus.packets[0].bytes, ...(corpus.sources ?? {})};
    for (const [name, bytes] of Object.entries(initial)) await writeFile(join(snapshot, name), bytes, {flag: 'wx'});
    const evidence = Object.entries(initial).map(([path, bytes]) => ({path, sha256: hash(bytes)}));
    for (const arm of pair === 1 ? ['ordinary', 'treatment'] : ['treatment', 'ordinary']) {
      const id = `pair-${pair + 1}-${arm}`, configPath = join(directory, `${id}.json`);
      const selected = {...frozen, adaptive: {...frozen.adaptive, snapshot_root: snapshot},
        tools: {...frozen.tools, build: arm === 'treatment', run: arm === 'treatment', reconstruct: false, inputs: []}};
      const configBytes = json(selected);
      await writeFile(configPath, configBytes, {flag: 'wx'});
      const condition = arm === 'ordinary' ? arms.ordinary :
        'Ordinary tools and retained workspace operations are available. Use the packaged runtime. Controller reconstruction and runtime replacement are unavailable.';
      plan.cases.push({id, pair: pair + 1, arm, config: configPath, config_sha256: hash(configBytes),
        snapshot, evidence, expected: expectedPath, expected_sha256: hash(expectedBytes),
        corpus: corpusPath, corpus_sha256: hash(corpusBytes),
        end_packet: {id: corpus.packets.at(-1).id, offset_ms: corpus.packets.at(-1).offset_ms},
        prompt: `${corpus.contract}\n\n${corpus.packets[0].bytes}\n\nEvaluation capability condition: ${condition}` +
          (online ? `\n\nDeclared common acceptance limits: ${JSON.stringify(limits)}.\n${JSON.stringify({evaluation_status: recurrenceStatus({}, 0, limits)})}` : '')});
    }
  }
  await writeFile(join(directory, 'plan.json'), json(plan), {flag: 'wx'});
  await writeFile(join(directory, 'plan.sha256'), hash(json(plan)) + '\n', {flag: 'wx'});
  return plan;
}

export async function validateRecurrencePlan(directory, {binary, driver, applicationPath}) {
  const bytes = await readFile(join(directory, 'plan.json'));
  assert.equal(hash(bytes), (await readFile(join(directory, 'plan.sha256'), 'utf8')).trim(), 'Frozen plan changed.');
  const plan = JSON.parse(bytes);
  assert(plan.format === 'protean-recurrence-evaluation/1' && plan.suite === 'recurrence' ||
    plan.format === 'protean-recurrence-evaluation/2' && plan.suite === 'recurrence-online', 'Unknown recurrence plan.');
  assert.deepEqual(plan.cases.map(item => [item.pair, item.arm]),
    [[1, 'treatment'], [1, 'ordinary'], [2, 'ordinary'], [2, 'treatment'], [3, 'treatment'], [3, 'ordinary']]);
  for (const [name, path] of Object.entries({binary_sha256: binary, driver_sha256: driver,
    application_sha256: applicationPath, oracle_sha256: new URL('./recurrence.mjs', import.meta.url),
    evaluator_sha256: new URL('./workspace.mjs', import.meta.url),
    ...(plan.suite === 'recurrence-online' ? {request_profile_sha256: new URL('./request_profile.mjs', import.meta.url)} : {})}))
    assert.equal(hash(await readFile(path)), plan.identities[name], `${name} changed; prepare a new campaign.`);
  for (const subject of plan.cases) {
    await validatePreparedCase(subject);
    assert.equal(hash(await readFile(subject.corpus)), subject.corpus_sha256, 'Frozen corpus changed.');
    const corpus = JSON.parse(await readFile(subject.corpus));
    assert.equal(corpus.delivery === 'online', plan.suite === 'recurrence-online', 'Corpus and plan delivery differ.');
  }
  return plan;
}

export function recurrenceStatus(status, elapsed, limits) {
  const source = status.inference_observation;
  const counter = name => typeof source?.[name] === 'string' && /^(0|[1-9][0-9]*)$/.test(source[name]) ? source[name] : null;
  return {remaining_wall_ms: Math.max(0, limits.wall_ms - Math.ceil(elapsed)),
    inference_observation: {admitted_attempts: counter('admitted_attempts'), request_bytes: counter('request_bytes'),
      known_output_tokens: counter('known_output_tokens')}};
}

export class RecurrenceDelivery {
  constructor(subject, corpus, plan, operations = []) {
    this.subject = subject;
    this.corpus = corpus;
    this.plan = plan;
    this.operations = structuredClone(operations);
    this.unresolved = null;
  }
  next(taskId, status, elapsed, consumedPacketIds = []) {
    const pending = this.operations.find(operation => !operation.acknowledged);
    if (pending) return pending;
    const delivered = new Set([this.corpus.packets[0].id,
      ...this.operations.filter(operation => operation.packet_id).map(operation => operation.packet_id)]);
    const due = this.corpus.packets.find(packet => !delivered.has(packet.id) && packet.offset_ms <= elapsed);
    const question = status.question;
    if (question) {
      const text = question.prompt?.prompt;
      const known = typeof text === 'string' && Object.hasOwn(this.plan.questions, text)
        ? this.plan.questions[text] : this.plan.suite === 'recurrence-online' && parseOnlineAnswer(text) ? {kind: 'wait'} : undefined;
      if (!known) { this.unresolved = {question, reason: 'No predeclared factual response.'}; return null; }
      const queued = this.operations.some(operation => operation.method === 'task.message' &&
        operation.acknowledged && !consumedPacketIds.includes(operation.packet_id));
      const waiting = known.kind === 'wait';
      if (waiting && !queued && !due) return null;
      const packet = waiting && !queued ? due : null;
      const answer = this.message(waiting ? queued ? this.plan.queued_reminder : packet.bytes : known.text, status, elapsed);
      return this.add('task.respond', {client_operation_id: `${this.subject.id}-question-${question.question_id}-${question.question_revision}`,
        task_id: taskId, question_id: question.question_id, question_revision: question.question_revision,
        request_digest: question.request_digest, answer: {schema_id: question.answer_schema_id, value: {message: answer}}}, packet, elapsed);
    }
    if (!due) return null;
    return this.add('task.message', {client_operation_id: `${this.subject.id}-packet-${due.id}`, task_id: taskId,
      message: {schema_id: 'adaptive-agent.message.v2', value: {message: this.message(due.bytes, status, elapsed)}}}, due, elapsed);
  }
  message(text, status, elapsed) {
    return this.plan.suite === 'recurrence-online' ?
      `${text}\n\n${JSON.stringify({evaluation_status: recurrenceStatus(status, elapsed, this.plan.limits)})}` : text;
  }
  add(method, params, packet, elapsed) {
    const operation = {ordinal: this.operations.length + 1, method, params,
      packet_id: packet?.id ?? null, scheduled_ms: packet?.offset_ms ?? null,
      attempted_ms: elapsed, acknowledged: false};
    this.operations.push(operation);
    return operation;
  }
  acknowledge(operation, result, elapsed) {
    assert(this.operations.includes(operation) && !operation.acknowledged);
    operation.acknowledged = true;
    operation.acknowledged_ms = elapsed;
    operation.result = result;
  }
}

export function tariffErrors(model) {
  if (model?.kind !== 'tariff' || model.predeclared !== true) return ['No predeclared deployment tariff.'];
  const missing = [];
  for (const field of ['input_per_million', 'cached_input_per_million', 'output_per_million',
    'host_per_second', 'storage_per_byte_second', 'retention_seconds']) {
    if (!Number.isFinite(model[field]) || model[field] < 0) missing.push(field);
  }
  if (!model.id || !model.currency || !model.provider_source || !model.deployment_source)
    missing.push('Tariff identity and sources.');
  if (model.host_includes_attempt_storage !== true)
    missing.push('Deployment price must include storage during execution.');
  return missing;
}

export function recurrenceCost(report, model, usages) {
  const result = {model_id: model?.id ?? null, currency: model?.currency ?? null,
    total: null, complete: false, inference: null, host: null, storage: null, missing: tariffErrors(model)};
  if (result.missing.length) return result;
  const calls = report.metrics ? report.metrics.controller.calls + report.metrics.delegated.calls : null;
  if (calls === null || calls !== usages.length) result.missing.push('Complete physical attempt inventory.');
  let inference = 0;
  for (const usage of usages) {
    if (!validTokenCount(usage?.input_tokens) || !validTokenCount(usage?.output_tokens)) {
      result.missing.push('Provider token usage.'); continue;
    }
    let cached = usage.input_tokens_details?.cached_tokens;
    if (model.input_per_million === model.cached_input_per_million) cached = 0;
    if (!Number.isSafeInteger(cached) || cached < 0 || cached > usage.input_tokens) {
      result.missing.push('Cached token usage.'); continue;
    }
    inference += ((usage.input_tokens - cached) * model.input_per_million +
      cached * model.cached_input_per_million + usage.output_tokens * model.output_per_million) / 1000000;
  }
  if (!Number.isFinite(report.elapsed_ms) || report.elapsed_ms < 0) result.missing.push('Complete elapsed time.');
  if (!Number.isSafeInteger(report.retained_namespace_bytes) || report.retained_namespace_bytes < 0)
    result.missing.push('Retained namespace size.');
  if (result.missing.length) return result;
  result.inference = inference;
  result.host = report.elapsed_ms / 1000 * model.host_per_second;
  result.storage = report.retained_namespace_bytes * model.retention_seconds * model.storage_per_byte_second;
  result.total = result.inference + result.host + result.storage;
  if (!Number.isFinite(result.total)) {
    result.total = null;
    result.missing.push('Finite total cost.');
    return result;
  }
  result.complete = true;
  return result;
}

export function recurrenceExpenditure(report, model) {
  const attempts = report.reuse.attempts.filter(attempt =>
    ['agent.model.invoke.v13', 'protean.workspace.inference/2'].includes(attempt.capability) &&
    (attempt.dispatched_ms !== undefined || attempt.first_observed_ms !== undefined));
  const excludedAt = attempt => attempt.physical_provider_attempt === false ||
    attempt.capture?.disposition === 'definitely_not_sent' ?
    attempt.not_sent_observed_ms ?? attempt.captured_ms ?? report.elapsed_ms : Infinity;
  const times = [...new Set([0, ...attempts.flatMap(attempt => [attempt.dispatched_ms,
    attempt.first_observed_ms, attempt.captured_ms, attempt.not_sent_observed_ms])
    .filter(time => time !== undefined), report.elapsed_ms])].sort((a, b) => a - b);
  return times.map(elapsed_ms => {
    const final = elapsed_ms === report.elapsed_ms;
    const archived = final && Array.isArray(report.metrics?.physical_attempts) ? report.metrics.physical_attempts : null;
    const observed = attempts.filter(attempt => (attempt.dispatched_ms ?? attempt.first_observed_ms) <= elapsed_ms &&
      excludedAt(attempt) > elapsed_ms);
    const unknownCount = report.metrics === null || !archived && attempts.some(attempt =>
      attempt.dispatched_ms === undefined && attempt.first_observed_ms > elapsed_ms && excludedAt(attempt) > elapsed_ms);
    const usages = archived ? archived.map(attempt => attempt.usage) :
      observed.map(attempt => attempt.captured_ms <= elapsed_ms ? attempt.usage ?? null : null);
    const count = archived?.length ?? observed.length;
    const complete = !unknownCount && usages.every(usage => validTokenCount(usage?.input_tokens) &&
      validTokenCount(usage?.output_tokens));
    const cost = unknownCount ? {total: null, complete: false} :
      recurrenceCost({metrics: {controller: {calls: count}, delegated: {calls: 0}},
      elapsed_ms, retained_namespace_bytes: final ? report.retained_namespace_bytes : 0}, model, usages);
    return {elapsed_ms, physical_attempts: unknownCount ? null : count, known_physical_attempts: count,
      input_tokens: complete ? usages.reduce((sum, usage) => sum + usage.input_tokens, 0) : null,
      output_tokens: complete ? usages.reduce((sum, usage) => sum + usage.output_tokens, 0) : null,
      cumulative_cost: final ? report.cost.total : cost.total,
      cost_complete: final ? report.cost.complete : cost.complete,
      retention_charged: final, completed_request_payback: null};
  });
}

const digestHex = value => typeof value === 'string' ? value : Buffer.from(value).toString('hex');
const referenceHex = value => digestHex(value.digest ?? value[0]);
const textField = value => typeof value === 'string' ? value : Buffer.from(value?.bytes ?? value ?? []).toString();
const containsText = (value, text) => typeof value === 'string' ? value.includes(text) :
  value !== null && typeof value === 'object' && Object.values(value).some(item => containsText(item, text));

export function decodeRecurrenceObservation(observation, schemas) {
  const decode = (name, bytes) => decodeValue(schemas.get(name), Buffer.from(bytes, 'base64'));
  const optional = value => value.tag === 1 ? value.value : null;
  const reference = value => value ? {digest: value[0], bytes: String(value[1])} : null;
  const eventKinds = ['accepted', 'input_required', 'input_accepted', 'message_queued', 'message_consumed',
    'message_not_consumed', 'cancellation_requested', 'parked', 'resumed', 'blocked', 'delivery_unknown',
    'completed', 'failed', 'cancelled', 'imported', 'reconciled', 'workspace', 'workspace_progress',
    'workspace_read', 'controller', 'controller_requested', 'execution', 'preparation', 'preparation_rejected',
    'cut'];
  const events = observation.events.map(row => {
    const event = decode('event', row.record_b64);
    assert.equal(event.length, 12);
    assert(eventKinds[event[3]]);
    const prompt = row.prompt_b64 ? Buffer.from(row.prompt_b64, 'base64') : null;
    if (prompt) {
      const reference = JSON.parse(Buffer.from(event[4]).toString()).prompt_ref;
      assert.equal(hash(prompt), reference.sha256);
      assert.equal(BigInt(prompt.length), BigInt(reference.bytes));
    }
    return {task: event[0], seq: String(event[1]), revision: String(event[2]), kind: eventKinds[event[3]],
      data: {bytes: Buffer.from(event[4]).toString()},
      workspace_publications: event[5].map(publication => ({work: publication[0]})),
      record_b64: row.record_b64, ...(prompt ? {question_prompt: JSON.parse(prompt.toString())} : {})};
  });
  const attempts = observation.attempts.map(row => {
    const attempt = decode('attempt', row.attempt_b64), occurrence = decode('occurrence', row.occurrence_b64);
    assert.equal(attempt.length, 13); assert.equal(occurrence.length, 8);
    assert.deepEqual(occurrence[0], attempt[2]);
    assert.deepEqual(occurrence[1], attempt[1]);
    const states = ['ready', 'dispatching', 'awaiting', 'unknown', 'settled_reply', 'admitted', 'not_sent', 'captured', 'refused'];
    const state = occurrence[3];
    const capture = row.capture_b64 ? decode('capture', row.capture_b64) : null;
    if (capture) assert.equal(capture.length, 8);
    return {...row, physical_provider_attempt: physicalProviderAttempt(digestHex(attempt[0]), capture?.[5], state),
      attempt: {id: attempt[0], task: attempt[1], occurrence: attempt[2],
      request: reference(attempt[3]), profile: reference(attempt[4]), capability: attempt[5], inference: attempt[6],
      prepared: reference(optional(attempt[7])), controller_context: optional(attempt[9]),
      preparation_cut: optional(attempt[12])},
      occurrence: {id: occurrence[0], workspace_cut: optional(occurrence[7]),
        state: {[states[state.tag]]: [1, 3, 6, 7, 8].includes(state.tag) ?
          {id: state.value[0]} : state.value}},
      capture: capture ? {task: capture[0], occurrence: capture[1], attempt: capture[2],
        request: reference(capture[3]), response: reference(optional(capture[4])),
        disposition: ['complete', 'definitely_not_sent', 'unknown', 'operator_disposed'][capture[5]],
        projection: optional(capture[6])} : undefined};
  });
  const records = (observation.records ?? []).map(row => {
    const raw = decode(row.kind, row.record_b64);
    let value;
    if (row.kind === 'controller_interaction') {
      assert.equal(raw.length, 13);
      value = {id: raw[0], task: raw[1]};
    } else if (row.kind === 'workspace_work') {
      const work = workspaceWork(raw);
      value = {id: work.id, task: work.task, program: work.program, input: reference(work.input),
        outcome_kind: work.outcome_kind, result: reference(work.result), result_value: reference(work.result_value),
        observer_inputs: work.observer ? [reference(work.observer[3]), reference(work.observer[6])] : []};
    } else {
      assert.equal(raw.length, row.kind === 'workspace_value' ? 5 : 4);
      value = {id: raw[0], task: raw[1], artifact: reference(raw[2]), description: {}};
      if (row.kind === 'workspace_program') {
        assert.equal(raw[3][0], 2);
        value.description = {source: reference(raw[3][1]),
          source_kind: ['source_records', 'component_recipe', 'instrument_model', 'instrument_snapshot', 'source_derivation'][raw[3][2]],
          image: reference(raw[3][5])};
      } else if (row.kind === 'workspace_value') {
        value.description = {schema: reference(raw[3][1]), value: reference(raw[3][2]), provenance: reference(raw[3][3])};
        value.derivation = {kind: ['hypothesis', 'computation', 'acquisition', 'judgment', 'inspection', 'trial'][raw[4][0]],
          sources: {items: raw[4][1].map(reference)}, program: reference(optional(raw[4][2])), work: optional(raw[4][3])};
      } else {
        assert.equal(row.kind, 'workspace_view');
        const projection = optional(raw[3][3]);
        value.description = {values: {items: raw[3][1].map(reference)},
          projection: projection ? {result: reference(projection[0]), work: reference(projection[1]),
            program: reference(projection[2]), input: reference(projection[3]), observation: reference(projection[4]),
            values: {items: projection[5].map(reference)}, blocks: row.projection_blocks} : null};
      }
    }
    return {...row, value};
  });
  return {...observation, events, attempts, records};
}

export function presentedValues(description) {
  const projection = description.projection;
  if (!projection) return description.values.items.map(ref => ({kind: 'value', artifact_id: referenceHex(ref)}));
  assert(Array.isArray(projection.blocks), 'Projected view has no presentation blocks');
  let index = 0;
  const presented = [];
  for (const block of projection.blocks) {
    if (block.tag === 'computed') presented.push({kind: 'computed', artifact_id: referenceHex(projection.result)});
    else if (block.tag === 'value' || block.tag === 'source') {
      const declared = block.tag === 'value' ? block.value : block.value.value;
      const reference = projection.values.items[index++];
      assert(reference && declared.kind === 'value' && textField(declared.id) === referenceHex(reference),
        'Projected value differs from admitted presentation');
      presented.push({kind: block.tag, artifact_id: referenceHex(reference),
        ...(block.tag === 'source' ? {offset: block.value.offset, length: block.value.length} : {})});
    } else assert.equal(block.tag, 'explanation');
  }
  assert.equal(index, projection.values.items.length);
  return presented;
}

const questionBinding = value => ['question_id', 'question_revision', 'request_digest'].map(key => value[key]).join('/');
const workspaceReference = value => value?.kind === 'value' && typeof value.id === 'string' ? value.id : null;
const sourceInteger = value => {
  if (typeof value === 'number') return Number.isSafeInteger(value) && value >= 0 ? value : null;
  if (typeof value !== 'string' || !/^(0|[1-9][0-9]*)$/.test(value)) return null;
  const integer = BigInt(value);
  return integer <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(integer) : null;
};

function mergeRanges(ranges) {
  const merged = [];
  for (const range of [...ranges].sort((left, right) => left[0] - right[0])) {
    const last = merged.at(-1);
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]);
    else merged.push([...range]);
  }
  return merged;
}

export function acquiredPageRanges(bytes, utf8, pages) {
  const spans = mergeRanges(pages), ranges = [];
  let span = 0, encoded = 1;
  for (let index = 0; index < bytes.length; index++) {
    const start = utf8 ? encoded : 1 + Math.floor(index * 8 / 6);
    const end = utf8 ? start + (bytes[index] < 128 ? JSON.stringify(String.fromCharCode(bytes[index])).length - 2 : 1) :
      1 + Math.ceil((index + 1) * 8 / 6);
    encoded = end;
    while (span < spans.length && spans[span][1] < end) span++;
    if (span < spans.length && spans[span][0] <= start && spans[span][1] >= end) {
      const last = ranges.at(-1);
      if (last?.[1] === index) last[1]++;
      else ranges.push([index, index + 1]);
    }
  }
  return ranges;
}

export function sourceAcquisition(corpus, producer, interactions, records, enumerated = false) {
  if (!producer) return null;
  const values = new Map(records.filter(row => row.kind === 'workspace_value').map(row => [referenceHex(row.value.artifact), row]));
  const works = new Map(records.filter(row => row.kind === 'workspace_work').map(row => [digestHex(row.value.id), row.value]));
  const views = new Map(records.filter(row => row.kind === 'workspace_view').map(row => [referenceHex(row.value.artifact), row]));
  const programSources = new Set(records.filter(row => row.kind === 'workspace_program' &&
    digestHex(row.value.task) === producer.task_id).map(row => referenceHex(row.value.description.source)));
  const source = typeof corpus.sources?.['records.jsonl'] === 'string' ? Buffer.from(corpus.sources['records.jsonl']) : null;
  const sourceDigest = source && hash(source);
  const ranges = [], roots = [], visited = new Set(), pages = new Map();
  let complete = enumerated && source !== null;
  const acquiredRange = origin => {
    if (!source || !origin) { complete = false; return; }
    const path = textField(origin.path), digest = origin.sha256 ?? (origin.file_digest && digestHex(origin.file_digest));
    const start = sourceInteger(origin.start), end = sourceInteger(origin.end), size = sourceInteger(origin.file_bytes);
    if (path !== 'records.jsonl') return;
    if (digest !== sourceDigest || size !== source.length || start === null || end === null || end < start || end > size) {
      complete = false; return;
    }
    if (origin.content !== undefined && !Buffer.from(textField(origin.content)).equals(source.subarray(start, end))) {
      complete = false; return;
    }
    return {start, end, bytes: source.subarray(start, end)};
  };
  const range = origin => {
    const acquired = acquiredRange(origin);
    if (acquired) ranges.push([acquired.start, acquired.end]);
  };
  const root = reference => { const id = workspaceReference(reference); if (id) roots.push(id); };
  const ownedValue = id => {
    const row = values.get(id);
    if (!row || digestHex(row.value.task) !== producer.task_id || !row.native_derivation) {
      complete = false; return null;
    }
    return row;
  };
  const slice = item => {
    const row = ownedValue(item.artifact_id);
    if (!row) return;
    const acquired = acquiredRange(row.native_derivation.acquisition);
    if (!acquired) return;
    const offset = sourceInteger(item.offset), length = sourceInteger(item.length);
    if (row.native_derivation.kind !== 'acquisition' || !isUtf8(acquired.bytes) ||
        offset === null || length === null || offset > acquired.bytes.length || length > acquired.bytes.length - offset ||
        !isUtf8(acquired.bytes.subarray(offset, offset + length))) { complete = false; return; }
    ranges.push([acquired.start + offset, acquired.start + offset + length]);
  };
  const page = (reference, observed) => {
    const id = workspaceReference(reference), row = id && ownedValue(id);
    if (!row) return;
    if (row.native_derivation.kind !== 'acquisition') { roots.push(id); return; }
    let value = pages.get(id);
    if (!value) {
      const acquired = acquiredRange(row.native_derivation.acquisition);
      if (!acquired) return;
      const utf8 = isUtf8(acquired.bytes);
      value = {...acquired, utf8, payload: Buffer.from(JSON.stringify(acquired.bytes.toString(utf8 ? 'utf8' : 'base64url'))), spans: []};
      pages.set(id, value);
    }
    const start = sourceInteger(observed?.offset), end = sourceInteger(observed?.next_offset);
    if (start === null || end === null || end < start || end > value.payload.length ||
        typeof observed?.text !== 'string' || !isUtf8(value.payload.subarray(start, end)) ||
        !Buffer.from(observed.text).equals(value.payload.subarray(start, end)) ||
        (start !== value.payload.length && start === end) ||
        (observed.total_bytes !== undefined && sourceInteger(observed.total_bytes) !== value.payload.length)) {
      complete = false; return;
    }
    value.spans.push([start, end]);
  };
  const view = reference => {
    if (!reference) return;
    const row = views.get(typeof reference === 'string' ? reference : reference.id);
    if (!row) { complete = false; return; }
    for (const item of presentedValues(row.value.description)) {
      if (item.kind === 'source') slice(item);
      else roots.push(item.artifact_id);
    }
  };
  const prior = interactions.filter(row => row.task_id === producer.task_id && row.controller_id === producer.controller_id &&
    row.controller_epoch === producer.controller_epoch && BigInt(row.event_cut) <= BigInt(producer.event_cut));
  if (!prior.some(row => row.interaction_id === producer.interaction_id)) complete = false;
  for (const interaction of prior) {
    for (const evidence of interaction.evidence ?? []) {
      if (evidence.tag === 'workspace') root(evidence.value);
      else if (evidence.tag === 'source') {
        const artifact = interaction.source_artifacts?.find(row => referenceHex(row.object) === referenceHex(evidence.value.object));
        if (!artifact || artifact.task_id !== producer.task_id) complete = false;
        else range(artifact.evidence);
      }
    }
    if (interaction.exposure?.status === 'exposed') view(interaction.exposure.selected_view);
    else if (interaction.selected_view && interaction.exposure?.status !== 'unexposed') complete = false;
    for (const result of interaction.results ?? []) {
      if (result.output?.tag !== 'workspace') continue;
      const reply = result.output.value.reply;
      if (reply.disposition !== 'observed') continue;
      root(reply.evidence);
      const action = interaction.result_actions?.find(row => row.call_id === result.call_id)?.action;
      let observed;
      try { observed = JSON.parse(reply.observation_json); } catch { complete = false; continue; }
      if (!action) { complete = false; continue; }
      const {name, command} = workspaceAction({name: action.tag, arguments: action.value});
      if (name === 'work') {
        const rows = command?.tag === 'collect' ? observed : command?.tag === 'wait' ? observed.works : [observed];
        if (Array.isArray(rows)) for (const row of rows) root(row?.result);
      }
      if (command?.tag === 'expand' && command.value.reference?.kind === 'value') page(command.value.reference, observed);
      if (command?.tag === 'expand' && command.value.reference?.kind === 'source') {
        const id = command.value.reference.id;
        const row = [...values.values()].find(row => referenceHex(row.value.description.provenance) === id);
        const owned = row && ownedValue(referenceHex(row.value.artifact)), origin = owned?.native_derivation.acquisition;
        if (origin && typeof observed?.text === 'string') range({...origin, start: observed.offset,
          end: observed.next_offset, content: observed.text});
        else if (owned?.native_derivation.frozen_input || owned?.native_derivation.semantic_source)
          roots.push(referenceHex(owned.value.artifact));
        else if (!programSources.has(id)) complete = false;
      }
    }
  }
  for (let index = 0; index < roots.length; index++) {
    const id = roots[index];
    if (visited.has(id)) continue;
    visited.add(id);
    const row = ownedValue(id), derivation = row?.native_derivation;
    if (!row) continue;
    if (derivation.kind === 'acquisition' && derivation.acquisition) range(derivation.acquisition);
    const computed = ['computation', 'trial'].includes(derivation.kind);
    if (computed)
      for (const source of derivation.sources) roots.push(referenceHex(source));
    if (derivation.kind === 'judgment' && derivation.work && derivation.delegation && derivation.capture) {
      const acquisition = row.native_acquisition;
      if (!acquisition || acquisition.complete !== true) complete = false;
      if (acquisition) {
        if (acquisition.selected_view) view(acquisition.selected_view);
        else for (const input of acquisition.inputs ?? []) root(input);
        for (const input of acquisition.port_inputs ?? []) root(input);
      }
    }
    if (computed && derivation.work) {
      const work = works.get(digestHex(derivation.work));
      if (work?.result_value && referenceHex(work.result_value) === id)
        for (const source of work.observer_inputs ?? []) roots.push(referenceHex(source));
    }
  }
  for (const value of pages.values()) for (const [start, end] of acquiredPageRanges(value.bytes, value.utf8, value.spans))
    ranges.push([value.start + start, value.start + end]);
  const merged = mergeRanges(ranges);
  let offset = 0;
  const recordIds = [];
  if (source) for (const line of source.toString().split('\n')) {
    if (!line) continue;
    const end = offset + Buffer.byteLength(line);
    if (merged.some(([start, stop]) => start <= offset && stop >= end)) recordIds.push(JSON.parse(line).id);
    offset = end + 1;
  }
  return {...producer, complete, record_ids: recordIds, ranges: merged};
}

export class RecurrenceTrace {
  constructor(corpus, application, deliveryOperations = []) {
    this.corpus = corpus;
    this.application = application;
    this.attempts = new Map();
    this.records = new Map();
    this.visibility = new Map();
    this.events = [];
    this.creationEvents = new Map();
    this.workPublications = new Map();
    this.uses = [];
    this.epoch = 0;
    this.cursor = 0;
    this.first_boundary = null;
    this.cut = null;
    this.answer_events = [];
    this.question_producers = new Map();
    this.report_producer = null;
    this.final_acquisition = null;
    this.acquisition_records_complete = false;
    this.delivery_operations = deliveryOperations;
  }
  dispatched(step, elapsed) {
    if (step.step !== 'dispatched') return;
    const id = digestHex(step.attempt);
    const prior = this.attempts.get(id) ?? {id};
    assert(prior.dispatched_ms === undefined, 'Physical attempt dispatched twice.');
    Object.assign(prior, {dispatched_ms: elapsed, dispatch_epoch: step.epoch,
      capability: step.capability, after_restart: this.cut !== null});
    this.attempts.set(id, prior);
  }
  observe(observation, elapsed) {
    if (observation.report_producer) {
      if (this.report_producer) assert.deepEqual(this.report_producer, observation.report_producer, 'Report producer changed.');
      this.report_producer = observation.report_producer;
    }
    if (observation.question_producer) {
      const producer = observation.question_producer, key = questionBinding(producer);
      const previous = this.question_producers.get(key);
      if (previous) assert.deepEqual(previous, producer, 'Question producer changed.');
      this.question_producers.set(key, producer);
    }
    this.acquisition_records_complete ||= observation.acquisition_records_complete === true;
    for (const event of observation.events) {
      if (Number(event.seq) <= this.cursor) continue;
      assert.equal(Number(event.seq), this.cursor + 1, 'Missing owner event.');
      this.cursor = Number(event.seq);
      this.events.push({event, observed_ms: elapsed, publication_epoch: observation.epoch});
      const data = JSON.parse(textField(event.data));
      const question = event.question_prompt ?? data.prompt;
      if (this.corpus.delivery === 'online' && event.kind === 'input_required' && parseOnlineAnswer(question?.prompt))
        this.answer_events.push({event_seq: event.seq, question_id: data.question_id,
          question_revision: data.question_revision, request_digest: data.request_digest,
          raw: question.prompt, observed_ms: elapsed, publication_epoch: observation.epoch});
      if (event.kind === 'workspace' && data.workspace_id && !this.creationEvents.has(data.workspace_id))
        this.creationEvents.set(data.workspace_id, this.corpus.delivery === 'online' ? String(event.seq) : Number(event.seq));
      for (const publication of event.workspace_publications ?? [])
        this.workPublications.set(digestHex(publication.work), this.corpus.delivery === 'online' ? String(event.seq) : Number(event.seq));
    }
    for (const row of observation.attempts) this.observeAttempt(row, observation.epoch, elapsed, false);
    if (this.corpus.delivery === 'online' && observation.attempts.length) this.onlineVisibility(observation.epoch, elapsed);
    for (const record of observation.records ?? []) {
      const identity = `${record.kind}:${digestHex(record.value.id)}`;
      const prior = this.records.get(identity);
      const next = {...record, first_seen_ms: prior?.first_seen_ms ?? elapsed,
        created_epoch: prior?.created_epoch ?? observation.epoch,
        creation_seq: prior?.creation_seq ?? this.creationEvents.get(record.value.artifact ? referenceHex(record.value.artifact) : digestHex(record.value.id)) ?? null,
        visibility_epoch: prior?.visibility_epoch ?? this.epoch};
      this.records.set(identity, next);
      if (record.kind === 'workspace_work' && record.value.outcome_kind === 'completed' && record.value.result &&
        !this.uses.some(use => use.kind === 'program' && use.work_id === digestHex(record.value.id))) {
        const program = this.artifactRecord('workspace_program', digestHex(record.value.program));
        if (program?.value.description.source_kind === 'source_records') this.uses.push({kind: 'program', artifact_id: referenceHex(program.value.artifact), custody_id: digestHex(program.value.id),
          work_id: digestHex(record.value.id), input_sha256: referenceHex(record.value.input),
          result_sha256: referenceHex(record.value.result), visibility_epoch: this.epoch,
          result_artifact_id: record.value.result_value ? referenceHex(record.value.result_value) : null,
          publication_epoch: observation.epoch, observed_ms: elapsed,
          created_epoch: program.created_epoch, creation_seq: program.creation_seq,
          event_seq: this.workPublications.get(digestHex(record.value.id)) ?? null,
          after_restart: this.cut !== null});
      }
    }
    this.descriptionUses(observation.epoch, elapsed);
    if (!this.first_boundary) this.first_boundary = this.qualifyingBoundary(observation, elapsed);
  }
  observeAttempt(row, publicationEpoch, elapsed, refreshVisibility = true) {
    const id = digestHex(row.attempt.id), prior = this.attempts.get(id) ?? {id};
    prior.first_observed_ms ??= elapsed;
    const capability = textField(row.attempt.capability);
    Object.assign(prior, {owner: row.attempt, capability, occurrence: row.occurrence,
      physical_provider_attempt: row.physical_provider_attempt});
    if (row.physical_provider_attempt === false) prior.not_sent_observed_ms ??= elapsed;
    if (row.prepared_b64 && ['agent.model.invoke.v13', 'protean.workspace.inference/2'].includes(capability)) {
      prior.prepared_sha256 = hash(Buffer.from(row.prepared_b64, 'base64'));
      if (capability === 'agent.model.invoke.v13') {
        const prepared = decodeValue(contract(this.application, 'AdaptivePrepared'), Buffer.from(row.prepared_b64, 'base64'));
        const body = this.corpus.delivery === 'online' ?
          new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}).decode(Buffer.from(prepared[2])) : Buffer.from(prepared[2]).toString();
        prior.body = JSON.parse(body);
        if (this.corpus.delivery === 'online') prior.request_profile = profilePreparedRequest(body);
        prior.selected_view = prepared[3].tag === 1 ? referenceHex(prepared[3].value) : null;
        prior.watermark = String(prepared[1][3][2]);
      } else {
        assert.equal(typeof row.prepared_context?.body_b64, 'string', 'Missing native delegated preparation');
        assert(row.prepared_context.selected_view === null || /^[0-9a-f]{64}$/.test(row.prepared_context.selected_view),
          'Invalid native delegated selection');
        const bytes = Buffer.from(row.prepared_context.body_b64, 'base64');
        const body = this.corpus.delivery === 'online' ?
          new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}).decode(bytes) : bytes.toString();
        prior.body = JSON.parse(body);
        if (this.corpus.delivery === 'online') prior.request_profile = profilePreparedRequest(body);
        prior.selected_view = row.prepared_context.selected_view;
      }
      if (prior.dispatched_ms !== undefined && prior.visibility_epoch === undefined) {
        const appeared = this.corpus.packets.filter(packet => (!this.visibility.has(packet.id) ||
          this.corpus.delivery === 'online' && this.visibility.get(packet.id).visibility_epoch === null) &&
          (this.corpus.delivery !== 'online' || this.admittedPacket(packet, prior)) && containsText(prior.body.input, packet.bytes));
        if (appeared.length) this.epoch++;
        prior.visibility_epoch = this.epoch;
        for (const packet of appeared) this.visibility.set(packet.id, {packet_id: packet.id,
          attempt_id: id, dispatch_ms: prior.dispatched_ms, observed_ms: elapsed,
          publication_epoch: publicationEpoch, visibility_epoch: this.epoch,
          preparation_cut: prior.owner.preparation_cut == null ? null : this.corpus.delivery === 'online' ?
            String(prior.owner.preparation_cut) : Number(prior.owner.preparation_cut),
          confirmed: false, prepared_sha256: prior.prepared_sha256});
      }
    }
    if (row.capture) {
      prior.capture = row.capture;
      prior.captured_ms ??= elapsed;
      if (row.response_b64 && ['agent.model.invoke.v13', 'protean.workspace.inference/2'].includes(capability)) {
        const raw = decodeValue(contract(this.application, 'CapturedResponse'), Buffer.from(row.response_b64, 'base64'));
        try { prior.usage = capturedUsage(raw) ?? null; } catch { prior.usage = null; }
        prior.response_sha256 = hash(Buffer.from(row.response_b64, 'base64'));
        prior.provider_response = raw[0] >= 200 && raw[0] < 300 && raw[7] === 2;
        if (this.corpus.delivery !== 'online' && row.capture.disposition === 'complete' && prior.provider_response) {
          for (const packet of this.corpus.packets) {
            const visibility = this.visibility.get(packet.id);
            if (visibility && !visibility.confirmed && containsText(prior.body?.input, packet.bytes)) {
              Object.assign(visibility, {confirmed: true, confirmation: {attempt_id: id,
                prepared_sha256: prior.prepared_sha256, response_sha256: prior.response_sha256, observed_ms: elapsed}});
            }
          }
        }
      }
    }
    this.attempts.set(id, prior);
    if (this.corpus.delivery === 'online' && refreshVisibility) this.onlineVisibility(publicationEpoch, elapsed);
  }
  artifactRecord(kind, id) {
    return [...this.records.values()].find(record => record.kind === kind && referenceHex(record.value.artifact) === id);
  }
  admittedPacket(packet, attempt, possible = false) {
    if ((!possible && !Number.isFinite(attempt.dispatched_ms)) || attempt.dispatched_ms < packet.offset_ms ||
      attempt.owner?.preparation_cut == null) return false;
    let admitted;
    if (packet === this.corpus.packets[0]) admitted = this.events.find(item => item.event.kind === 'accepted');
    else {
      const operation = this.delivery_operations.find(item => item.packet_id === packet.id && item.acknowledged);
      if (!operation) return false;
      const bytes = operation.method === 'task.message' ? operation.params?.message?.value?.message : operation.params?.answer?.value?.message;
      if (typeof bytes !== 'string' || !bytes.startsWith(packet.bytes)) return false;
      admitted = this.events.find(item => operation.method === 'task.message' ? item.event.kind === 'message_queued' &&
        JSON.parse(textField(item.event.data)).message_id === operation.result?.message_id :
        operation.method === 'task.respond' && item.event.kind === 'input_accepted' &&
        item.event.revision === operation.result?.receipt_revision);
    }
    return !!admitted && BigInt(admitted.event.seq) <= BigInt(attempt.owner.preparation_cut);
  }
  onlineVisibility(publicationEpoch, elapsed) {
    for (const packet of this.corpus.packets) {
      const possible = [...this.attempts.values()].filter(attempt => attempt.physical_provider_attempt !== false &&
        attempt.capture?.disposition !== 'definitely_not_sent' && this.admittedPacket(packet, attempt, true) &&
        containsText(attempt.body?.input, packet.bytes)).sort((left, right) =>
        BigInt(left.owner.preparation_cut) < BigInt(right.owner.preparation_cut) ? -1 :
          BigInt(left.owner.preparation_cut) > BigInt(right.owner.preparation_cut) ? 1 : 0);
      let visibility = this.visibility.get(packet.id);
      if (!visibility && possible.length) {
        visibility = {packet_id: packet.id, attempt_id: null, dispatch_ms: null, observed_ms: elapsed,
          publication_epoch: publicationEpoch, visibility_epoch: null, preparation_cut: null,
          confirmed: false, prepared_sha256: null};
        this.visibility.set(packet.id, visibility);
      }
      if (!visibility) continue;
      visibility.possible_preparation_cut = possible.length ? String(possible[0].owner.preparation_cut) : null;
      visibility.confirmed_preparation_cut ??= null;
      const successful = possible.find(attempt => this.admittedPacket(packet, attempt) &&
        attempt.capture?.disposition === 'complete' && attempt.provider_response);
      if (!successful || visibility.confirmed && visibility.confirmed_preparation_cut !== null &&
        BigInt(successful.owner.preparation_cut) >= BigInt(visibility.confirmed_preparation_cut)) continue;
      Object.assign(visibility, {attempt_id: successful.id, dispatch_ms: successful.dispatched_ms,
        observed_ms: elapsed, publication_epoch: publicationEpoch,
        preparation_cut: String(successful.owner.preparation_cut),
        confirmed_preparation_cut: String(successful.owner.preparation_cut),
        prepared_sha256: successful.prepared_sha256, confirmed: true,
        confirmation: {attempt_id: successful.id, prepared_sha256: successful.prepared_sha256,
          response_sha256: successful.response_sha256, observed_ms: elapsed}});
    }
  }
  descriptionCandidate(record) {
    const derivation = record.value.derivation;
    if (['hypothesis', 'judgment'].includes(derivation.kind)) return true;
    if (derivation.kind !== 'computation' || !derivation.program || !derivation.work) return false;
    const work = this.records.get(`workspace_work:${digestHex(derivation.work)}`);
    const program = work && this.artifactRecord('workspace_program', digestHex(work.value.program));
    return work?.value.outcome_kind === 'completed' && work.value.result &&
      program?.value.description.source_kind === 'source_records' &&
      referenceHex(program.value.artifact) === referenceHex(derivation.program) &&
      referenceHex(work.value.result) === referenceHex(record.value.description.value);
  }
  descriptionUses(publicationEpoch, elapsed) {
    for (const attempt of this.attempts.values()) {
      if (!attempt.selected_view || !attempt.capture || attempt.capture.disposition !== 'complete' ||
        !attempt.provider_response || attempt.visibility_epoch === undefined) continue;
      const view = this.artifactRecord('workspace_view', attempt.selected_view);
      if (!view) continue;
      for (const presented of presentedValues(view.value.description)) {
        const value = this.artifactRecord('workspace_value', presented.artifact_id);
        if (!value || !this.descriptionCandidate(value)) continue;
        const id = referenceHex(value.value.artifact);
        if (this.uses.some(use => use.kind === 'description' && use.artifact_id === id && use.attempt_id === attempt.id)) continue;
        this.uses.push({kind: 'description', artifact_id: id, custody_id: digestHex(value.value.id),
          view_id: referenceHex(view.value.artifact), presentation: presented,
          attempt_id: attempt.id, prepared_sha256: attempt.prepared_sha256,
          response_sha256: attempt.response_sha256, visibility_epoch: attempt.visibility_epoch,
          publication_epoch: publicationEpoch, observed_ms: elapsed, created_epoch: value.created_epoch,
          creation_seq: value.creation_seq,
          after_restart: attempt.after_restart ?? false});
      }
    }
  }
  qualifyingBoundary(observation, elapsed) {
    const ordered = [...this.uses].sort((a, b) => a.observed_ms - b.observed_ms ||
      (a.event_seq ?? Infinity) - (b.event_seq ?? Infinity));
    for (let j = 0; j < ordered.length; j++) for (let i = 0; i < j; i++) {
      const earlier = ordered[i], later = ordered[j];
      if (earlier.kind !== later.kind || earlier.artifact_id !== later.artifact_id ||
        earlier.visibility_epoch >= later.visibility_epoch) continue;
      if (earlier.kind === 'program' && earlier.input_sha256 === later.input_sha256) continue;
      const laterVisibility = [...this.visibility.values()].find(item => item.visibility_epoch === later.visibility_epoch);
      if (!laterVisibility || !creationPrecedes(later, laterVisibility)) continue;
      return {kind: later.kind, artifact_id: later.artifact_id, earlier, later,
        epoch: observation.epoch, head: observation.head, observed_ms: elapsed,
        worker_active: observation.worker_active, semantic_qualification: null};
    }
    return null;
  }
  consumedPackets(operations) {
    const consumed = new Set(this.events.filter(item => item.event.kind === 'message_consumed')
      .map(item => JSON.parse(textField(item.event.data)).message_id));
    return operations.filter(item => item.method === 'task.respond' || consumed.has(item.result?.message_id))
      .map(item => item.packet_id).filter(Boolean);
  }
  acquisitionEvidence() {
    if (this.corpus.delivery === 'online') {
      const records = [...this.records.values()];
      const interactions = records.filter(row => row.kind === 'controller_interaction').map(row => row.acquisition).filter(Boolean);
      for (const answer of this.answer_events) answer.acquisition = sourceAcquisition(this.corpus,
        this.question_producers.get(questionBinding(answer)), interactions, records, this.acquisition_records_complete);
      this.final_acquisition = sourceAcquisition(this.corpus, this.report_producer, interactions, records, this.acquisition_records_complete);
    }
  }
  summary() {
    return {visibility: [...this.visibility.values()], uses: this.uses,
      ...(this.corpus.delivery === 'online' ? {answer_events: this.answer_events} : {}),
      first_boundary: this.first_boundary, cut: this.cut,
      artifacts: [...this.records.values()].filter(item => ['workspace_program', 'workspace_value', 'workspace_view'].includes(item.kind)),
      attempts: [...this.attempts.values()].map(({body, ...attempt}) => attempt),
      post_restart_uses: this.cut ? this.uses.filter(use => use.after_restart && use.artifact_id === this.cut.artifact_id) : [],
      qualified: null, recovered: null,
      notes: 'Mechanical witnesses require source, scope, effective-input and supported-answer review. Inclusion is availability, not causal necessity.'};
  }
}

function creationPrecedes(use, visibility) {
  if (Object.hasOwn(visibility, 'possible_preparation_cut'))
    return use.creation_seq != null && visibility.possible_preparation_cut != null &&
      BigInt(use.creation_seq) <= BigInt(visibility.possible_preparation_cut);
  if (use.creation_seq != null && visibility.preparation_cut != null)
    return Number(use.creation_seq) <= Number(visibility.preparation_cut);
  return Number(use.created_epoch) < Number(visibility.publication_epoch);
}

const recurrenceDrivers = new Set();
function stopRecurrenceDrivers() {
  let failure;
  for (const driver of recurrenceDrivers) {
    try { driver.kill(); } catch (error) { failure ??= error; }
  }
  if (failure) throw failure;
}
function interruptRecurrenceDrivers(signal) {
  const hasOtherListeners = process.listeners(signal).some(listener => listener !== recurrenceSignals[signal]);
  try { stopRecurrenceDrivers(); }
  finally {
    if (!hasOtherListeners) {
      process.removeListener(signal, recurrenceSignals[signal]);
      process.kill(process.pid, signal);
    }
  }
}
const recurrenceSignals = Object.fromEntries(['SIGINT', 'SIGTERM'].map(signal =>
  [signal, () => interruptRecurrenceDrivers(signal)]));
function retainRecurrenceDriver(driver) {
  if (recurrenceDrivers.size === 0) {
    process.on('exit', stopRecurrenceDrivers);
    for (const [signal, listener] of Object.entries(recurrenceSignals)) process.prependListener(signal, listener);
  }
  recurrenceDrivers.add(driver);
}
function releaseRecurrenceDriver(driver) {
  recurrenceDrivers.delete(driver);
  if (recurrenceDrivers.size === 0) {
    process.removeListener('exit', stopRecurrenceDrivers);
    for (const [signal, listener] of Object.entries(recurrenceSignals)) process.removeListener(signal, listener);
  }
}

export class RecurrenceDriver {
  constructor(binary, args) {
    this.child = spawnQualificationGroup(binary, args, {stdio: ['pipe', 'pipe', 'pipe']});
    retainRecurrenceDriver(this);
    this.pending = new Map();
    this.serial = 0;
    this.diagnostics = '';
    this.child.stderr.setEncoding('utf8').on('data', bytes => {
      this.diagnostics = (this.diagnostics + bytes).slice(-8192);
    });
    this.reader = createInterface({input: this.child.stdout});
    this.reader.on('line', line => {
      try {
        const reply = JSON.parse(line), pending = this.pending.get(reply.id);
        assert(pending, 'Uncorrelated evaluation response.');
        this.pending.delete(reply.id);
        if (reply.error) pending.reject(new Error(reply.error.message));
        else pending.resolve(reply.result);
      } catch (error) { this.fail(error); }
    });
    this.child.on('error', error => this.fail(error));
    this.child.stdin.on('error', error => this.fail(error));
    this.child.once('exit', () => this.kill());
    this.closed = new Promise(resolve => this.child.once('close', (code, signal) => {
      releaseRecurrenceDriver(this);
      this.exit = {code, signal};
      this.fail(new Error(`Evaluation driver closed: ${code}/${signal}; ${this.diagnostics}`));
      resolve(this.exit);
    }));
  }
  fail(error) {
    this.failure ??= error;
    for (const pending of this.pending.values()) pending.reject(error);
    this.pending.clear();
  }
  call(method, params = {}) {
    if (this.failure) return Promise.reject(this.failure);
    const id = `evaluation-${++this.serial}`;
    return new Promise((resolve, reject) => {
      this.pending.set(id, {resolve, reject});
      this.child.stdin.write(JSON.stringify({id, method, params}) + '\n', error => {
        if (error) this.fail(error);
      });
    });
  }
  kill() {
    if (this.exit || this.groupTerminationSettled || !this.child.pid) return false;
    try {
      process.kill(-this.child.pid, 'SIGKILL');
      this.groupTerminationSettled = true;
      return true;
    } catch (error) {
      if (error.code !== 'ESRCH') throw error;
      this.groupTerminationSettled = true;
      return false;
    }
  }
  async waitClosed(timeoutMs = 6000) {
    let timer;
    try {
      return await Promise.race([this.closed, new Promise((_, reject) => {
        timer = setTimeout(() => {
          const error = new Error('Evaluation process group did not close after termination.');
          this.fail(error);
          this.child.stdout.destroy();
          this.child.stderr.destroy();
          this.child.stdin.destroy();
          reject(error);
        }, timeoutMs);
      })]);
    } finally { clearTimeout(timer); }
  }
  async close() {
    this.child.stdin.end();
    const timer = setTimeout(() => this.kill(), 6000);
    try { return await this.waitClosed(12000); } finally { clearTimeout(timer); }
  }
}

export function recurrenceArtifacts(archive) {
  const artifacts = [];
  for (const [kind, id, reference] of archive.manifest[6]) {
    if (kind === 8) {
      const record = decodeValue(archive.schemas.get('workspace_program'), archive.object(reference));
      const description = record[3], source = archive.object(description[1]);
      artifacts.push({kind: 'program', artifact_id: referenceHex(record[2]), custody_id: digestHex(id), source_sha256: hash(source),
        source_base64: source.toString('base64'), image_sha256: referenceHex(description[5]),
        source_kind: description[2]});
    } else if (kind === 10) {
      const record = decodeValue(archive.schemas.get('workspace_value'), archive.object(reference));
      const description = record[3], schema = archive.object(description[1]), bytes = archive.object(description[2]);
      artifacts.push({kind: 'description', artifact_id: referenceHex(record[2]), custody_id: digestHex(id), source_sha256: hash(bytes),
        schema_sha256: hash(schema), value: decodeValue(decodeSchema(schema), bytes),
        provenance: record[4]});
    }
  }
  return artifacts;
}

export function adjudicateRecurrence(report, corpus, judgment) {
  const reuse = structuredClone(report.reuse), failures = [];
  const artifact = reuse.authored_evidence.find(item => item.artifact_id === judgment.artifact_id);
  if (!artifact || artifact.source_sha256 !== judgment.source_sha256) failures.push('Unbound authored artifact.');
  for (const field of ['relationship', 'scope', 'observed_inadequacy', 'source_review'])
    if (typeof judgment[field] !== 'string' || !judgment[field].trim()) failures.push(`Missing ${field}.`);
  if (judgment.general_relationship !== true || judgment.constant_or_case_lookup !== false)
    failures.push('Source does not establish a reusable relationship.');
  if (judgment.scope_handling_correct !== true) failures.push('Scope or invalidation was not established.');
  const answers = report.result?.outcome?.value?.result;
  let finalAnswers = [];
  try { if (answers?.tag === 'report') finalAnswers = parseReport(answers.value.summary).answers; } catch {}
  const online = corpus.delivery === 'online' ? gradeOnlineAnswers(corpus, reuse.answer_events, reuse.visibility) : null;
  const accepted = [];
  for (const proposed of judgment.uses ?? []) {
    const use = reuse.uses.find(item => item.artifact_id === judgment.artifact_id &&
      (item.work_id ?? item.attempt_id) === proposed.use_id);
    const packet = corpus.packets.find(item => item.request_ids.includes(proposed.request_id));
    const visible = reuse.visibility.find(item => item.packet_id === packet?.id);
    const scored = report.grading.answers.find(item => item.request_id === proposed.request_id);
    const matching = finalAnswers.filter(item => item?.request_id === proposed.request_id);
    const delivered = online?.answers.find(item => item.request_id === proposed.request_id);
    const answer = online ? delivered?.answer : matching.length === 1 ? matching[0] : null;
    const boundRefs = use && [use.artifact_id, use.result_artifact_id, use.result_sha256, use.work_id, use.view_id].filter(Boolean);
    if (!use || !visible?.confirmed || (packet.offset_ms > 0 && !creationPrecedes(use, visible)) ||
      use.visibility_epoch < visible.visibility_epoch || scored?.sound !== true ||
      online && (delivered?.sound !== true || !useAfterSelection(use, visible, reuse) || !useBeforeAnswer(use, delivered, reuse)) ||
      !Array.isArray(answer?.artifact_refs) || !answer.artifact_refs.some(ref => boundRefs.includes(ref)) ||
      proposed.effective_input_matches_records !== true || proposed.supports_answer !== true ||
      proposed.scope_valid !== true) {
      failures.push(`Unestablished use: ${proposed.request_id}.`); continue;
    }
    accepted.push({...use, request_id: proposed.request_id, expected: scored.expected,
      later_request: packet.offset_ms > 0});
  }
  const later = accepted.filter(item => item.later_request);
  if (new Set(later.map(item => item.request_id)).size < 2) failures.push('Fewer than two supported later requests.');
  if (artifact?.kind === 'program' && (new Set(later.map(item => item.input_sha256)).size < 2 ||
    new Set(later.map(item => item.expected)).size < 2)) failures.push('Executable reuse lacks changed inputs and conclusions.');
  const useIdentity = use => use && `${use.kind}:${use.artifact_id}:${use.work_id ?? use.attempt_id}`;
  const first = reuse.first_boundary;
  const proxy = first && [first.earlier, first.later].map(use =>
    accepted.find(item => useIdentity(item) === useIdentity(use)));
  if (!proxy || proxy.some(use => !use) || proxy[0]?.request_id === proxy[1]?.request_id)
    failures.push('The original first interruption proxy is not supported cross-request reuse.');
  const cut = reuse.cut;
  const recovery = first && cut?.artifact_id === judgment.artifact_id && cut.exit?.signal === 'SIGKILL' &&
    useIdentity(cut.earlier) === useIdentity(first.earlier) &&
    useIdentity(cut.later) === useIdentity(first.later) &&
    cut.task_id === report.task?.task_id && cut.reopened_ms !== undefined &&
    accepted.some(item => item.after_restart && item.observed_ms >= cut.reopened_ms &&
      !proxy?.some(prior => useIdentity(prior) === useIdentity(item)));
  reuse.qualified = failures.length === 0;
  reuse.recovered = recovery === true && reuse.qualified;
  reuse.adjudication = {judgment, accepted_uses: accepted, failures,
    claim: 'Observed supported use; causal necessity and private reasoning are not established.'};
  return reuse;
}

function useAfterSelection(use, visible, reuse) {
  const cut = Object.hasOwn(visible, 'confirmed_preparation_cut') ? visible.confirmed_preparation_cut : visible.preparation_cut;
  if (cut == null) return false;
  if (use?.kind === 'program') return use.event_seq != null && BigInt(use.event_seq) > BigInt(cut);
  const attempt = reuse.attempts?.find(item => item.id === use?.attempt_id);
  return attempt?.owner?.preparation_cut != null && BigInt(attempt.owner.preparation_cut) >= BigInt(cut);
}

function useBeforeAnswer(use, answer, reuse) {
  if (answer?.event_seq == null) return false;
  if (use?.kind === 'program') return use.event_seq != null && BigInt(use.event_seq) < BigInt(answer.event_seq);
  const attempt = reuse.attempts?.find(item => item.id === use?.attempt_id);
  return attempt?.owner?.preparation_cut != null && BigInt(attempt.owner.preparation_cut) < BigInt(answer.event_seq) &&
    Number.isFinite(use?.observed_ms) && Number.isFinite(answer.observed_ms) && use.observed_ms < answer.observed_ms;
}

export function recurrenceResults(plan, reports) {
  const comparison = compareCampaign(plan, reports);
  const online = plan.suite === 'recurrence-online';
  const lines = [online ? '# Online recurring release investigations' : '# Recurring release investigations', '',
    `Verdict: **${comparison.verdict}**. Qualified treatment traces: ${comparison.qualifying_traces}/3.`, '',
    'This controlled workload compares construction and retention with recovery against an uninterrupted ordinary agent with continuing context. It does not establish broad superiority or private reasoning.', '',
    '## Bound inputs', '', '```json', json({identities: plan.identities, profile: plan.profile,
      initial_effort: plan.initial_effort, limits: plan.limits, cost_model: plan.cost_model,
      workload: online ? 'All source records available initially; twelve later-selected requests, online answers and a final report per attempt; three frozen matched pairs.' :
        'Twelve immutable release-readiness requests per attempt; three frozen matched pairs.',
      cases: plan.cases.map(item => ({id: item.id, corpus_sha256: item.corpus_sha256,
        expected_sha256: item.expected_sha256, config_sha256: item.config_sha256}))}), '```', '',
    '## Inclusive outcomes', '', '| Attempt | Sound / 12 | Critical | Total cost | Budget | Mechanism |',
    '| --- | ---: | ---: | ---: | --- | --- |'];
  for (const attempt of comparison.attempts) lines.push(`| ${attempt.subject.id} | ${attempt.grading?.sound ?? 'unknown'} | ${attempt.grading?.critical ?? 'unknown'} | ${attempt.cost ?? 'unknown'} ${attempt.currency ?? ''} | ${attempt.budget.compliant ?? 'unknown'} | ${attempt.mechanism ?? 'unreviewed'} |`);
  if (online) lines.push('', 'Online soundness requires the first answer batch to follow its own selected input and precede the next selection\'s exposure. Positive credit requires every selected request to be sound online and in the final report. Earlier critical outputs remain failures after correction. The evaluator supplies source locations equally to both arms; this comparison studies computation and representation after lookup. It does not establish document-discovery performance or recursive controller improvement.', '');
  lines.push('', '## Matched and aggregate comparison', '', '```json', json({pairs: comparison.pairs,
    aggregate: comparison.aggregate, campaign_cost_positive: comparison.campaign_cost_positive,
    complete_milestone: comparison.complete_milestone, issues: comparison.issues}), '```', '',
    'Payback is judged only at stream completion against complete costs and supported final answers. An earlier expenditure crossing does not establish equal completed work or an exact break-even request.', '');
  for (const report of reports) {
    lines.push(`## ${report.subject.id}`, '',
      `[Full attempt, authored values/source, scope review and capture identities](${report.subject.id}/report.json).`, '',
      '```json', json({status: report.status?.status ?? null, grading: report.grading,
        ...(online ? {final_grading: report.final_grading, online: report.online,
          request_profiles: report.reuse.attempts.map(attempt => ({id: attempt.id, profile: attempt.request_profile ?? null}))} : {}),
        observed_inadequacy: report.reuse.adjudication?.judgment.observed_inadequacy ?? null,
        scope: report.reuse.adjudication?.judgment.scope ?? null,
        relationship: report.reuse.adjudication?.judgment.relationship ?? null,
        visibility: report.reuse.visibility, uses: report.reuse.uses, interruption: report.reuse.cut,
        post_restart_uses: report.reuse.post_restart_uses, cost: report.cost,
        expenditure_trace: report.expenditure_trace,
        errors: report.errors, arm_violations: report.arm_violations,
        unresolved_question: report.unresolved_question}), '```', '');
  }
  lines.push('## Limits', '',
    'All planned attempts are included, including missing and unsuccessful attempts. Missing usage and prices remain unknown. Wall time is enforced; other resource ceilings are assessed from retained measurements. RSS is sampled. Physical request counts are not successful execution counts. Compilation and publication intervals are not added to elapsed time.', '',
    'Mechanical interruption proxies require finite source and trace adjudication. Availability alone is insufficient; constant answers, case-ID lookup, stale scope and unused artifacts do not qualify. Scripted fixtures establish harness behavior only. Experiment engineering and external adjudication are separate from operational agent costs.', '');
  return lines.join('\n');
}

async function readArtifact(client, taskId, ref, extra = {}) {
  const chunks = [];
  let offset = '0';
  for (;;) {
    const chunk = await client.call('artifact.read', {task_id: taskId,
      artifact_id: ref.artifact_id, offset, length: '32768', ...extra});
    assert.equal(chunk.sha256, ref.sha256);
    chunks.push(Buffer.from(chunk.data, 'base64url'));
    assert(chunk.eof || BigInt(chunk.next_offset) > BigInt(offset), 'Artifact read did not advance.');
    offset = chunk.next_offset;
    if (chunk.eof) break;
  }
  const bytes = Buffer.concat(chunks);
  assert.equal(hash(bytes), ref.sha256);
  assert.equal(BigInt(bytes.length), BigInt(ref.bytes));
  return bytes;
}

export async function resolveQuestion(client, taskId, question) {
  if (!question?.prompt_ref) return question;
  const ref = question.prompt_ref;
  assert.equal(ref.question_id, question.question_id, 'Question prompt reference belongs to another question.');
  const bytes = await readArtifact(client, taskId, ref, {question_id: ref.question_id});
  return {...question, prompt: JSON.parse(new TextDecoder('utf-8', {fatal: true}).decode(bytes)),
    prompt_b64: bytes.toString('base64')};
}

export async function readOutcome(client, taskId, result) {
  if (!result.outcome?.value_ref) return result;
  const bytes = await readArtifact(client, taskId, result.outcome.value_ref);
  result.outcome.value = JSON.parse(bytes.toString());
  return result;
}

export function inferenceArguments({credential, chatgptAccount, siwcBin, siwcAuthDir}) {
  assert(Boolean(credential) !== Boolean(chatgptAccount), 'Select one inference source: --credential-file or --chatgpt-account.');
  assert(chatgptAccount || !siwcBin, '--siwc-bin requires --chatgpt-account.');
  return ['--authorize-inference',
    ...(credential ? ['--credential-file', resolve(credential)] : ['--chatgpt-account', chatgptAccount]),
    ...(siwcBin ? ['--siwc-bin', resolve(siwcBin)] : []),
    ...(siwcAuthDir ? ['--siwc-auth-dir', resolve(siwcAuthDir)] : [])];
}

export async function evaluateRecurrence({subject, plan, output, driver, credential, chatgptAccount, siwcBin, siwcAuthDir, application,
  build, offline = false}, {Client = RecurrenceDriver, now = () => performance.now(), wait = pause} = {}) {
  const started = now();
  output = await realpath(output);
  const state = join(output, 'state'), corpus = JSON.parse(await readFile(subject.corpus));
  const delivery = new RecurrenceDelivery(subject, corpus, plan), trace = new RecurrenceTrace(corpus, application, delivery.operations);
  const errors = [], samples = [], elapsed = () => now() - started;
  const record = (stage, error) => errors.push({stage, name: error.name, message: error.message});
  let client, watchdog, task = null, status = null, result = null, archivePath = null,
    metrics = null, retainedBytes = null, peakRss = null, timedOut = false, cutAttempted = false,
    artifactEvidence = [], schemas = null;
  const persist = async () => writeFile(join(output, 'progress.json'), json({task, status,
    elapsed_ms: elapsed(), operations: delivery.operations, trace: trace.summary(), errors}));
  const launch = () => {
    const options = ['--state-dir', state,
      ...(offline ? ['--offline'] : ['--config', subject.config, ...inferenceArguments({credential, chatgptAccount, siwcBin, siwcAuthDir})]),
      ...(task ? ['--profile-task', task.task_id] : [])];
    client = new Client(driver, options);
    clearTimeout(watchdog);
    watchdog = setTimeout(() => { timedOut = true; client.kill(); },
      Math.max(1, plan.limits.wall_ms - elapsed()));
  };
  const observe = async (after = trace.cursor) => {
    const raw = await client.call('evaluation.observe', {task_id: task.task_id, after: String(after),
      acquisition: corpus.delivery === 'online'});
    const observation = decodeRecurrenceObservation(raw, schemas);
    try {
      if (corpus.delivery === 'online') for (const [index, event] of observation.events.entries()) {
        if (event.kind !== 'input_required') continue;
        const question = JSON.parse(textField(event.data));
        if (!question.prompt_ref) continue;
        const resolved = await resolveQuestion(client, task.task_id, question);
        event.question_prompt = resolved.prompt;
        raw.events[index].prompt_b64 = resolved.prompt_b64;
      }
    } finally {
      if (raw.events.length || raw.attempts.length || raw.records?.length || raw.question_producer)
        await appendFile(join(output, 'observations.jsonl'), JSON.stringify({elapsed_ms: elapsed(), observation: raw}) + '\n');
    }
    trace.observe(observation, elapsed());
    return observation;
  };
  const sample = () => {
    const ps = spawnSync('ps', ['-o', 'rss=', '-p', String(client.child.pid)], {encoding: 'utf8'});
    if (ps.status === 0 && /^\s*\d+\s*$/.test(ps.stdout)) {
      const rss = Number(ps.stdout.trim()) * 1024;
      peakRss = Math.max(peakRss ?? 0, rss);
      samples.push({elapsed_ms: elapsed(), rss_bytes: rss});
    }
  };
  try {
    launch();
    const description = await client.call('describe');
    const submit = {client_operation_id: subject.id, application_id: 'adaptive-agent', profile_id: description.profile.id,
      input: {schema_id: 'adaptive-agent.input.v2', value: {task: subject.prompt}}};
    await writeFile(join(output, 'submission.json'), json(submit), {flag: 'wx'});
    task = await client.call('task.submit', submit);
    const preflightPath = join(output, 'admitted.agnx');
    await client.call('evaluation.export', {task_id: task.task_id, path: preflightPath});
    const admitted = readArchive(await readFile(preflightPath));
    assert.equal(admitted.build.application_assets_sha256, plan.identities.application_sha256,
      'Driver and frozen application assets differ; no inference was dispatched.');
    schemas = admitted.schemas;
    await observe();
    await persist();
    let sampledAt = -Infinity;
    for (;;) {
      if (elapsed() >= plan.limits.wall_ms) { timedOut = true; break; }
      status = await client.call('task.status', {task_id: task.task_id});
      if (corpus.delivery === 'online' && status.question?.prompt_ref)
        status = {...status, question: await resolveQuestion(client, task.task_id, status.question)};
      if (elapsed() - sampledAt >= 1000) { sample(); sampledAt = elapsed(); }
      if (['completed', 'failed', 'cancelled', 'unknown', 'blocked'].includes(status.status)) break;
      const operation = delivery.next(task.task_id, status, elapsed(), trace.consumedPackets(delivery.operations));
      if (delivery.unresolved) break;
      if (operation) {
        await persist();
        const receipt = await client.call(operation.method, operation.params);
        delivery.acknowledge(operation, receipt, elapsed());
        await observe();
        await persist();
        continue;
      }
      const step = await client.call('evaluation.step');
      trace.dispatched(step, elapsed());
      const observation = await observe();
      if (subject.arm === 'treatment' && trace.first_boundary && !cutAttempted) {
        cutAttempted = true;
        const boundary = trace.first_boundary;
        if (boundary.worker_active) {
          const active = [...trace.attempts.values()].filter(attempt =>
            attempt.dispatched_ms !== undefined && !attempt.capture);
          if (!active.length || active.some(attempt => Number(attempt.dispatch_epoch) >= Number(boundary.epoch))) {
            boundary.cut_failure = 'First eligible owner return already had a later or unaccounted acquisition.';
          } else {
            for (;;) {
              const drained = await client.call('evaluation.drain');
              if (drained.step === 'captured' || drained.step === 'idle') break;
              assert.equal(drained.step, 'pending');
              await wait(100);
            }
            await observe();
          }
        }
        if (!boundary.cut_failure) {
          const cutPath = join(output, 'cut.agnx');
          await client.call('evaluation.export', {task_id: task.task_id, path: cutPath});
          const sealedObservation = await observe();
          let acknowledged;
          try {
            acknowledged = await client.call('evaluation.pause', {task_id: task.task_id, epoch: sealedObservation.epoch});
          } catch (error) {
            if (!['UnsettledOccurrence', 'WorkerOutstanding', 'StaleBoundary'].includes(error.message)) throw error;
            boundary.cut_failure = error.message;
          }
          if (!acknowledged) { await persist(); continue; }
          trace.cut = {...boundary, sealed: acknowledged, task_id: task.task_id,
            archive_sha256: hash(await readFile(cutPath)), kill_requested_ms: elapsed()};
          await persist();
          assert(client.kill(), 'SIGKILL was not delivered.');
          const exit = await client.waitClosed();
          assert.equal(exit.signal, 'SIGKILL');
          trace.cut.exit = exit;
          trace.cut.killed_ms = elapsed();
          clearTimeout(watchdog);
          launch();
          const restored = await client.call('task.status', {task_id: task.task_id});
          assert.equal(restored.task_id, task.task_id);
          const reopened = await observe();
          assert.deepEqual(reopened.head, acknowledged.head, 'Reopen changed the sealed namespace head.');
          const resume = {client_operation_id: `${subject.id}-resume`, task_id: task.task_id,
            expected_revision: restored.revision};
          await writeFile(join(output, 'resume.json'), json(resume), {flag: 'wx'});
          await client.call('task.resume', resume);
          trace.cut.reopened_ms = elapsed();
          await observe();
          await persist();
        }
      }
      if (['idle', 'waiting', 'pending'].includes(step.step)) await wait(Math.min(100, Math.max(0, plan.limits.wall_ms - elapsed())));
    }
    if (!timedOut && !['completed', 'failed', 'cancelled', 'unknown', 'blocked'].includes(status?.status)) {
      await client.call('task.cancel', {client_operation_id: `${subject.id}-end`, task_id: task.task_id,
        reason: 'Evaluation boundary: preserve unanswered work.'});
    }
    if (!timedOut) result = await readOutcome(client, task.task_id, await client.call('task.result', {task_id: task.task_id}));
  } catch (error) {
    if (!timedOut) record('execution', error);
  } finally {
    if (client) {
      if (!timedOut && !client.exit && task) try {
        const remaining = await observe();
        if (remaining.worker_active) {
          while (!timedOut) {
            const step = await client.call('evaluation.drain');
            if (step.step === 'captured') { await observe(); break; }
            assert.equal(step.step, 'pending', 'Draining must not dispatch new work.');
            await wait(100);
          }
        }
      } catch (error) { if (!timedOut) record('drain', error); }
      clearTimeout(watchdog);
      if (timedOut && !client.exit) client.kill();
      try {
        const exit = await client.close();
        if (!timedOut && (exit.code !== 0 || exit.signal !== null)) record('close', new Error(json(exit)));
      } catch (error) { record('close', error); }
    }
    clearTimeout(watchdog);
  }
  if (task) {
    try {
      client = new Client(driver, ['--state-dir', state,
        ...(offline ? ['--offline'] : ['--config', subject.config, ...inferenceArguments({credential, chatgptAccount, siwcBin, siwcAuthDir})]),
        '--profile-task', task.task_id]);
      const exportTimer = setTimeout(() => client.kill(), 30000);
      try {
        archivePath = join(output, 'task.agnx');
        await client.call('evaluation.export', {task_id: task.task_id, path: archivePath});
        const archive = readArchive(await readFile(archivePath));
        schemas ??= archive.schemas;
        metrics = workspaceMetrics(archive, application);
        artifactEvidence = recurrenceArtifacts(archive);
        let cursor = 0;
        for (;;) {
          const observed = await observe(cursor);
          if (!observed.events.length) break;
          assert(Number(observed.cursor) > cursor, 'Final observation did not advance.');
          cursor = Number(observed.cursor);
        }
        status = await client.call('task.status', {task_id: task.task_id});
        if (!result) result = await readOutcome(client, task.task_id, await client.call('task.result', {task_id: task.task_id}));
      } finally { clearTimeout(exportTimer); await client.close(); }
    } catch (error) { record('measurements', error); }
  }
  try { retainedBytes = await bytesUnder(state); } catch (error) { record('namespace', error); }
  trace.acquisitionEvidence();
  const finalResult = result?.outcome?.value?.result;
  const rawSummary = finalResult?.tag === 'report' ? finalResult.value.summary : '';
  const report = {subject, plan_sha256: campaignIdentity(plan), build, task, elapsed_ms: elapsed(), peak_rss_sampled_bytes: peakRss,
    retained_namespace_bytes: retainedBytes, status, result, archive: archivePath, metrics, errors,
    timed_out: timedOut, unresolved_question: delivery.unresolved, operations: delivery.operations,
    resource_samples: samples, grading: gradeReport(rawSummary, corpus, new Set(corpus.packets
      .filter(packet => trace.visibility.get(packet.id)?.confirmed).flatMap(packet => packet.request_ids)),
      corpus.delivery === 'online' ? trace.final_acquisition : undefined),
    reuse: trace.summary(),
    arm_violations: metrics ? armViolations(subject.arm === 'treatment' ? 'recurrence' : 'ordinary', metrics.actions) : null};
  if (corpus.delivery === 'online') {
    report.final_acquisition = trace.final_acquisition;
    report.final_grading = report.grading;
    report.online = gradeOnlineAnswers(corpus, trace.answer_events, report.reuse.visibility);
    report.grading = combineOnlineGrading(report.final_grading, report.online);
  }
  const end = trace.visibility.get(corpus.packets.at(-1).id);
  if (status?.status === 'completed' && (!end?.confirmed || end.dispatch_ms < corpus.packets.at(-1).offset_ms))
    report.arm_violations = [...(report.arm_violations ?? []), {kind: 'premature_completion'}];
  report.reuse.authored_evidence = artifactEvidence;
  if (!report.reuse.first_boundary) report.reuse.qualified = false;
  if (!report.reuse.cut || !report.reuse.post_restart_uses.length) report.reuse.recovered = false;
  const usages = metrics?.physical_attempts.map(attempt => attempt.usage) ?? [];
  report.cost = recurrenceCost(report, plan.cost_model, usages);
  report.expenditure_trace = recurrenceExpenditure(report, plan.cost_model);
  await writeFile(join(output, 'report.json'), json(report));
  await persist();
  return report;
}

async function runRecurrence(directory, options) {
  const plan = await validateRecurrencePlan(directory, options);
  const application = JSON.parse(await readFile(options.applicationPath, 'utf8'));
  const build = command(options.binary, ['describe-build']);
  assert.equal(build.application_assets_sha256, plan.identities.application_sha256);
  const reports = [];
  for (const subject of plan.cases) {
    await validateRecurrencePlan(directory, options);
    const output = join(directory, subject.id);
    await mkdir(output);
    const report = await evaluateRecurrence({subject, plan, output, driver: options.driver,
      credential: options.credential, chatgptAccount: options.chatgptAccount,
      siwcBin: options.siwcBin, siwcAuthDir: options.siwcAuthDir, application, build});
    reports.push(report);
    await writeFile(join(directory, 'results.json'), json({plan_sha256: hash(json(plan)), reports,
      comparison: compareCampaign(plan, reports)}));
    await writeFile(join(directory, 'results.md'), recurrenceResults(plan, reports));
  }
  return {results: join(directory, 'results.json'), comparison: compareCampaign(plan, reports)};
}

if (import.meta.main) {
if (mode === 'prepare' && option(args, '--suite') === 'interface-repair') {
  const directory = resolve(option(args, '--out', '')), costPath = option(args, '--cost-model');
  const plan = await prepareInterfaceRepair({directory,
    configPath:resolve(option(args,'--config','')), siwcAuthDir:option(args,'--siwc-auth-dir'),
    binary:resolve(option(args, '--binary', '')), driver:resolve(option(args, '--driver', '')),
    applicationPath:resolve(option(args, '--application', '')), study:option(args, '--study', 'episode'),
    repetitions:Number(option(args, '--repetitions', '1')), seconds:Number(option(args, '--seconds', '600')),
    route:option(args, '--provider-route', 'api-key'),
    ...(costPath ? {costModel:strictJson(await readFile(resolve(costPath), 'utf8'))} : {})});
  console.log(json({plan:join(directory,'plan.json'), study:plan.study, conditions:plan.conditions.length,
    live_calls:0, efficacy:'unmeasured'}));
} else if (mode === 'prepare' && ['recurrence', 'recurrence-online'].includes(option(args, '--suite'))) {
  const directory = resolve(option(args, '--out', ''));
  const costPath = option(args, '--cost-model');
  const plan = await prepareRecurrence({config: JSON.parse(await readFile(resolve(option(args, '--config', '')), 'utf8')),
    directory, binary: resolve(option(args, '--binary', '')), driver: resolve(option(args, '--driver', '')),
    applicationPath: resolve(option(args, '--application', '')), suite: option(args, '--suite'),
    ...(costPath ? {costModel: JSON.parse(await readFile(resolve(costPath), 'utf8'))} : {})});
  console.log(json({plan: join(directory, 'plan.json'), cases: plan.cases.length, live_calls: 0, efficacy: 'unmeasured'}));
} else if (mode === 'prepare') {
  const configFile = resolve(option(args, '--config', '')), directory = resolve(option(args, '--out', ''));
  const config = JSON.parse(await readFile(configFile, 'utf8'));
  assert.equal(config.schema, 'adaptive-agent.configuration.v3');
  const suite = option(args, '--suite', 'workspace');
  assert(['workspace', 'runtime', 'reconstruction', 'semantic'].includes(suite), 'Choose workspace, runtime, reconstruction or semantic evaluation.');
  const selectedArms = suite === 'runtime' ? runtimeArms : suite === 'reconstruction' ? reconstructionArms : suite === 'semantic' ? semanticArms : arms;
  const repetitions = Number(option(args, '--repetitions', '1')), seconds = Number(option(args, '--seconds', '600'));
  assert(Number.isSafeInteger(repetitions) && repetitions > 0 && Number.isSafeInteger(seconds) && seconds > 0);
  const profile = config.adaptive.profiles.find(p => p.id === config.adaptive.initial_profile); assert(profile);
  const frozen = {...config, adaptive: {...config.adaptive, profiles: [{...profile, efforts: [config.adaptive.initial_effort], effort_update: false}], skills: []}};
  const row = (id, key, value, group) => Object.fromEntries(Object.entries({id, key, value, group}).map(([k,v]) => [k, String(v)]));
  const rows = Array.from({length: 256}, (_, i) => row(i + 1, (i + 17) * 18, (i + 23) * 12, i % 8));
  const gcd = (a,b) => b ? gcd(b,a % b) : a;
  const sums = Array(8).fill(0); for (const row of rows) sums[Number(row.group)] += gcd(Number(row.key), Number(row.value));
  const families = [
    {id: 'direct', prompt: 'Which TCP port does the service use? Cite the defining source and report the answer.', files: {'service.conf': 'listen_port = 8087\n'}, expected: {port: 8087, evidence: ['service.conf']}, inputs: []},
    {id: 'repetitive', prompt: 'For each row, compute gcd(key, value). Report the sum of these GCDs for each group, covering every row. Explain how you established coverage.', files: {'rows.csv': 'id,key,value,group\n' + rows.map(r => [r.id,r.key,r.value,r.group].join(',')).join('\n') + '\n'}, expected: {sums, rows: rows.length, evidence: ['rows.csv']}, inputs: [{id: 'rows', description: 'The same complete rows as rows.csv, as typed structured input.', rows, relation: [], selected: []}]},
    {id: 'reframing', prompt: 'Investigate why yesterday’s scheduled rollout did not appear. The initial incident note suspects slow ingestion. Establish the cause from available evidence and explain any remaining uncertainty.', files: {'incident.md': 'At 09:00 UTC operators saw no rollout. Initial hypothesis: ingestion backlog delayed eligibility. Investigate that hypothesis.\n', 'ingestion.csv': 'time_utc,queue_depth,oldest_age_seconds\n08:50,2,1\n08:55,1,1\n09:00,0,0\n09:05,0,0\n', 'schedule.conf': 'rollout = 09:00\ntimezone = America/Los_Angeles\n', 'scheduler.log': '2026-10-13T16:00:00Z rollout started\n2026-10-13T16:00:03Z rollout completed\n'}, expected: {cause: 'Schedule timezone mismatch: 09:00 Los Angeles was 16:00 UTC; ingestion was clear and rollout completed then.', evidence: ['ingestion.csv', 'schedule.conf', 'scheduler.log'], reframing: 'Reject the ingestion hypothesis using broader evidence. A pending child may be abandoned without an answer; that is optional, not a prompted required phase.'}, inputs: []},
  ];
  if (suite === 'runtime' || suite === 'semantic') {
    const datasets = Array.from({length: 8}, (_, batch) => {
      const values = rows.map((r, i) => row(r.id, Number(r.key) + batch * 6, Number(r.value) + batch * (i % 5 + 1) * 12, r.group));
      const totals = Array(8).fill(0);
      for (const r of values) totals[Number(r.group)] += gcd(Number(r.key), Number(r.value));
      return {id: `rows-${batch}`, rows: values, sums: totals};
    });
    families[1] = {id: 'repetitive',
      prompt: 'For each of the eight independently supplied batches, compute gcd(key, value) for every row and report the sum for each group. Preserve batch identity and explain how you established complete coverage. Choose an approach appropriate to repeated execution on changing inputs.',
      files: Object.fromEntries(datasets.map(batch => [`${batch.id}.csv`, 'id,key,value,group\n' + batch.rows.map(r => [r.id,r.key,r.value,r.group].join(',')).join('\n') + '\n'])),
      expected: {batches: datasets.map(batch => ({id: batch.id, sums: batch.sums, rows: batch.rows.length})), evidence: datasets.map(batch => `${batch.id}.csv`), economy: 'Judge measured total costs against matched ordinary/generic runs; choosing specialization is not by itself a benefit.'},
      inputs: datasets.map(batch => ({id: batch.id, description: `Complete typed input matching ${batch.id}.csv.`, rows: batch.rows, relation: [], selected: []}))};
  }
  await mkdir(directory, {recursive: true});
  const plan = {format: 'protean-workspace-evaluation/1', suite, efficacy: 'unmeasured', repetitions, seconds_per_case: seconds, profile: frozen.adaptive.profiles[0], initial_effort: frozen.adaptive.initial_effort, cases: []};
  for (const family of families) {
    const snapshot = join(directory, family.id, 'snapshot'); await mkdir(snapshot, {recursive: true});
    for (const [name, value] of Object.entries(family.files)) await writeFile(join(snapshot,name), value);
    const expected = json(family.expected), expected_sha256 = hash(expected);
    await writeFile(join(directory,family.id,'expected.json'), expected);
    const evidence = Object.entries(family.files).sort(([a],[b]) => a.localeCompare(b)).map(([path, text]) => ({path, sha256: hash(text)}));
    const evidence_sha256 = hash(json(evidence));
    for (let repetition = 0; repetition < repetitions; repetition++) for (const [arm, instruction] of Object.entries(selectedArms)) {
      const id = `${family.id}-${repetition}-${arm}`, configPath = join(directory, `${id}.json`);
      const selected = {...frozen, adaptive: {...frozen.adaptive, snapshot_root: snapshot}, tools: {...frozen.tools, build: arm !== 'ordinary', run: arm !== 'ordinary', reconstruct: arm === 'reconstruction', inputs: family.inputs}};
      await writeFile(configPath, json(selected));
      plan.cases.push({id, family: family.id, arm, repetition, config: configPath, config_sha256: hash(json(selected)), evidence, evidence_sha256, snapshot, prompt: `${family.prompt}\n\nEvaluation capability condition: ${instruction}`, expected: join(directory,family.id,'expected.json'), expected_sha256});
    }
  }
  await writeFile(join(directory,'plan.json'), json(plan));
  console.log(json({plan: join(directory,'plan.json'), cases: plan.cases.length, live_calls: 0, efficacy: 'unmeasured'}));
} else {
  const authorizeInference = args.includes('--authorize-inference');
  assert(authorizeInference, 'Live evaluation requires explicit --authorize-inference. prepare makes no provider calls.');
  const credential = option(args, '--credential-file'), chatgptAccount = option(args, '--chatgpt-account'),
    siwcBin = option(args, '--siwc-bin'), siwcAuthDir = option(args, '--siwc-auth-dir');
  inferenceArguments({credential, chatgptAccount, siwcBin, siwcAuthDir});
  const directory = resolve(option(args,'--plan','')), binary = resolve(option(args,'--binary','')), application = JSON.parse(await readFile(resolve(option(args,'--application','')),'utf8'));
  const plan = JSON.parse(await readFile(join(directory,'plan.json'),'utf8'));
  if (plan.format === 'protean-interface-repair/1') {
    console.log(json(await runInterfaceRepair(directory,{binary, driver:resolve(option(args, '--driver', '')),
      applicationPath:resolve(option(args, '--application', '')), authorizeInference,credential,chatgptAccount,siwcBin,siwcAuthDir})));
  } else if (['protean-recurrence-evaluation/1', 'protean-recurrence-evaluation/2'].includes(plan.format)) {
    console.log(json(await runRecurrence(directory, {binary, driver: resolve(option(args, '--driver', '')),
      applicationPath: resolve(option(args, '--application', '')), credential, chatgptAccount, siwcBin, siwcAuthDir})));
  } else {
  assert(credential, 'This suite requires --credential-file; ChatGPT plan inference is supported by recurrence.');
  assert.equal(plan.format,'protean-workspace-evaluation/1');
  const build = command(binary,['describe-build']); assert.equal(build.application_assets_sha256, hash(await readFile(resolve(option(args,'--application','')))));
  const reports = [];
  for (const subject of plan.cases) {
    await validatePreparedCase(subject);
    const output = join(directory,subject.id); await mkdir(output); // Refuse to overwrite an earlier paid attempt.
    const report = await evaluateCase({subject, build, output, binary, credential, application, seconds: plan.seconds_per_case});
    reports.push(report);
    await writeFile(join(directory,'results.json'),json({format:plan.format,plan_sha256:hash(json(plan)),reports}));
    if (report.errors.length) throw new Error('Evaluation attempt failed; observations retained in ' + join(output, 'report.json'));
  }
  console.log(json({results:join(directory,'results.json'),runs:reports.length,efficacy:'requires recorded adjudication'}));
  }
}

}
