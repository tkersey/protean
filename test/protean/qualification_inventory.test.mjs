import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import test, {after} from 'node:test';
import {declaredTests, linuxOwnerSelection, partition} from '../../tools/native/qualification_inventory.mjs';

const groups = JSON.parse(readFileSync('tools/native/qualification_groups.json', 'utf8'));
const directory = mkdtempSync(join(tmpdir(), 'protean-qualification-inventory-'));
after(() => rmSync(directory, {recursive: true, force: true}));

function fixture(name, files) {
  const root = join(directory, name);
  for (const [file, source] of Object.entries(files)) {
    mkdirSync(join(root, file, '..'), {recursive: true});
    writeFileSync(join(root, file), source);
  }
  return join(root, 'root.zig');
}

for (const [suite, filters] of [['native_owner_tests', groups.owner], ['workspace_programs', groups.workspace]]) {
  test(`every declared ${suite} test belongs to exactly one qualification group`, () => {
    const names = declaredTests(`test/protean/${suite}.zig`);
    assert.equal(partition(names, filters).flat().length, names.length);
  });
}

test('Linux owner lanes cover every declaration with their compiled tests', () => {
  const declared = ['native_owner_tests.test_0', 'owner.test.law', 'owner.test.job', 'owner.test.new'];
  const groups = {owner: [['job'], ['law', 'new'], ['native_owner_tests.']], laws: [['law', 'native_owner_tests.']], concurrency: [0]};
  const laws = [declared[1], declared[0]];
  const concurrency = [declared[0], declared[2]];
  const remaining = linuxOwnerSelection(declared, declared, groups, 'owner-tasks');
  assert.deepEqual([...remaining], [declared[3]]);
  assert.deepEqual(linuxOwnerSelection(laws, declared, groups, 'laws'), new Set(laws));
  assert.deepEqual(linuxOwnerSelection(concurrency, declared, groups, 'concurrency'), new Set(concurrency));
  assert.deepEqual(new Set([...remaining, ...laws, ...concurrency]), new Set(declared));
  for (const [lane, names] of [['laws', laws], ['concurrency', concurrency], ['owner-tasks', declared]]) {
    assert.throws(() => linuxOwnerSelection(names.slice(1), declared, groups, lane), /compiled owner inventory/);
    assert.throws(() => linuxOwnerSelection([...names, 'unexpected'], declared, groups, lane), /compiled owner inventory/);
  }
});

test('Linux realization lanes retire only fixed-core fixture families owned by the full partition', () => {
  const fence = 'native_certification.test.a fence committed by import, then the fenced pair is armed or reopened';
  const fixed = ['native_certification.test.native_certification. L6 guarded references',
    'native_certification_transfer.test.native_certification. moved work',
    'native_promotion.test.native_promotion. generation', 'native_outside_outputs.test.outside outputs. sync', fence];
  const retained = ['native_owner_tests.test_0', 'guest_primitives.test.native_owner_tests. guest line feeds',
    'new_module.test.native_certification. future', 'native_certification.test.new fixture',
    'nested.native_promotion.test.native_promotion. future', fence + ' under the selected realization'];
  const compiled = [...fixed, ...retained], declared = [...compiled, 'jobs.test.job'];
  const groups = {owner: [compiled, ['jobs.test.job']], realization_owner: [0],
    laws: [['native_owner_tests.test_0']], concurrency: [1]};
  const defaultOwner = linuxOwnerSelection(declared, declared, groups, 'owner-tasks');
  for (const lane of ['realization-direct', 'realization-lockstep']) {
    const assign = (names, config = groups) => linuxOwnerSelection(names, declared, config, lane);
    assert.deepEqual(assign(compiled.toReversed()), new Set(retained));
    assert(fixed.every(name => defaultOwner.has(name)));
    assert.throws(() => assign(compiled.slice(1)), /compiled owner inventory/);
    assert.throws(() => assign([...compiled, 'extra.test.name']), /compiled owner inventory/);
    assert.throws(() => assign(compiled, {...groups, laws: [[fixed[0]]]}), /must run in the default owner lane/);
    assert.throws(() => assign(compiled, {...groups, owner: [...groups.owner, [fixed[0]]]}), /exactly one group/);
    assert.throws(() => linuxOwnerSelection(fixed, [...fixed, 'jobs.test.job'], {
      ...groups, owner: [fixed, ['jobs.test.job']],
    }, lane), /no independent owner tests/);
  }
});

