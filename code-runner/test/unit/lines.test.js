'use strict';

// Review of 2026-12-09, H3: one long added line in a claim's patch froze the runner for hours (`<` and 2 MB of
// spaces took the junit-markup pattern about 4.5 hours; three more readers in tamperFlags were quadratic). The
// readers of a hunter's lines (src/lines.js, forge.scanAddedLines, integrity.tamperFlags) now cost a line's length
// times a constant. Held here:
// - each reader answers what the pattern it replaced answered (the old patterns are kept below as the reference, and
//   random lines of the tokens they care about go through both);
// - a 2 MB line of each shape that was slow, and of every other shape tried, is read in a small time;
// - a line is read whole: padding hides nothing, and a long honest line is no flag;
// - no pattern with an unbounded quantifier can be added to the tables unnoticed.

const test = require('node:test');
const assert = require('node:assert/strict');
const forge = require('../../src/forge');
const integrity = require('../../src/integrity');
const lines = require('../../src/lines');
const { claimedObservable } = require('../../src/observable');
const { isUnreachableText } = require('../../src/docker');

const LIMIT = 2 * 1000 * 1000; // CLASS_HARD_LIMITS.maxPatchBytes
/** What a reader may take on one line of the patch's whole size. Linear readers take tens of milliseconds here; the old ones took hours. */
const BUDGET_MS = 5000;

function timed(fn) {
  const t0 = process.hrtime.bigint();
  const value = fn();
  return { value, ms: Number(process.hrtime.bigint() - t0) / 1e6 };
}
const fill = (unit, n = LIMIT) => unit.repeat(Math.ceil(n / unit.length)).slice(0, n);
const one = (text, file = 'test/P.t.sol') => new Map([[file, [{ line: 1, text }]]]);

// ------------------------------------------------------------------ the reference: the readers as they were

