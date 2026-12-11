'use strict';

// Review of 2026-12-09, M9: common's matchesAny compiles its globs on every call, and the runner called it once per
// entry of a snapshot (integrity.classify, outputConflicts, the links' targets), once per file of the listed commit
// (the protected reset, the listing's scope) and once per touched path. 64 globs over 20,000 entries took 10 s of the
// runner's own process; a listing may have a million entries, read several times a claim. The runner now asks for a
// whole list at once (common.matchingPaths, integrity's matchingRels), with the same answers.

const test = require('node:test');
const assert = require('node:assert/strict');
const common = require('../../src/common');
const integrity = require('../../src/integrity');

const { matchesAny, matchingPaths } = common;

function timed(fn) {
  const t0 = process.hrtime.bigint();
  const value = fn();
  return { value, ms: Number(process.hrtime.bigint() - t0) / 1e6 };
}

/** The most globs a listing's paths.protected may hold. */
const MAX_GLOBS = common.SPEC_SCHEMA.definitions.Paths.properties.protected.maxItems;

test('M9: the schema allows 64 protected globs, the number these tests use', () => {
  assert.equal(MAX_GLOBS, 64);
});

test('M9: matchingPaths answers for every path what matchesAny answers, plain or not', () => {
  const globLists = [
    ['src/**'], ['**/*.sol'], ['*.toml', 'lib/**', '.github/**'], ['test/**/*.t.sol', 'script/*'], ['**'], ['*'], ['a/?/c', 'a\\b'], ['./src/**', '/lib/*', 'out//x'],
    ['**/x/**', '*a*a*a*b'], ['.', '..', ''], ['src/**/', 'docs/**/*.md'], [], undefined
  ];
  const paths = [
    'src/A.sol', 'src/a/b/C.sol', 'lib/x/y.sol', 'foundry.toml', 'test/E.t.sol', 'test/a/E.t.sol', 'script/Deploy.s.sol', 'README.md', '.github/workflows/ci.yml', 'docs/a/b.md',
    // What is not a plain repository path: these are asked of matchesAny itself, and must come back the same.
    './src/A.sol', '././src/A.sol', '/src/A.sol', 'src//A.sol', 'src/A.sol/', 'src\\A.sol', 'a\\b', '/./src/A.sol', './/src/A.sol', '', '.', '..', './', '/', '//', 'src/../lib/x', 'src/./A.sol', 'a/./c', 'a/b/c', 'a/x/c',
    'src/A\u0000.sol', 'src/�.sol', 'src/é/ü.sol', 'src/a\nb.sol', ' src/A.sol', 'src/A.sol ', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac', 'x', 'out/x', 'lib/x'
  ];
  let matches = 0;
  for (const globs of globLists) {
    const got = matchingPaths(paths, globs);
    for (const p of paths) {
      assert.equal(got.has(p), matchesAny(p, globs), `${JSON.stringify(p)} against ${JSON.stringify(globs)}`);
      if (got.has(p)) matches += 1;
    }
    assert.ok([...got].every((p) => paths.includes(p)), 'only paths that were given, as given');
  }
  assert.ok(matches > 60, `${matches} matches: the lists are not all misses`);
  // A path given twice, and two paths with one normal form, each get their answer.
  assert.deepEqual([...matchingPaths(['src/A.sol', 'src/A.sol', './src/A.sol', 'src//A.sol', 'lib/A.sol'], ['src/*'])].sort(), ['./src/A.sol', 'src//A.sol', 'src/A.sol']);
  assert.deepEqual([...matchingPaths(new Set(['a', 'b']), ['a'])], ['a']);
});

/**
 * `globs` as a list that counts how often it is compiled: common's compileGlobs maps over the list it is given, once
 * per compilation. A count does not depend on the host's speed, as a time does.
 */
function counted(globs) {
  const list = [...globs];
  const count = { compiled: 0 };
  Object.defineProperty(list, 'map', { value(...args) { count.compiled += 1; return Array.prototype.map.apply(this, args); } });
  return { list, count };
}

