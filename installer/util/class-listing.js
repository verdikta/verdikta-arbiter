#!/usr/bin/env node

/**
 * The classes an arbiter of this release can serve, as data.
 *
 *   class-listing.js print [--common DIR] [--install-dir D] [--policy FILE]   the listing, as JSON
 *   class-listing.js check [--file F]    is the shipped listing what this release's common gives? exit 0, or 1 with why
 *   class-listing.js write [--file F]    write it (after a @verdikta/common bump, or a change to the policy)
 *
 * Why it exists: a tool or an agent that installs and registers arbiters has to know what a class
 * is and what it needs (which provider keys, whether the node must have the code-review sandbox,
 * whether two classes may share a job, whether a class is reserved) BEFORE anything is installed,
 * and classes change. A table of class numbers inside such a tool is out of date the day a class is
 * added: one already missed class 132. So the release says it, in one file a tool can fetch with
 * nothing else of the repository: installer/util/class-listing.json.
 *
 * Where the facts come from:
 *   - text classes: @verdikta/common's class map (id, name, status, the providers of its models);
 *   - code classes: @verdikta/common's codeReview.CODE_CLASSES, and the jurors of its code panels
 *     (every juror of a panel is required: code-review-check.js, ai.code_jurors);
 *   - what common does not say (the canary class, the default class): installer/config/class-policy.json.
 * A test holds the shipped file to this release's pinned common (code-runner/test/unit/classListing.test.js),
 * so a class added to common appears here at the next release, and no tool needs a release of its own.
 *
 * The installer's registration gate still judges the sandbox (register-oracle.sh,
 * code-review-check.js gate): this file tells a tool what to expect and what to tell an owner, and
 * decides nothing. Two of its facts are checked by nothing in the installer: which provider keys a
 * class needs, and that a class is reserved. A tool that reads the listing is where those are held.
 *
 * Every text field is one line of bounded length (NAME_MAX, WORDS_MAX): a tool puts them into a
 * plan an owner approves, and a reader that limits what it takes must never have to drop the
 * listing for one long name.
 */

const fs = require('fs');
const path = require('path');

const SCHEMA = 'verdikta.class-listing/1';
const HERE = __dirname;
const DEFAULT_FILE = path.join(HERE, 'class-listing.json');
const DEFAULT_POLICY = path.join(HERE, '..', 'config', 'class-policy.json');

/** The installer answer that carries each provider's key (installer/config/unattended.env.example). */
const PROVIDER_ANSWERS = {
  openai: 'VA_OPENAI_API_KEY',
  anthropic: 'VA_ANTHROPIC_API_KEY',
  xai: 'VA_XAI_API_KEY',
  hyperbolic: 'VA_HYPERBOLIC_API_KEY',
  openrouter: 'VA_OPENROUTER_API_KEY'
};
/** Provider names as manifests and class data spell them (ai-node/src/lib/llm/llm-factory.ts). */
const PROVIDER_ALIASES = { grok: 'xai', 'hyperbolic api': 'hyperbolic', 'open-source': 'ollama' };
/** The AI Node's gateway sends any class to OpenRouter when its own key is missing; Ollama is local. */
const OPENROUTER = 'openrouter';
const LOCAL = 'ollama';
/** Code classes are price tiers of one service: a job on two of them is eligible for both (code-review-check.js gate). */
const CODE_GROUP = 'code-class';

function providerName(raw) {
  const name = String(raw || '').trim().toLowerCase();
  return PROVIDER_ALIASES[name] || name;
}

/** What a set of providers asks of a node: one group of answers per provider, any one of which serves it. */
function needsOf(providers) {
  const names = [...new Set(providers.map(providerName))].filter(Boolean).sort();
  const answers = [];
  const unknownProviders = [];
  for (const name of names) {
    if (name === LOCAL) continue;
    if (!PROVIDER_ANSWERS[name]) {
      unknownProviders.push(name);
    } else if (name === OPENROUTER) {
      answers.push({ provider: name, anyOf: [PROVIDER_ANSWERS[name]], why: 'a model of this class has no route but OpenRouter' });
    } else {
      answers.push({ provider: name, anyOf: [PROVIDER_ANSWERS[name], PROVIDER_ANSWERS[OPENROUTER]], why: `${name} models, on their own key or through OpenRouter` });
    }
  }
  return { ollama: names.includes(LOCAL), answers, unknownProviders };
}