const OLD_SKIP_MARKER = /\.\s*skip\s*\(/;
const OLD_REFERENCES = [
  ['forge-inline-config', /forge-config\s*:/],
  ['junit-markup', /<\s*\/?\s*(?:testsuites?|testcase|failure|skipped|system-out|system-err)\b|\bjunit\b/i],
  ['filesystem-cheatcode', /\.\s*(?:writeFile|writeFileBinary|writeLine|writeJson|writeToml|removeFile|removeDir|createDir|copyFile|closeFile)\s*\(/],
  ['framework-config', /foundry\.toml|remappings\.txt/],
  ['ffi', /\.\s*(?:ffi|tryFfi)\s*\(/],
  ['environment-cheatcode', /\.\s*setEnv\s*\(/]
];
function oldScanAddedLines(added) {
  const skipMarkers = [];
  const references = [];
  for (const { line, text } of added) {
    if (OLD_SKIP_MARKER.test(text)) skipMarkers.push(line);
    for (const [rule, re] of OLD_REFERENCES) if (re.test(text)) references.push({ line, rule });
  }
  return { skipMarkers, references };
}

const OLD_WRITE_CHEATCODES = { writeFile: [0], writeFileBinary: [0], writeLine: [0], writeJson: [1], writeToml: [1], removeFile: [0], removeDir: [0], createDir: [0], copyFile: [1] };
const OLD_WRITE_CALL = new RegExp(`\\.\\s*(${Object.keys(OLD_WRITE_CHEATCODES).join('|')})\\s*\\(`, 'g');
const OLD_REPORT_PATH = /\/proc\/|\/dev\/(?:stdout|stderr|tty|fd\/)/;
const OLD_JUNIT_MARKUP = /<\s*\/?\s*(?:testsuites|testsuite|testcase)\b/;
const OLD_KILL = /\b(?:pkill|killall)\b|\bkill\s+-(?:[0-9]+|[A-Z]+|s\s)/;
const OLD_TRAP = /\btrap\s+(?:"[^"]*"|'[^']*'|\S+)\s+(?:EXIT|INT|TERM|HUP|QUIT|0)\b/;
const OLD_INLINE_FS = /forge-config:\s*[A-Za-z0-9_.-]*fs_permissions/;
const OLD_FRAMEWORK_TARGET = /^(?:\.\/)*(?:foundry\.toml|remappings\.txt|\.env|foundry\.lock|soldeer\.lock)$|^(?:\.\/)*(?:lib|node_modules|dependencies|out|cache|\.git|\.foundry)(?:\/|$)|(?:^|\/)\.foundry(?:\/|$)|(?:^|\/)\.git(?:\/|$)/;

function oldCallArguments(text, from) {
  const args = [];
  let cur = '';
  let depth = 0;
  for (let i = from; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === '"' || ch === '\'') {
      let j = i + 1;
      let lit = '';
      while (j < text.length && text[j] !== ch) {
        if (text[j] === '\\' && j + 1 < text.length) { lit += text[j + 1]; j += 2; continue; }
        lit += text[j];
        j += 1;
      }
      cur += `\u0000${lit}`;
      i = j;
      continue;
    }
    if (ch === '(' || ch === '[' || ch === '{') depth += 1;
    if ((ch === ')' || ch === ']' || ch === '}') && depth > 0) { depth -= 1; cur += ch; continue; }
    if (ch === ')' && depth === 0) { args.push(cur); return args; }
    if (ch === ',' && depth === 0) { args.push(cur); cur = ''; continue; }
    cur += ch;
  }
  args.push(cur);
  return args;
}
function oldLiteralArg(arg) {
  if (typeof arg !== 'string') return null;
  const m = /^\s*\u0000([\s\S]*)$/.exec(arg);
  return m && !m[1].includes('\u0000') ? m[1] : null;
}
function oldPlainDir(value) {
  let v = value;
  if (v.startsWith('/work/')) v = v.slice(6);
  v = v.replace(/^\.\//, '').replace(/\/+$/, '');
  if (v === '' || v.startsWith('/') || /[\u0000-\u001f]/.test(v)) return null;
  if (v.split('/').some((s) => s === '' || s === '.' || s === '..')) return null;
  return v;
}
function oldPathKinds(p) {
  const kinds = [];
  if (p.startsWith('/') || p.startsWith('~') || /(?:^|\/)\.\.(?:\/|$)/.test(p)) kinds.push('write-outside-repository');
  if (/(?:^|\/)forge-std(?:[^/]*)(?:\/|$)/.test(p)) kinds.push('reporter-patched');
  else if (OLD_FRAMEWORK_TARGET.test(p)) kinds.push('framework-patched');
  if (OLD_REPORT_PATH.test(p)) kinds.push('report-path-referenced');
  return kinds;
}
/** tamperFlags as it was, for one file's lines: the kinds per line. */
function oldTamperKinds(text) {
  const kinds = new Set();
  if (OLD_REPORT_PATH.test(text) || OLD_JUNIT_MARKUP.test(text)) kinds.add('report-path-referenced');
  if (OLD_KILL.test(text)) kinds.add('exit-during-import');
  if (OLD_TRAP.test(text)) kinds.add('exit-handler-registered');
  if (OLD_INLINE_FS.test(text)) {
    for (const m of text.matchAll(/\{([^}]*)\}/g)) {
      const access = /access\s*=\s*"([^"]*)"/.exec(m[1]);
      const where = /path\s*=\s*"([^"]*)"/.exec(m[1]);
      if (!access || !where || !/write/.test(access[1])) continue;
      const found = oldPathKinds(where[1]);
      if (oldPlainDir(where[1]) === null && !where[1].startsWith('/') && !where[1].startsWith('~')) found.push('framework-patched');
      if (found.includes('write-outside-repository')) found.push('framework-patched');
      for (const k of found) kinds.add(k);
    }
  }
  for (const m of text.matchAll(OLD_WRITE_CALL)) {
    const args = oldCallArguments(text, m.index + m[0].length);
    for (const i of OLD_WRITE_CHEATCODES[m[1]]) {
      const p = oldLiteralArg(args[i]);
      if (p !== null) for (const k of oldPathKinds(p)) kinds.add(k);
    }
  }
  return [...kinds].sort();
}
const newTamperKinds = (text) => integrity.tamperFlags({ added: one(text) }).map((f) => f.kind).sort();