// From @verdikta/common 1.10.0-beacon.2, matchesAny keeps a list's compilation (by the list, and by its contents), so
// a list is compiled once however it is asked. Under beacon.1 these counts were 3 and 4: once a call.
test('M9: the count is of compilations: a list is compiled once, path by path or as a batch', () => {
  const { list, count } = counted(['src/**', 'lib/*']);
  for (const p of ['src/a', 'lib/b', 'c']) matchesAny(p, list);
  assert.equal(count.compiled, 1);
  matchingPaths(['src/a', 'lib/b', 'c', 'd/e'], list);
  assert.equal(count.compiled, 1, 'none more for four paths');
  const fresh = counted(['zz/**', 'yy/*']);
  matchingPaths(['src/a', 'lib/b', 'c', 'd/e'], fresh.list);
  assert.equal(fresh.count.compiled, 1, 'another list is compiled, once');
});

/** A snapshot of `n` files in the work tree, as parseManifest gives it. */
function snapshot(n) {
  const entries = new Map();
  for (let i = 0; i < n; i += 1) {
    const dir = i % 40 === 0 ? `cfg${i % 80}/deep/er` : i % 4 === 1 ? `lib/dep/d${i % 100}` : i % 4 === 2 ? `src/m${i % 50}` : `out/build${i % 7}`;
    entries.set(`/work/${dir}/f${i}.${i % 3 === 0 ? 'toml' : 'sol'}`, { type: 'f', mode: '644', size: '10', target: '', hash: 'a'.repeat(64) });
  }
  return entries;
}
/**
 * 64 globs, most with a literal start (the review's shape), a few that cross directories from the root. What is timed
 * here is the compiling, which was the runner's to fix. The matching is common's (its automaton keeps a set of live
 * states per character, some microseconds per path and glob while a glob stays live), so the globs here are ones that
 * mostly end early, as a real listing's are.
 */
const GLOBS = Array.from({ length: MAX_GLOBS }, (_, i) => (i % 16 === 15 ? `**/m${i}/*.sol` : `cfg${i}/**/*.toml`));
const CONFIG = { out: 'out', cachePath: 'cache', libs: ['lib'], solc: null };
/** Far above what these take now (a second or so on a 2-core host). The count of compilations is what holds the fix; the time is a backstop. */
const BUDGET_MS = 10000;

test('M9: classify sorts 30,000 entries against 64 protected globs with the globs compiled a few times, in a small time, into the sets it sorted them into', () => {
  const entries = snapshot(30000);
  const { list, count } = counted(GLOBS);
  const sorted = timed(() => integrity.classify(entries, { protectedGlobs: list, config: CONFIG }));
  // One compilation per 4,096 paths; it was one per entry (30,000, about 0.15 to 0.5 ms each).
  assert.ok(count.compiled <= 8, `the globs were compiled ${count.compiled} times`);
  assert.ok(sorted.ms < BUDGET_MS, `classify took ${Math.round(sorted.ms)} ms`);
  // The protected set, by the function it used before: each entry asked alone. Every match, and every 23rd entry.
  const protectedSet = sorted.value.protected;
  assert.ok(protectedSet.size > 100, `${protectedSet.size} protected entries`);
  let i = 0;
  for (const p of entries.keys()) {
    const rel = p.slice('/work/'.length);
    i += 1;
    if (i % 23 !== 0 && !protectedSet.has(rel)) continue;
    assert.equal(protectedSet.has(rel), !rel.startsWith('out/') && matchesAny(rel, GLOBS), rel);
  }
  // Nothing forge writes is protected, whatever names it (R21-F1): asking in batches did not change that.
  const withOut = integrity.classify(entries, { protectedGlobs: ['out/**', '**/*.toml'], config: CONFIG }).protected;
  assert.ok(withOut.size > 0 && [...withOut.keys()].every((rel) => !rel.startsWith('out/') && rel.endsWith('.toml')));
  // No globs, no matching at all.
  assert.equal(integrity.classify(entries, { protectedGlobs: [], config: CONFIG }).protected.size, 0);
});

