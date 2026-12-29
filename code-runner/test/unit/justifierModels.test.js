'use strict';

// installer/util/justifier-models.json: the justifier models this release's installer offers. Held here, where
// @verdikta/common is installed at the release's pin: every offered model is one common names for an active class or
// for a code-review class, so a model common drops (because its provider retired it) fails this test at the bump and
// the menu is refreshed then. In December 2026 the menu's first entry, the default of every unattended install, was a
// model its provider had retired, and nothing in the repository could have said so.
//
// What this does not show: that a provider answers for a model today. installer/util/justifier-check.sh asks.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const common = require('@verdikta/common');

const REPO = path.join(__dirname, '..', '..', '..');
const FILE = path.join(REPO, 'installer', 'util', 'justifier-models.json');
const TOOL = path.join(REPO, 'installer', 'util', 'justifier-models.py');
const LISTING = JSON.parse(fs.readFileSync(FILE, 'utf8'));

// provider (lower case) + model, for every model common names: the class map's active classes, the code classes.
function namedByCommon() {
  const named = new Set();
  for (const entry of common.classMap.listClasses()) {
    const cls = common.classMap.getClass(Number(entry.id));
    if (!cls || cls.status !== 'ACTIVE' || !Array.isArray(cls.models)) continue;
    for (const m of cls.models) named.add(`${String(m.provider).toLowerCase()}:${m.model}`);
  }
  for (const cls of Object.values(common.codeReview.CODE_CLASSES)) {
    for (const m of cls.models || []) named.add(`${String(m.provider).toLowerCase()}:${m.model}`);
  }
  return named;
}

test('every offered justifier model is one this release\'s common names', () => {
  const named = namedByCommon();
  assert.ok(named.size > 0, 'common names models');
  for (const m of LISTING.models) {
    assert.ok(
      named.has(`${m.provider.toLowerCase()}:${m.model}`),
      `${m.provider}:${m.model} (choice ${m.choice}) is named by no active class and no code class of the pinned @verdikta/common: ` +
        'if its provider retired it, move it to "retired" in installer/util/justifier-models.json and offer another',
    );
  }
});

test('no model this release calls retired is one common still names', () => {
  const named = namedByCommon();
  for (const r of LISTING.retired) {
    assert.ok(!named.has(`${r.provider.toLowerCase()}:${r.model}`), `${r.provider}:${r.model} is retired here and named by common`);
  }
});

test('a code-class node can reach the default: it is a juror of a code class or a model of the default text class', () => {
  // The first entry is what an operator with an OpenAI or an OpenRouter key gets without asking.
  const first = LISTING.models[0];
  const code = Object.values(common.codeReview.CODE_CLASSES).some((cls) =>
    (cls.models || []).some((m) => String(m.provider).toLowerCase() === first.provider.toLowerCase() && m.model === first.model));
  assert.ok(code, `${first.provider}:${first.model} is in a code class's models`);
});

test('the reader accepts the shipped file, and the menu is the file', () => {
  const menu = execFileSync('python3', [TOOL, 'menu'], { encoding: 'utf8' }).trim().split('\n').map((l) => l.split('\t'));
  assert.deepEqual(menu.map((l) => `${l[0]}|${l[1]}|${l[2]}`), LISTING.models.map((m) => `${m.choice}|${m.provider}|${m.model}`));
  assert.equal(execFileSync('python3', [TOOL, 'check'], { encoding: 'utf8' }).trim(), `${LISTING.models.length} models offered, ${LISTING.retired.length} retired`);
});