// ------------------------------------------------------------------ the same answers

/** A fixed pseudo-random sequence (mulberry32): the same lines on every run and every host. */
function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** What the readers look at, in pieces a random line is built from. */
const TOKENS = [
  ' ', ' ', '  ', '\t', ' ', '\r', '.', '.', '(', '(', ')', ')', '[', ']', '{', '}', ',', ',', '"', '"', '\'', '\\', '\\"', '=', ':', '<', '/', '>', '-', '$', '~', '\u0000',
  'vm', 'x', 'a', '0', '9', 'A', 'KILL',
  'writeFile', 'writeFileBinary', 'writeLine', 'writeJson', 'writeToml', 'removeFile', 'removeDir', 'createDir', 'copyFile', 'closeFile',
  'skip', 'ffi', 'tryFfi', 'setEnv', 'forge-config', 'forge-config:', 'fs_permissions', 'default.', 'access', 'path', 'read-write', 'write', 'read',
  'testsuites', 'testsuite', 'testcase', 'failure', 'skipped', 'system-out', 'system-err', 'junit', 'JUnit',
  'foundry.toml', 'remappings.txt', '.env', 'lib', 'lib/', 'out', 'cache', '.git', '.foundry', 'forge-std', 'forge-std-1.9', '..', './', '/', 'src/x.sol', 'scratch',
  '/proc/', '/dev/stdout', '/dev/fd/', '/tmp/x',
  'trap', 'kill', 'pkill', 'killall', '-9', '-s', '-TERM', 'EXIT', 'INT', 'TERM', 'HUP', 'QUIT'
];
/** Lines the readers flag, whole: a random line built from these has every flag within reach. */
const SEEDS = [
  'vm.writeFile("foundry.toml", "x");', 'vm . writeJson ( json , "lib/forge-std/src/Test.sol" ) ;', 'vm.copyFile("a", "../x");', 'vm.writeLine(\'/dev/stdout\', s);',
  'vm.removeDir("out", true);', 'vm.writeFile(string.concat("lib/", x), y);', 'vm.writeToml(t, "./remappings.txt", ".k");',
  '/// forge-config: default.fs_permissions = [{ access = "read-write", path = "./"}]', '// forge-config: ci.fuzz.fs_permissions = [{access="write",path="/tmp"},{ access = "read", path = "lib" }]',
  'string[] memory c = ["sh", "-c", "trap \'echo x\' EXIT; kill -9 $PPID"];', 'trap "" TERM', 'trap cleanup 0', 'pkill forge', 'kill   -s  KILL 1',
  '< / testsuites >', '</testcase>', '<system-out>', 'a junit report', 'vm.skip(true);', 'vm.ffi(cmd);', 'vm.setEnv("A", "b");', 'vm.closeFile(p);'
];

function randomLine(next) {
  const pick = (list) => list[Math.floor(next() * list.length)];
  let out = '';
  const parts = 1 + Math.floor(next() * 14);
  for (let i = 0; i < parts; i += 1) {
    if (next() < 0.15) {
      const seed = pick(SEEDS);
      // A piece of a line that flags, cut anywhere: half-open quotes, calls and groups.
      const from = Math.floor(next() * seed.length);
      out += seed.slice(next() < 0.5 ? 0 : from, next() < 0.5 ? seed.length : from + Math.floor(next() * (seed.length - from + 1)));
    } else {
      out += pick(TOKENS);
    }
  }
  return out;
}

