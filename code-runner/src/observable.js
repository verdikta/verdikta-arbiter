'use strict';

/**
 * The `claimedObservable` gate (design §10.1; node A3a): "the tests
 * finding.json names are not the ones that failed, or the asserted
 * observable does not appear in the recorded failure". It is decided only on
 * a PoC that reproduced (every test the patch added failed as an assertion
 * on all three runs, its evidence trusted), from finding.json and the
 * recorded failures alone, so every arbiter reaches the same answer.
 *
 * - The tests finding.json names: the identifiers in `poc.command` and
 *   `poc.observable` that are the function name of a test the runner knows
 *   (a test the patch added, any test of the PoC's files, a baseline test).
 *   At least one must be named, and every one named must be a test the
 *   patch added (which, the PoC having reproduced, failed on every run).
 * - Both fields are text. The runner never runs `poc.command`, so what counts
 *   is what the text spells, and nothing here follows a shell (node A3d, a design
 *   review under owner decision Q38).
 * - A word that is exactly one of forge's test-function prefixes
 *   (forge.TEST_FUNCTION_PREFIXES: test, invariant, statefulFuzz, table, check,
 *   prove) names nothing in either field, unless the patch added a test of that
 *   name. A fixture's `function test() external {}`, a coverage marker found on a
 *   real repository, is a baseline test named `test`, and every forge command and
 *   most prose say `test`. Every other identifier is read wherever it is.
 * - In `poc.command` an identifier ending in `$` counts as itself and as what comes
 *   before it, so `^test_x$`, the usual filter for one test, names test_x. In
 *   `poc.observable` it counts as itself only: `$` belongs to a Solidity
 *   identifier there.
 * - The observable appears in the recorded failure: the observable's text
 *   in double quotes, each fragment of it, appears in the failure message of
 *   a named test on every run; or, when it quotes nothing, the failure
 *   message of a named test (the same on every run) appears in the
 *   observable as written. The message is forge's own, whole, or the form
 *   the report carries (repository-relative paths, at most 2,000
 *   characters): either matches. Whitespace runs compare as one space;
 *   nothing else is normalised.
 *
 * The rule is for the hunter tool to follow (P5): name the test, quote the
 * message forge prints.
 *
 * A failure message is as long as the hunter's test makes it (megabytes), and
 * this runs in the runner's own process. So each message is put in its
 * compared form once, and the quoted fragments are looked for in one pass over
 * it, all at once (fragmentFinder): the time is the messages' length plus the
 * observable's, where it was their product (review of 2026-12-09).
 */

const { TEST_FUNCTION_PREFIXES } = require('./forge');
const { trimEndChar } = require('./lines');

const IDENTIFIER = /[A-Za-z_$][A-Za-z0-9_$]*/g;
const QUOTED = /"([^"]*)"/g;

/** A test identity's function name: `<file> > <Contract> > name(args)` → name. */
function functionName(id) {
  const sig = String(id).split(' > ').pop();
  const open = sig.indexOf('(');
  return open < 0 ? sig : sig.slice(0, open);
}

/** The identifiers a text spells. */
function identifiers(text) {
  return [...String(text).matchAll(IDENTIFIER)].map((m) => m[0]);
}

/** The identifiers `poc.command` spells: one ending in `$` is also what comes before it, a regex's end. */
function commandIdentifiers(command) {
  return identifiers(command).flatMap((t) => (t.endsWith('$') ? [t, trimEndChar(t, '$')] : [t]));
}

function squash(text) {
  return String(text).replace(/\s+/g, ' ').trim();
}

/**
 * Which of `fragments` a text holds, in one pass over the text (Aho and Corasick's automaton): what
 * `fragments.map((f) => text.includes(f))` says, without reading the text once per fragment.
 * @param {string[]} fragments - distinct, none empty
 * @returns {function(string): Set<number>} the indexes of the fragments in a text
 */
function fragmentFinder(fragments) {
  /** The trie: per node its edges, the fragments that end there, where to go on when no edge fits, and the nearest shorter ending. */
  const edges = [new Map()];
  const ends = [[]];
  const fallback = [0];
  const shorter = [0];
  fragments.forEach((f, id) => {
    let node = 0;
    for (let i = 0; i < f.length; i += 1) {
      const c = f.charCodeAt(i);
      let to = edges[node].get(c);
      if (to === undefined) {
        to = edges.push(new Map()) - 1;
        ends.push([]);
        fallback.push(0);
        shorter.push(0);
        edges[node].set(c, to);
      }
      node = to;
    }
    ends[node].push(id);
  });
  const queue = [...edges[0].values()];
  for (let head = 0; head < queue.length; head += 1) {
    const node = queue[head];
    for (const [c, to] of edges[node]) {
      let f = fallback[node];
      while (f !== 0 && !edges[f].has(c)) f = fallback[f];
      const target = edges[f].get(c);
      fallback[to] = target === undefined || target === to ? 0 : target;
      shorter[to] = ends[fallback[to]].length ? fallback[to] : shorter[fallback[to]];
      queue.push(to);
    }
  }
  return (text) => {
    const found = new Set();
    const visited = new Uint8Array(edges.length);
    let node = 0;
    for (let i = 0; i < text.length && found.size < fragments.length; i += 1) {
      const c = text.charCodeAt(i);
      while (node !== 0 && !edges[node].has(c)) node = fallback[node];
      node = edges[node].get(c) || 0;
      // Every fragment that ends here; a node already visited has given its own and its shorter ones.
      for (let at = ends[node].length ? node : shorter[node]; at !== 0 && visited[at] === 0; at = shorter[at]) {
        visited[at] = 1;
        for (const id of ends[at]) found.add(id);
      }
    }
    return found;
  };
}