/** The longest name, status or group, and the longest description, this file writes. */
const NAME_MAX = 120;
const WORDS_MAX = 300;

function short(text, max = WORDS_MAX) {
  const s = String(text || '').replace(/\s+/g, ' ').trim();
  return s.length > max ? `${s.slice(0, max - 1)}…` : s;
}

/** Every juror of common's code panels: a node that judges claims must serve them all. */
function codePanelProviders(codeReview) {
  const providers = [];
  for (const [key, value] of Object.entries(codeReview || {})) {
    if (!/^CODE_[A-Z_]*PANEL$/.test(key) || !value || !Array.isArray(value.AI_NODES)) continue;
    for (const node of value.AI_NODES) providers.push(node.AI_PROVIDER);
  }
  return providers;
}

/**
 * @param {object} o
 * @param {object} o.common - @verdikta/common (classMap, codeReview)
 * @param {string} o.commonVersion
 * @param {object} o.policy - installer/config/class-policy.json
 */
function buildListing({ common, commonVersion, policy }) {
  const { classMap, codeReview } = common;
  const byId = new Map();
  const codeNeeds = needsOf(codePanelProviders(codeReview));

  for (const entry of classMap.listClasses()) {
    const id = Number(entry.id);
    const full = classMap.getClass(id) || {};
    const needs = needsOf((full.models || []).map((m) => m.provider));
    byId.set(id, {
      id,
      name: short(entry.name, NAME_MAX),
      status: short(entry.status, NAME_MAX),
      kind: 'text',
      description: short(full.description),
      codeReview: 'never',
      exclusiveGroup: null,
      reserved: null,
      needs: { ollama: needs.ollama, answers: needs.answers, answersWithSandbox: [] },
      ...(needs.unknownProviders.length ? { unknownProviders: needs.unknownProviders } : {})
    });
  }

  for (const c of Object.values((codeReview && codeReview.CODE_CLASSES) || {})) {
    const id = Number(c.classId);
    byId.set(id, {
      id,
      name: short(c.name, NAME_MAX),
      // Common's own word: a code class is "enabled" once it is in the public class map too.
      status: c.enabled ? 'ACTIVE' : 'NOT_IN_CLASS_MAP',
      kind: 'code',
      description: short(c.description),
      codeReview: 'always',
      exclusiveGroup: CODE_GROUP,
      reserved: null,
      needs: { ollama: codeNeeds.ollama, answers: codeNeeds.answers, answersWithSandbox: [] },
      ...(codeNeeds.unknownProviders.length ? { unknownProviders: codeNeeds.unknownProviders } : {})
    });
  }

  for (const extra of policy.extraClasses || []) {
    const id = Number(extra.id);
    const like = byId.get(Number(extra.textRequestsLike));
    const withSandbox = extra.codeReview === 'with-sandbox';
    byId.set(id, {
      id,
      name: short(extra.name, NAME_MAX),
      status: 'ACTIVE',
      kind: withSandbox ? 'text+code' : extra.codeReview === 'always' ? 'code' : 'text',
      description: short(extra.description),
      codeReview: extra.codeReview || 'never',
      exclusiveGroup: extra.codeReview === 'always' ? CODE_GROUP : null,
      reserved: extra.reserved ? { for: short(extra.reserved.for, NAME_MAX) } : null,
      needs: {
        ollama: like ? like.needs.ollama : false,
        answers: extra.codeReview === 'always' ? codeNeeds.answers : like ? like.needs.answers : [],
        answersWithSandbox: withSandbox ? codeNeeds.answers : []
      }
    });
  }

  return {
    schema: SCHEMA,
    about: 'The classes an arbiter of this release can serve and what each needs. Generated by installer/util/class-listing.js from @verdikta/common and installer/config/class-policy.json: do not edit by hand. This file decides nothing: the installer\'s registration gate judges the sandbox, and nothing in the installer checks the keys a class needs or that a class is reserved, so a tool that reads this file is where those two are held.',
    from: { common: commonVersion, classMap: String(classMap.getMapVersion()) },
    fields: {
      codeReview: 'never: text requests only. always: stake claims, so the node needs the code-review sandbox. with-sandbox: text requests, and stake claims too once the node has the sandbox.',
      exclusiveGroup: 'two classes with the same group never go on the same jobs: each needs jobs of its own (VA_REGISTER_JOB_IDS names the jobs of one registration).',
      reserved: 'not for an operator\'s node; `for` says whose it is.',
      'needs.answers': 'each entry is one provider the class needs; any one of its anyOf installer answers serves it.',
      'needs.answersWithSandbox': 'needed as well once the node has the code-review sandbox.',
      'needs.ollama': 'the class uses local Ollama models, which the installer does not install.'
    },
    rules: {
      // install.sh registers at its phase 9 and sets the sandbox up after it; the registration gate needs the sandbox's pass.
      claimClassesRegisterAfterInstall: true
    },
    defaultClassIds: (policy.defaultClassIds || []).map(Number),
    classes: [...byId.values()].sort((a, b) => a.id - b.id)
  };
}