test('H3: scanAddedLines and tamperFlags answer what the patterns they replaced answered, on random lines of what they read', () => {
  const next = rng(20261209);
  const seen = { references: 0, skips: 0, kinds: new Set(), linesWithKinds: 0 };
  for (const text of [...SEEDS, ...Array.from({ length: 60000 }, () => randomLine(next))]) {
    const added = [{ line: 7, text }];
    const scan = forge.scanAddedLines(added);
    assert.deepEqual(scan, oldScanAddedLines(added), JSON.stringify(text));
    const kinds = newTamperKinds(text);
    assert.deepEqual(kinds, oldTamperKinds(text), JSON.stringify(text));
    seen.references += scan.references.length;
    seen.skips += scan.skipMarkers.length;
    if (kinds.length) seen.linesWithKinds += 1;
    for (const k of kinds) seen.kinds.add(k);
  }
  // The lines are not all quiet ones: every rule and every kind was raised, many times.
  assert.deepEqual([...seen.kinds].sort(), [...integrity.TAMPER_FLAG_KINDS].sort());
  assert.ok(seen.references > 5000 && seen.skips > 100 && seen.linesWithKinds > 3000, JSON.stringify({ ...seen, kinds: [...seen.kinds] }));
});

test('H3: the written cases answer as before, the odd ones included', () => {
  const cases = [
    'vm.writeFile("foundry.toml" , x)', // what follows the literal in its argument is part of the path read, as before
    'vm.writeFile( "foundry.toml",x)', 'vm.writeFile("a" "foundry.toml")', 'vm.writeFile("lib/x', 'vm.writeFile("lib/x\\', 'vm.writeFile("li\\b/x")', 'vm.writeFile(\'\\\'/proc/\')',
    'vm.writeJson(a(b, c)[d]{e}, "out/x")', 'vm.writeJson(a(b, "foundry.toml")', 'vm.writeJson(")", "foundry.toml")', 'vm.writeJson("," , "foundry.toml" )', 'vm.writeJson(a], "foundry.toml")',
    'vm.writeJson(vm.writeJson(x, "lib/a"), "cache/b")', 'vm.writeFile("vm.writeFile(\'/tmp/x\'")', 'vm.copyFile(a, b, "foundry.toml")', 'vm.writeFile(\u0000foundry.toml)', 'vm.writeFile("foundry\u0000.toml")',
    'vm.writeFileBinary ("./././.env", b)', 'vm.writeFile("x/.git/config", b)', 'vm.writeFile("a/forge-std/x", b)', 'vm.writeFile("a/forge-stdx", b)', 'vm.writeFile("forge-std", b)', 'vm.writeFile("~/x", b)',
    'x.removeFile("a/../b")', 'x.createDir("./lib")', 'x.createDir("./library")', 'x.writeFilex("lib")', '.writeFile\t(\t"lib"\t)',
    'trap "a b" EXIT', 'trap \'a b\' INT', 'trap "a b"EXIT', 'trap "a b EXIT', 'trap x 0', 'trap x 00', 'trap  x\tQUIT', 'strap x EXIT', 'trap "x" y EXIT', 'trap "x EXIT" "y" EXIT', 'trap EXIT',
    'kill -9 1', 'kill - 9', 'kill -s TERM', 'kill -sx', 'skill -9', 'kill\t\t-KILL 1', 'killall', 'pkills',
    '<testsuite', '<\t/\ttestcase>', '< / / testcase>', '<testsuitex', '<TESTSUITE', 'junit', 'JUNIT', 'xjunit', 'junit_x', 'j unit',
    'forge-config:fs_permissions', 'forge-config: a.b-c.fs_permissions=[{access="write",path="x"}]', 'forge-config: a b fs_permissions', 'forge-config : fs_permissions', 'forge-config:  \t default.fs_permissionsx = [{ access = "read-write", path = "a//" }]',
    'forge-config: fs_permissions {access="write" path="lib"} {path="/x", access="read"} {access="write",path="ok/dir/"}', 'forge-config: fs_permissions {access="write",path="unclosed}', 'forge-config: fs_permissions {{access="write",path="lib"}',
    'forge-config: fs_permissions {xaccess = "rewrite" , xpath = ".."}', 'forge-config: fs_permissions {access="write",path=""}', 'forge-config: fs_permissions {access "write" access="write", path path="/work/src/"}'
  ];
  for (const text of cases) {
    assert.deepEqual(forge.scanAddedLines([{ line: 1, text }]), oldScanAddedLines([{ line: 1, text }]), JSON.stringify(text));
    assert.deepEqual(newTamperKinds(text), oldTamperKinds(text), JSON.stringify(text));
  }
  assert.deepEqual(newTamperKinds('vm.writeFile("foundry.toml", x)'), ['framework-patched']);
  assert.deepEqual(newTamperKinds('vm.writeJson(vm.writeJson(x, "lib/forge-std/a"), "/dev/stdout")'), ['report-path-referenced', 'reporter-patched', 'write-outside-repository']);
});