function listNames(names) {
  const shown = names.slice(0, 5).join(', ');
  return names.length > 5 ? `${shown} and ${names.length - 5} more` : shown;
}

/**
 * @param {object} o
 * @param {object} o.finding - finding.json
 * @param {Array<{id:string, messages:Array<string|null>, recorded?:Array<string|null>}>} o.tests - the tests the patch added, with
 *   each run's failure message as forge wrote it (`messages`) and as the report carries it (`recorded`)
 * @param {Iterable<string>} o.knownNames - function names of every test the runner knows of
 * @returns {{status:'pass'|'fail', detail:string, named:string[]}}
 */
function claimedObservable({ finding, tests, knownNames }) {
  const fail = (detail, named = []) => ({ status: 'fail', detail, named });
  const poc = finding && typeof finding === 'object' && finding.poc && typeof finding.poc === 'object' ? finding.poc : null;
  const observable = poc && typeof poc.observable === 'string' ? poc.observable : null;
  const command = poc && typeof poc.command === 'string' ? poc.command : '';
  if (observable === null) return fail('finding.json has no poc.observable');
  const added = new Map();
  for (const t of tests) {
    const name = functionName(t.id);
    if (!added.has(name)) added.set(name, []);
    added.get(name).push(t);
  }
  // A prefix alone is no name, unless the patch added a test called that.
  const known = new Set([...[...knownNames].filter((n) => !TEST_FUNCTION_PREFIXES.includes(n)), ...added.keys()]);
  const spelled = new Set([...commandIdentifiers(command), ...identifiers(observable)]);
  const named = [...spelled].filter((t) => known.has(t)).sort();
  if (named.length === 0) {
    return fail(`finding.json names none of the tests the patch added (${listNames([...added.keys()].sort())}) in poc.command or poc.observable`);
  }
  const other = named.filter((n) => !added.has(n));
  if (other.length) return fail(`finding.json names ${other[0]}, which is not a test the patch added that failed`, named);
  const namedTests = named.flatMap((n) => added.get(n));
  const quoted = [...observable.matchAll(QUOTED)].map((m) => squash(m[1])).filter((f) => f !== '');
  const fragments = [...new Set(quoted)];
  const find = fragments.length ? fragmentFinder(fragments) : null;
  // Each run's message in both forms: forge's whole message, and the report's. Each distinct message is squashed and
  // searched once, whatever the number of runs, forms and fragments.
  const read = new Map();
  const form = (m) => {
    if (typeof m !== 'string') return null;
    if (!read.has(m)) {
      const text = squash(m);
      read.set(m, { text, found: find ? find(text) : null });
    }
    return read.get(m);
  };
  const forms = new Map(namedTests.map((t) => [t, [t.messages, t.recorded || t.messages].map((list) => list.map(form))]));
  const who = named.join(', ');
  if (fragments.length) {
    for (const f of quoted) {
      const id = fragments.indexOf(f);
      const seen = namedTests.some((t) => forms.get(t).some((ms) => ms.every((m) => m !== null && m.found.has(id))));
      if (!seen) return fail(`"${f.slice(0, 300)}" is not in the recorded failure of ${who} on every run`, named);
    }
    return { status: 'pass', detail: `finding.json names ${who}; each quoted observable is in its recorded failure on every run`, named };
  }
  const plain = squash(observable);
  for (const t of namedTests) {
    for (const ms of forms.get(t)) {
      if (ms[0] !== null && ms[0].text !== '' && ms.every((m) => m !== null && m.text === ms[0].text) && plain.includes(ms[0].text)) {
        return { status: 'pass', detail: `finding.json names ${who}; its recorded failure is in the observable`, named };
      }
    }
  }
  const first = namedTests[0] ? forms.get(namedTests[0])[1][0] : null;
  return fail(`poc.observable quotes no failure text, and the recorded failure of ${who}${first && first.text ? ` ("${first.text.slice(0, 300)}")` : ''} is not in it`, named);
}

module.exports = { claimedObservable, functionName, fragmentFinder };