function loadCommon(o) {
  const candidates = [];
  if (o.common) candidates.push(o.common);
  const roots = o.installDir ? [o.installDir] : [path.join(HERE, '..', '..')];
  for (const root of roots) {
    for (const component of ['code-runner', 'ai-node', 'external-adapter']) {
      candidates.push(path.join(root, component, 'node_modules', '@verdikta', 'common'));
    }
  }
  for (const dir of candidates) {
    try {
      return { common: require(dir), commonVersion: JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8')).version };
    } catch (_error) {
      // the next one
    }
  }
  throw new Error(`no @verdikta/common found (looked in ${candidates.join(', ')}): install a component's dependencies first, or pass --common DIR`);
}

function parseArgs(argv) {
  const [command, ...rest] = argv;
  const o = { command };
  for (let i = 0; i < rest.length; i += 2) {
    if (!rest[i].startsWith('--') || rest[i + 1] === undefined) throw new Error(`bad argument ${rest[i]}`);
    o[rest[i].slice(2).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = rest[i + 1];
  }
  return o;
}

function render(listing) {
  return `${JSON.stringify(listing, null, 2)}\n`;
}

function main(argv) {
  const o = parseArgs(argv);
  if (!['print', 'check', 'write'].includes(o.command)) {
    process.stderr.write('class-listing: print | check | write (see the head of this file)\n');
    return 64;
  }
  const policy = JSON.parse(fs.readFileSync(o.policy || DEFAULT_POLICY, 'utf8'));
  const text = render(buildListing({ ...loadCommon(o), policy }));
  const file = o.file || DEFAULT_FILE;
  if (o.command === 'print') {
    process.stdout.write(text);
    return 0;
  }
  if (o.command === 'write') {
    fs.writeFileSync(file, text);
    return 0;
  }
  const shipped = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
  if (shipped === text) return 0;
  process.stderr.write(`${file} is not what this release's @verdikta/common and class-policy.json give. Run: node installer/util/class-listing.js write\n`);
  return 1;
}

if (require.main === module) {
  try {
    process.exitCode = main(process.argv.slice(2));
  } catch (error) {
    process.stderr.write(`class-listing: ${error.message}\n`);
    process.exitCode = 1;
  }
}

module.exports = { buildListing, needsOf, codePanelProviders, SCHEMA, PROVIDER_ANSWERS, NAME_MAX, WORDS_MAX };