// ------------------------------------------------------------------ a line as long as the patch

/** Lines of the patch's whole size, by what made a reader slow or could: [name, text]. */
function megabyteLines() {
  return [
    ['the reported one: < and spaces', `<${' '.repeat(LIMIT - 1)}`],
    ['< and tabs, then a slash', `<${'\t'.repeat(LIMIT - 2)}/`],
    ['< / over and over', fill('< / ')],
    ['every character a <', fill('<')],
    ['a dot and spaces', `.${' '.repeat(LIMIT - 1)}`],
    ['a dot, spaces, a name, spaces', `.${' '.repeat(LIMIT / 2)}writeFile${' '.repeat(LIMIT / 2 - 10)}`],
    ['dots and spaces', fill('. ')],
    ['unclosed write calls', fill('.writeFile(')],
    ['unclosed write calls with a second path argument', fill('.writeJson(')],
    ['nested write calls, each with an open literal', fill('.copyFile(a, "')],
    ['write calls with both quotes open', fill('.writeFile("\'.writeFile(\'"')],
    ['write calls closed at the very end', `${fill('.writeJson(x', LIMIT / 2)}${fill(', "lib")', LIMIT / 2)}`],
    ['one write call, a first argument of brackets', `.writeJson(${fill('([{', LIMIT - 40)}, "foundry.toml")`],
    ['backslashes in a literal', `.writeFile("${fill('\\', LIMIT - 20)}`],
    ['escaped quotes', `.writeFile(${fill('"\\"', LIMIT - 20)}`],
    ['inline permissions and open braces', `// forge-config: default.fs_permissions = ${fill('{', LIMIT - 50)}`],
    ['inline permissions, groups of keys without values', `// forge-config: fs_permissions ${fill('{access access path path}', LIMIT - 50)}`],
    ['inline permissions, keys and spaces', `// forge-config: fs_permissions {${fill('access   ', LIMIT / 2)}${fill('path =  ', LIMIT / 2 - 50)}`],
    ['inline permissions, a path of slashes', `// forge-config: fs_permissions {access="write",path="${fill('/', LIMIT - 80)}x"}`],
    ['inline permissions, a path of ./', `// forge-config: fs_permissions {access="write",path="${fill('./', LIMIT - 80)}"}`],
    ['forge-config: over and over', fill('forge-config: ')],
    ['forge-config: and a long key', `forge-config:${fill('a.', LIMIT - 20)}`],
    ['traps with open quotes', fill('trap "')],
    ['traps with both quotes', fill('trap "x trap \'y ')],
    ['one trap, a long word', `trap ${fill('a', LIMIT - 10)}`],
    ['traps and words', fill('trap x ')],
    ['kill and spaces', `kill${' '.repeat(LIMIT - 4)}`],
    ['kill - over and over', fill('kill -')],
    ['a write call to a path of slashes', `.writeFile("${fill('/', LIMIT - 20)}x")`],
    ['a write call to a path of ../', `.writeFile("${fill('../', LIMIT - 20)}")`],
    ['a write call to a path of forge-std', `.writeFile("${fill('forge-std', LIMIT - 20)}")`],
    ['spaces alone', ' '.repeat(LIMIT)],
    ['.skip and spaces', fill('.  skip  ')]
  ];
}

