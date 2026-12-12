import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {basename, dirname, join, relative, resolve, sep} from 'node:path';

export function partition(names, groups) {
  const partitions = groups.map(() => []);
  const misplaced = [];
  for (const [index, name] of names.entries()) {
    const selected = groups.flatMap((filters, group) => filters.some(filter => name.includes(filter)) ? [group] : []);
    if (selected.length === 1) partitions[selected[0]].push(index);
    else misplaced.push(`${name} (${selected.length === 0 ? 'no group' : 'groups ' + selected.map(group => group + 1).join(', ')})`);
  }
  assert.deepEqual(misplaced, [], 'Zig test must belong to exactly one group');
  const empty = partitions.flatMap((indices, group) => indices.length === 0 ? [group + 1] : []);
  assert.deepEqual(empty, [], 'empty Zig test group');
  return partitions;
}

export function ownerConcurrencyGroups(groups) {
  return [...groups.concurrency.map(index => groups.owner[index]), ['native_owner_tests.test_']];
}

const fixedCoreFamilies = [
  'native_certification.test.native_certification. ',
  'native_certification_transfer.test.native_certification. ',
  'native_promotion.test.native_promotion. ',
  'native_outside_outputs.test.outside outputs. ',
];
const fixedCoreFence = 'native_certification.test.a fence committed by import, then the fenced pair is armed or reopened';

export function linuxOwnerSelection(names, declared, groups, lane) {
  const match = filters => name => filters.some(filter => name.includes(filter));
  const law = match(groups.laws.flat());
  const concurrency = match(ownerConcurrencyGroups(groups).flat());
  const defaultOwner = name => !law(name) && !concurrency(name);
  if (lane === 'realization-direct' || lane === 'realization-lockstep') {
    const realized = groups.realization_owner.map(index => groups.owner[index]);
    const expected = declared.filter(match(realized.flat()));
    assert.deepEqual(names.toSorted(), expected.toSorted(), lane + ' compiled owner inventory');
    partition(declared, groups.owner);
    partition(names, realized);
    const selected = names.filter(name => {
      if (name !== fixedCoreFence && !fixedCoreFamilies.some(prefix => name.startsWith(prefix))) return true;
      assert(defaultOwner(name), 'fixed-core test must run in the default owner lane: ' + name);
      return false;
    });
    assert(selected.length > 0, lane + ' has no independent owner tests');
    return new Set(selected);
  }
  assert(['owner-tasks', 'laws', 'concurrency'].includes(lane), 'unknown Linux owner lane');
  const expected = lane === 'owner-tasks' ? declared : declared.filter(lane === 'laws' ? law : concurrency);
  assert.deepEqual(names.toSorted(), expected.toSorted(), lane + ' compiled owner inventory');
  return new Set(lane === 'owner-tasks' ? names.filter(defaultOwner) : names);
}

function decode(literal) {
  const text = literal.slice(1, -1);
  if (!text.includes('\\')) return text;
  const escapes = {n: '\n', r: '\r', t: '\t', '\\': '\\', '\'': '\'', '"': '"'};
  const chunks = [];
  for (const [part, escape] of text.matchAll(/[^\\]+|\\(x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)/g)) {
    if (!escape) chunks.push(Buffer.from(part));
    else if (escape[0] === 'x' && escape.length === 3) chunks.push(Buffer.from(escape.slice(1), 'hex'));
    else if (escape.startsWith('u{')) chunks.push(Buffer.from(String.fromCodePoint(parseInt(escape.slice(2, -1), 16))));
    else chunks.push(Buffer.from(escapes[escape] ?? assert.fail(`invalid escape \\${escape}`)));
  }
  return Buffer.concat(chunks).toString();
}

function tokens(source, file) {
  const result = [];
  let index = 0;
  const fail = message => assert.fail(`${file}:${source.slice(0, index).split('\n').length}: ${message}`);
  const quoted = (quote, start) => {
    let end = start + 1;
    while (source[end] !== quote) {
      if (end >= source.length || source[end] === '\n') fail('unterminated literal');
      end += source[end] === '\\' ? 2 : 1;
    }
    return end + 1;
  };
  while (index < source.length) {
    const rest = source.slice(index);
    const char = source[index];
    if (/\s/.test(char)) index += 1;
    else if (rest.startsWith('//') || rest.startsWith('\\\\')) {
      const end = source.indexOf('\n', index);
      index = end === -1 ? source.length : end;
    } else if (char === '"' || char === '\'') {
      const end = quoted(char, index);
      if (char === '"') result.push({kind: 'string', text: decode(source.slice(index, end)), line: index});
      index = end;
    } else if (rest.startsWith('@"')) {
      const end = quoted('"', index + 1);
      result.push({kind: 'quoted-identifier', text: decode(source.slice(index + 1, end)), line: index});
      index = end;
    } else {
      const word = rest.match(/^@?[A-Za-z_][A-Za-z0-9_]*|^[0-9][A-Za-z0-9_.]*/);
      const text = word ? word[0] : char;
      result.push({kind: word ? (text.startsWith('@') ? 'builtin' : 'identifier') : 'symbol', text, line: index});
      index += text.length;
    }
  }
  return result;
}

export function declaredTests(root) {
  const base = dirname(resolve(root));
  const pending = [resolve(root)];
  const visited = new Set();
  const names = [];
  while (pending.length > 0) {
    const file = pending.shift();
    if (visited.has(file)) continue;
    visited.add(file);
    const path = relative(base, file);
    assert(!path.startsWith('..'), `${file} lies outside the test module ${base}`);
    const namespace = path.slice(0, -'.zig'.length).split(sep).join('.');
    const list = tokens(readFileSync(file, 'utf8'), path);
    let depth = 0, unnamed = 0;
    for (const [index, token] of list.entries()) {
      const next = list[index + 1];
      if (token.kind === 'symbol' && token.text === '{') depth += 1;
      if (token.kind === 'symbol' && token.text === '}') depth -= 1;
      if (token.kind === 'builtin' && token.text === '@import') {
        const argument = list[index + 2];
        assert(next?.text === '(' && argument?.kind === 'string', `${path}: @import needs a literal path`);
        if (argument.text.endsWith('.zig')) pending.push(join(dirname(file), argument.text));
      }
      if (token.kind !== 'identifier' || token.text !== 'test' || list[index - 1]?.text === '.') continue;
      assert.equal(depth, 0, `${path}: a test declared inside a container is not inventoried`);
      if (next?.kind === 'string') names.push(`${namespace}.test.${next.text}`);
      else if (next?.text === '{') names.push(`${namespace}.test_${unnamed++}`);
      else assert.fail(`${path}: test declarations need a string name`);
    }
    assert.equal(depth, 0, `${path}: unbalanced braces`);
  }
  return names;
}
