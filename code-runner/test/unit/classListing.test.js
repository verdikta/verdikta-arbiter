'use strict';

// installer/util/class-listing.js: the classes this release can serve, as data a tool reads before anything is
// installed. Held here, where @verdikta/common is installed at the release's pin: the shipped file must be what that
// common and installer/config/class-policy.json give, so a class added to common appears at the next release and no
// tool carries a table of class numbers.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const common = require('@verdikta/common');

const REPO = path.join(__dirname, '..', '..', '..');
const { buildListing, needsOf, SCHEMA, PROVIDER_ANSWERS, NAME_MAX, WORDS_MAX } = require(path.join(REPO, 'installer', 'util', 'class-listing.js'));
const POLICY = JSON.parse(fs.readFileSync(path.join(REPO, 'installer', 'config', 'class-policy.json'), 'utf8'));
const SHIPPED = JSON.parse(fs.readFileSync(path.join(REPO, 'installer', 'util', 'class-listing.json'), 'utf8'));
const COMMON_VERSION = require('@verdikta/common/package.json').version;

test('the shipped listing is what this release\'s common and the policy give', () => {
  const built = buildListing({ common, commonVersion: COMMON_VERSION, policy: POLICY });
  assert.deepEqual(SHIPPED, JSON.parse(JSON.stringify(built)), 'run: node installer/util/class-listing.js write');
  assert.equal(SHIPPED.schema, SCHEMA);
});

test('every class of common\'s class map and every code class is listed, with what it needs', () => {
  const ids = new Set(SHIPPED.classes.map((c) => c.id));
  for (const entry of common.classMap.listClasses()) assert.ok(ids.has(Number(entry.id)), `class ${entry.id} of the class map`);
  for (const id of common.codeReview.CODE_CLASS_IDS) {
    const c = SHIPPED.classes.find((x) => x.id === Number(id));
    assert.ok(c, `code class ${id}`);
    assert.equal(c.codeReview, 'always');
    assert.ok(c.exclusiveGroup, 'code classes never share a job');
    // Every juror of the code panels is required, and one of them has no route but OpenRouter.
    assert.ok(c.needs.answers.some((g) => g.anyOf.length === 1 && g.anyOf[0] === PROVIDER_ANSWERS.openrouter));
  }
  const groups = SHIPPED.classes.filter((c) => c.exclusiveGroup).map((c) => c.exclusiveGroup);
  assert.equal(new Set(groups).size, 1, 'the code classes are one group');
});

test('every answer the listing names is an answer the installer takes', () => {
  const example = fs.readFileSync(path.join(REPO, 'installer', 'config', 'unattended.env.example'), 'utf8');
  for (const c of SHIPPED.classes) {
    for (const g of [...c.needs.answers, ...c.needs.answersWithSandbox]) {
      assert.ok(g.anyOf.length >= 1);
      for (const key of g.anyOf) assert.match(example, new RegExp(`^#?${key}=`, 'm'), `${key} (class ${c.id})`);
    }
  }
});

test('the policy\'s reserved class is the installer\'s canary class, and the default class exists', () => {
  const gate = fs.readFileSync(path.join(REPO, 'installer', 'util', 'code-review-check.js'), 'utf8');
  const canary = Number(/const CANARY_CLASS = (\d+);/.exec(gate)[1]);
  const reserved = SHIPPED.classes.filter((c) => c.reserved);
  assert.deepEqual(reserved.map((c) => c.id), [canary]);
  assert.equal(reserved[0].codeReview, 'with-sandbox');
  assert.ok(reserved[0].needs.answersWithSandbox.length > 0, 'with the sandbox it judges claims: the code jurors\' keys');
  for (const id of SHIPPED.defaultClassIds) assert.ok(SHIPPED.classes.some((c) => c.id === id && !c.reserved));
});