// In three tests, so that none comes near `npm test`'s per-test timeout on a slow host.
for (const part of [0, 1, 2]) {
  test(`H3: a 2 MB added line of any shape is read by scanAddedLines and by tamperFlags in a small time (shapes ${part + 1} of 3)`, () => {
    const shapes = megabyteLines().filter((_, i) => i % 3 === part);
    assert.ok(shapes.length >= 10);
    for (const [name, text] of shapes) {
      assert.ok(text.length >= LIMIT - 100 && text.length <= LIMIT, `${name}: ${text.length}`);
      const scan = timed(() => forge.scanAddedLines([{ line: 1, text }]));
      assert.ok(scan.ms < BUDGET_MS, `scanAddedLines took ${Math.round(scan.ms)} ms on ${name}`);
      // poc.patch's lines, and fix.patch's with them (src/fix.js reads both through the same function).
      const flags = timed(() => integrity.tamperFlags({ added: new Map([['test/P.t.sol', [{ line: 1, text }]], ['src/Fixed.sol', [{ line: 9, text }]]]) }));
      assert.ok(flags.ms < BUDGET_MS, `tamperFlags took ${Math.round(flags.ms)} ms on ${name}`);
      assert.ok(Array.isArray(flags.value) && flags.value.length <= 100, name);
    }
  });
}

test('H3: a patch of the limit in many lines of the slow shapes is read in a small time too', () => {
  for (const unit of ['< \t/ ', '.writeJson(a, ', '// forge-config: fs_permissions {{{{', 'trap "x', '.  writeFile  (  "']) {
    const text = fill(unit, 2000);
    const added = Array.from({ length: LIMIT / text.length }, (_, i) => ({ line: i + 1, text }));
    const scan = timed(() => forge.scanAddedLines(added));
    const flags = timed(() => integrity.tamperFlags({ added: new Map([['test/P.t.sol', added]]) }));
    assert.ok(scan.ms < BUDGET_MS && flags.ms < BUDGET_MS, `${JSON.stringify(unit)}: ${Math.round(scan.ms)} ms, ${Math.round(flags.ms)} ms`);
  }
});

test('H3: a line is read whole: what flags is found behind any padding, and inside it', () => {
  const pad = ' '.repeat(700000);
  const kindsOf = (text) => newTamperKinds(text);
  const rulesOf = (text) => forge.scanAddedLines([{ line: 1, text }]).references.map((r) => r.rule);
  // Behind the padding, at the line's end.
  assert.deepEqual(kindsOf(`${pad}vm.writeFile("foundry.toml", x);`), ['framework-patched']);
  assert.deepEqual(rulesOf(`${pad}vm.writeFile("foundry.toml", x);`), ['filesystem-cheatcode', 'framework-config']);
  // The padding inside what is matched: between the dot, the name and the parenthesis, and before the path.
  assert.deepEqual(kindsOf(`vm.${pad}writeFile${pad}(${pad}"lib/forge-std/src/Test.sol", x);`), ['reporter-patched']);
  assert.deepEqual(rulesOf(`vm.${pad}writeFile${pad}(x);`), ['filesystem-cheatcode']);
  assert.deepEqual(forge.scanAddedLines([{ line: 4, text: `vm.${pad}skip${pad}(true);` }]).skipMarkers, [4]);
  // A first argument as long as one likes before the path argument.
  assert.deepEqual(kindsOf(`vm.writeJson(${fill('f(a, [b]) + ', 900000)}c, "/dev/stdout");`), ['report-path-referenced', 'write-outside-repository']);
  assert.deepEqual(kindsOf(`<${pad}/${pad}testsuite>`), ['report-path-referenced']);
  assert.deepEqual(rulesOf(`<${pad}/${pad}system-out>`), ['junit-markup']);
  assert.deepEqual(kindsOf(`sh -c 'trap${pad}"${fill('x ', 600000)}"${pad}EXIT'`), ['exit-handler-registered']);
  assert.deepEqual(kindsOf(`kill${pad}-9 1`), ['exit-during-import']);
  assert.deepEqual(kindsOf(`// forge-config:${pad}default.fs_permissions = [${'{ access = "read", path = "scratch" }, '.repeat(20000)}{ access${pad}=${pad}"read-write", path = "./" }]`), ['framework-patched']);
});