test('the declared inventory decodes Zig string bytes as UTF-8', () => {
  const samples = ['café', 'å中🌱', '\uFEFF', 'quote"\\x41', 'a\t\nb'];
  const hex = text => [...Buffer.from(text)].map(byte => '\\x' + byte.toString(16).padStart(2, '0')).join('');
  const root = fixture('octets', {
    'root.zig': samples.map(text => 'test "' + hex(text) + '" {}\n').join('') +
      'test "\\xff\\xe2\\x82" {}\n',
  });
  assert.deepEqual(declaredTests(root), [...samples.map(text => 'root.test.' + text), 'root.test.\ufffd\ufffd']);
  const nested = fixture('nested', {
    'root.zig': 'const child = @import("' + hex('café.zig') + '");\n',
    'café.zig': 'test "ñ \\u{1f331} caf\\xc3\\xa9 \\\\x41" {}\n',
  });
  assert.deepEqual(declaredTests(nested), ['café.test.ñ 🌱 café \\x41']);
});

test('quoted identifiers do not introduce tests or imports', () => {
  const root = fixture('quoted', {
    'root.zig': 'const @"test" = 1; const @"@import" = 2; test { _ = @"t\\x65st" + @"@import"; } test "test" {}',
  });
  assert.deepEqual(declaredTests(root), ['root.test_0', 'root.test.test']);
});

test('the declared inventory equals the compiled inventory', () => {
  const root = fixture('compiled', {
    'root.zig': 'const child = @import("nested/child.zig");\n' +
      'const @"test" = 1;\n' +
      'test "alpha\\x21 \\"quoted\\"" {}\n' +
      'test { _ = child; _ = @"test"; }\n' +
      'test "multi" { const text = \\\\test "hidden" {}\n; _ = text; }\n',
    'nested/child.zig': '// test "commented" {}\n' +
      'test "beta\\u{2014}caf\\xc3\\xa9" {}\n' +
      'test { _ = \'}\'; }\n',
  });
  const names = declaredTests(root);
  assert.deepEqual(names, ['root.test.alpha! "quoted"', 'root.test_0', 'root.test.multi',
    'nested.child.test.beta—café', 'nested.child.test_0']);
  const binary = join(directory, 'compiled-tests');
  execFileSync(process.env.PROTEAN_ZIG_EXE ?? 'zig', ['test', root, '--test-no-exec', `-femit-bin=${binary}`],
    {timeout: 300_000});
  const run = selection => spawnSync(process.execPath,
    ['tools/native/qualification_tests.mjs', binary, JSON.stringify(selection)], {encoding: 'utf8', timeout: 60_000});
  const exact = run(names.map(name => [name]));
  assert.equal(exact.status, 0, exact.stderr);
  assert.match(exact.stdout, /^5\/5 tests passed/);
  const short = run(names.slice(1).map(name => [name]));
  assert.notEqual(short.status, 0);
  assert.match(short.stderr, /alpha! "quoted" \(no group\)/);
});

test('the derivation refuses forms it cannot name', () => {
  const refusals = [
    [{'root.zig': 'const outside = @import("../outside.zig");\n', '../outside.zig': 'test "x" {}\n'}, /outside the test module/],
    [{'root.zig': 'const path = "a.zig";\nconst a = @import(path);\n'}, /@import needs a literal path/],
    [{'root.zig': 'const S = struct {\n    test "inner" {}\n};\n'}, /inside a container is not inventoried/],
    [{'root.zig': 'test name {}\n'}, /test declarations need a string name/],
    [{'root.zig': 'test "open" {\n'}, /unbalanced braces/],
    [{'root.zig': 'test "bad\\q" {}\n'}, /invalid escape/],
    [{'root.zig': 'test "bad\\x1" {}\n'}, /invalid escape/],
  ];
  for (const [index, [files, message]] of refusals.entries())
    assert.throws(() => declaredTests(fixture('refused-' + index, files)), message);
});

test('the partition refuses omitted, overlapping and empty groups', () => {
  const names = ['a.test.one', 'a.test.two'];
  assert.deepEqual(partition(names, [['one'], ['two']]), [[0], [1]]);
  assert.throws(() => partition(names, [['one']]), /a\.test\.two \(no group\)/);
  assert.throws(() => partition(names, [['one', 'two'], ['two']]), /a\.test\.two \(groups 1, 2\)/);
  assert.throws(() => partition(names, [['one'], ['two'], ['three']]), /empty Zig test group/);
});