test('a class nobody has heard of comes out of the data: a made-up common and a made-up policy', () => {
  const fake = {
    classMap: {
      getMapVersion: () => '9.9.9',
      listClasses: () => [{ id: 777n, status: 'ACTIVE', name: 'Made-up text class' }],
      getClass: () => ({ description: 'A class that exists only in this test.', models: [{ provider: 'OpenAI' }, { provider: 'grok' }, { provider: 'nebula' }, { provider: 'Ollama' }] })
    },
    codeReview: {
      CODE_CLASSES: { tier: { classId: 990, enabled: true, name: 'Made-up code class', description: 'x' } },
      CODE_SOMETHING_PANEL: { AI_NODES: [{ AI_PROVIDER: 'openrouter' }, { AI_PROVIDER: 'Anthropic' }] },
      NOT_A_PANEL: { AI_NODES: [{ AI_PROVIDER: 'hyperbolic' }] }
    }
  };
  const policy = { defaultClassIds: [777], extraClasses: [{ id: 4242, name: 'Made-up reserved', reserved: { for: 'the test' }, codeReview: 'with-sandbox', textRequestsLike: 777 }] };
  const l = buildListing({ common: fake, commonVersion: '0.0.0-test', policy });
  assert.deepEqual(l.classes.map((c) => c.id), [777, 990, 4242]);
  const [text, code, extra] = l.classes;
  assert.equal(text.codeReview, 'never');
  assert.equal(text.needs.ollama, true);
  assert.deepEqual(text.needs.answers.map((g) => g.provider), ['openai', 'xai']);
  assert.deepEqual(text.needs.answers[0].anyOf, ['VA_OPENAI_API_KEY', 'VA_OPENROUTER_API_KEY']);
  assert.deepEqual(text.unknownProviders, ['nebula'], 'a provider with no installer answer is named, not dropped');
  assert.equal(code.codeReview, 'always');
  assert.equal(code.status, 'ACTIVE');
  assert.deepEqual(code.needs.answers.map((g) => g.anyOf), [['VA_ANTHROPIC_API_KEY', 'VA_OPENROUTER_API_KEY'], ['VA_OPENROUTER_API_KEY']]);
  assert.deepEqual(extra.reserved, { for: 'the test' });
  assert.equal(extra.kind, 'text+code');
  assert.deepEqual(extra.needs.answers, text.needs.answers);
  assert.deepEqual(extra.needs.answersWithSandbox, code.needs.answers);
  assert.deepEqual(l.defaultClassIds, [777]);
  assert.deepEqual(needsOf([]).answers, []);
});

test('every text field is one bounded line, whatever common or the policy hold: a reader never has to drop the listing for one of them', () => {
  const long = `Line one\nline two\t${'x'.repeat(5000)}`;
  const fake = {
    classMap: {
      getMapVersion: () => '1',
      listClasses: () => [{ id: 777n, status: long, name: long }],
      getClass: () => ({ description: long, models: [] })
    },
    codeReview: { CODE_CLASSES: { tier: { classId: 990, enabled: false, name: long, description: long } } }
  };
  const policy = { defaultClassIds: [777], extraClasses: [{ id: 4242, name: long, description: long, reserved: { for: long }, codeReview: 'never' }] };
  const l = buildListing({ common: fake, commonVersion: '0', policy });
  const oneLine = (text, max, what) => {
    assert.ok(text.length <= max, `${what}: ${text.length} characters`);
    assert.doesNotMatch(text, /[\n\r\t]/, what);
  };
  for (const c of l.classes) {
    oneLine(c.name, NAME_MAX, `name of ${c.id}`);
    oneLine(c.status, NAME_MAX, `status of ${c.id}`);
    oneLine(c.description, WORDS_MAX, `description of ${c.id}`);
    if (c.reserved) oneLine(c.reserved.for, NAME_MAX, `reserved.for of ${c.id}`);
  }
  assert.ok(l.classes.find((c) => c.id === 4242).reserved, 'a reserved class stays reserved');
  // And the shipped listing is inside the same limits.
  for (const c of SHIPPED.classes) {
    oneLine(c.name, NAME_MAX, `shipped name of ${c.id}`);
    oneLine(c.description, WORDS_MAX, `shipped description of ${c.id}`);
  }
});