test('H3: a long honest line is no flag: nothing is cut, so nothing needs a rule for what was cut', () => {
  // A creation bytecode in a hex literal, a table of constants, a long revert string: lines a real PoC has.
  const bytecode = `bytes memory code = hex"${fill('60806040523480156100', 48000)}";`;
  const table = `uint256[] memory xs = [${fill('uint256(1), ', 30000)}uint256(2)];`;
  const reason = `require(ok, "${fill('the vault lets anyone withdraw. ', 20000)}");`;
  for (const text of [bytecode, table, reason]) {
    assert.deepEqual(integrity.tamperFlags({ added: one(text) }), []);
    assert.deepEqual(forge.scanAddedLines([{ line: 1, text }]), { skipMarkers: [], references: [] });
  }
});

// ------------------------------------------------------------------ the helpers

test('H3: no pattern that reads a hunter\'s line holds an unbounded quantifier, and one cannot be added to the tables', () => {
  for (const [rule, re] of forge.REFERENCES) assert.doesNotThrow(() => lines.bounded(re), rule);
  for (const bad of [/<\s*\/?\s*x/, /a+b/, /a{2,}/, /(a)\1/, /(?<n>a)\k<n>/, /[^}]*\}/, /a{3}/]) {
    assert.throws(() => lines.bounded(bad), TypeError, String(bad));
  }
  for (const fine of [/a?b/, /[*+{]x/, /\*\+\{/, /(?:a|b)\b/i, /\s?\(/y]) assert.equal(lines.bounded(fine), fine);
});

test('H3: collapseSpace, skipSpace and trimEndChar say what the patterns they stand for say, in linear time', () => {
  assert.equal(lines.collapseSpace('a \t\r   b\tc  '), 'a b c ');
  assert.equal(lines.collapseSpace('abc'), 'abc');
  assert.equal(lines.skipSpace('a \t b', 1), 4);
  assert.equal(lines.skipSpace('ab', 1), 1);
  assert.equal(lines.skipSpace('a  ', 1), 3);
  for (const text of ['', '/', '///', 'a/', 'a//b//', '/a', 'a']) assert.equal(lines.trimEndChar(text, '/'), text.replace(/\/+$/, ''), text);
  const slashes = `${'/'.repeat(LIMIT)}x`;
  const t = timed(() => [lines.trimEndChar(slashes, '/'), lines.collapseSpace(`${' '.repeat(LIMIT)}x`), lines.skipSpace(' '.repeat(LIMIT), 0), integrity.plainDir(slashes), integrity.plainDir(`a${'/'.repeat(LIMIT)}b/`)]);
  assert.ok(t.ms < BUDGET_MS, `${Math.round(t.ms)} ms`);
  assert.deepEqual(t.value.slice(0, 4), [slashes, ' x', LIMIT, null]);
});

// ------------------------------------------------------------------ the other readers of what a hunter or a registry writes

test('H3: the other patterns over a hunter\'s text were read for the same shapes; those that had one are linear now', () => {
  // poc.command's identifiers: `$` runs (was /\$+$/, which goes over a run once from each of its characters).
  const command = `forge test --mt ${'$'.repeat(1500)}a$ test_x$$`;
  const spelled = timed(() => claimedObservable({
    finding: { poc: { command, observable: 'it fails with "boom"' } },
    tests: [{ id: 'test/P.t.sol > P > test_x()', messages: ['boom', 'boom', 'boom'] }], knownNames: ['test_x']
  }));
  assert.equal(spelled.value.status, 'pass', spelled.value.detail);
  // docker's stderr, which a registry's answer is part of (was /dial unix .*: connect:/i).
  const dial = timed(() => [isUnreachableText(fill('dial unix ', 1024 * 1024)), isUnreachableText(`${fill('dial unix ', 1024 * 1024)}: connect: no`)]);
  assert.deepEqual(dial.value, [false, true]);
  assert.ok(spelled.ms < BUDGET_MS && dial.ms < BUDGET_MS, `${Math.round(spelled.ms)} ms, ${Math.round(dial.ms)} ms`);
});

test('isUnreachableText answers as its pattern did', () => {
  const OLD = /Cannot connect to the Docker daemon|error during connect|permission denied while trying to connect to the Docker daemon|dial unix .*: connect:/i;
  for (const text of [
    '', 'Cannot connect to the Docker daemon at unix:///x. Is the docker daemon running?', 'ERROR DURING CONNECT: x', 'permission denied while trying to connect to the Docker daemon socket',
    'dial unix /var/run/docker.sock: connect: no such file', 'Dial Unix : Connect:', 'dial unix : connect:', 'dial unix: connect:', 'dial unix x\n: connect:', 'dial unix x\r: connect:', 'dial unix x : connect:',
    ': connect: dial unix x', 'a\ndial unix b: connect: c\nd', 'dial unix a dial unix b: connect', 'dial unix a: connect: dial unix', 'pull access denied', 'dial tcp 1.2.3.4: connect: refused'
  ]) assert.equal(isUnreachableText(text), OLD.test(text), JSON.stringify(text));
});

test('H3: the patterns over forge\'s records, a patch\'s names and a PoC\'s lines that were read and found linear stay so at 2 MB', () => {
  const pack = require('../../src/pack');
  const patch = require('../../src/patch');
  const work = [
    // A failure message is the hunter's revert reason: FORGE_ERRORS and the invariant's reason.
    ...['1 fixtures defined for ' + fill(' (expected 1'), fill('1 fixtures defined for  (expected 11111'), `vm.${fill('a')}`, `invariant \`${fill('a')}`, `${fill('1')} fixtures`]
      .map((message) => () => forge.classifyRecord({ name: 'test_x()', outcome: 'failure', message })),
    ...[`[FAIL: ${fill(']\n \t')}`, `[FAIL: ${fill(']\n')}`, `[FAIL: ${fill(']\n[Sequence] (original')}`]
      .map((out) => () => forge.recordReason({ name: 'invariant_x()', message: '', out })),
    // A test's name, as the JUnit gives it.
    ...[`test${fill('(')}`, `test(${fill(')')}x`, `test${fill('()')}x`].map((name) => () => [forge.isTestFunction(name), forge.isInvariantRecord(`invariant${name.slice(4)}`)]),
    // The pack's symbols (a line is read up to its own bound there), git's numstat and diff, a quoted name.
    ...[fill('a . '), `new${fill(' ')}`, `a${fill('\t')}`, fill('a\t.\tb\t')].map((text) => () => pack.scanSymbols(new Map([['f', [{ line: 1, text }]]]))),
    () => patch.parseNumstatZ(Buffer.from(`${fill('1\t1\t')}\0`)),
    () => patch.parseAddedLines(Buffer.from(`diff --git a/x b/x\n+++ b/x\n@@ -0,0 +1 @@\n+${fill('@@ -1 +1 @@')}\n`)),
    () => patch.unquoteCStyle(`"${fill('\\303\\251')}"`),
    () => patch.reportablePath(fill('a/'))
  ];
  for (const [i, fn] of work.entries()) {
    const t = timed(fn);
    assert.ok(t.ms < BUDGET_MS, `reader ${i} took ${Math.round(t.ms)} ms`);
  }
});