test('M9: outputConflicts reads 20,000 entries where forge writes against 64 globs the same way, with the same answers', () => {
  const entries = new Map();
  for (let i = 0; i < 20000; i += 1) entries.set(`/work/out/b${i % 90}/f${i}.json`, { type: 'f', mode: '644', size: '10', target: '', hash: 'b'.repeat(64) });
  const globs = Array.from({ length: MAX_GLOBS }, (_, i) => (i < 6 ? `out/b${i}/*3.json` : `cfg${i}/**`));
  const { list, count } = counted(globs);
  const read = timed(() => integrity.outputConflicts(entries, { protectedGlobs: list, config: CONFIG }));
  assert.ok(count.compiled <= 5, `the globs were compiled ${count.compiled} times`);
  assert.ok(read.ms < BUDGET_MS, `outputConflicts took ${Math.round(read.ms)} ms`);
  const expected = [...entries.keys()].map((p) => p.slice(6)).filter((rel) => Number(/^out\/b([0-9]+)\//.exec(rel)[1]) < 6 && rel.endsWith('3.json'));
  assert.deepEqual(read.value, expected.map((rel) => `${rel} is watched and lies where forge writes`).sort());
  assert.ok(expected.length > 100);
  for (const rel of expected.slice(0, 20)) assert.equal(matchesAny(rel, globs), true, rel);
  // A patch's own file there is the claim's, as before.
  assert.equal(integrity.outputConflicts(entries, { protectedGlobs: globs, config: CONFIG, patchPaths: new Set([expected[0]]) }).length, expected.length - 1);
});

test('M9: a whole tree of 50,000 files is matched against 64 globs with one compilation, in a small time (the protected reset, the listing\'s scope, a patch\'s paths)', () => {
  const names = Array.from({ length: 50000 }, (_, i) => `pkg${i % 300}/src/dir${i % 17}/File${i}.sol`);
  const globs = Array.from({ length: MAX_GLOBS }, (_, i) => (i === 63 ? '**/dir3/*5.sol' : i % 8 === 0 ? `pkg${i}/**` : `cfg${i}/**`));
  const { list, count } = counted(globs);
  const matched = timed(() => matchingPaths(names, list));
  assert.equal(count.compiled, 1);
  assert.ok(matched.ms < BUDGET_MS, `matchingPaths took ${Math.round(matched.ms)} ms`);
  for (let i = 0; i < names.length; i += 997) assert.equal(matched.value.has(names[i]), matchesAny(names[i], globs), names[i]);
  assert.ok(matched.value.size > 1000, String(matched.value.size));
});

test('M9: the pack\'s call-site filter answers for the listed files in one pass what it answered path by path', () => {
  const { callSiteFilter } = require('../../src/pack');
  const latin1 = (name) => Buffer.from(name, 'utf8').toString('latin1');
  const names = ['src/Vault.sol', 'src/lib/Math.sol', 'test/Vault.t.sol', 'foundry.toml', 'script/Deploy.s.sol', 'src/é.sol', 'src/a b.sol', 'lib/dep/src/X.sol', 'src\\odd.sol', 'docs/a.md'];
  const listed = names.map((name) => ({ path: latin1(name), kind: 'blob', size: 1 }));
  // Paths git grep may name that the listed commit's own entries do not hold (a submodule's), and odd ones.
  const beyond = ['lib/sub/src/Y.sol', 'src/./x.sol', './src/Vault.sol', 'src//Vault.sol', ''];
  const specs = [
    { paths: { tests: ['test/**'], protected: ['foundry.toml', 'lib/**'] } },
    { paths: { tests: ['test/**'] } },
    { paths: { tests: ['test/**'], protected: ['foundry.toml'] }, stake: { scope: { include: ['src/**'], exclude: ['src/lib/**'] } } },
    { paths: { tests: ['test/**'] }, stake: { scope: { include: ['**/*.sol'] } } },
    { paths: {}, stake: { scope: { include: [] } } }
  ];
  for (const spec of specs) {
    const one = callSiteFilter(spec, undefined); // each path asked alone, as it was
    const batch = callSiteFilter(spec, listed);
    for (const p of [...names, ...beyond]) assert.equal(batch(p), one(p), `${JSON.stringify(p)} under ${JSON.stringify(spec)}`);
  }
  // The scope's globs reach common as the list given, so their compilations can be counted.
  const { list, count } = counted(Array.from({ length: MAX_GLOBS }, (_, i) => (i === 0 ? 'src/**' : `cfg${i}/**`)));
  const many = Array.from({ length: 5000 }, (_, i) => ({ path: `${i % 5 ? 'src' : 'lib'}/m${i % 40}/F${i}.sol`, kind: 'blob', size: 1 }));
  const keep = callSiteFilter({ paths: {}, stake: { scope: { include: list } } }, many);
  assert.equal(count.compiled, 1, 'one compilation for 5,000 listed files');
  for (const e of many) assert.equal(keep(e.path), e.path.startsWith('src/'));
  assert.equal(count.compiled, 1, 'and none when git grep names them');
  assert.equal(keep('lib/sub/Z.sol'), false);
  assert.equal(count.compiled, 1, 'a path beyond the listed files is asked alone, of the compilation common kept');
});
