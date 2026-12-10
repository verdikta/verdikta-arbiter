/**
 * @fileoverview How deeply a stranger's JSON may nest, decided on the TEXT before anything parses it.
 *
 * `JSON.parse`, `JSON.stringify` and every recursive walk over a parsed value run out of stack at a
 * depth that depends on the host (Node version, stack size, what is already on the stack): a
 * manifest.json nested a few thousand levels deep was parsed, and `JSON.stringify` of it then threw
 * RangeError on one arbiter and not on another, so one committed the malformed-submission verdict
 * and the other errored (review 2026-12-09, second round). The installed @verdikta/common also
 * pretty-prints the parsed manifest, where every level indents every line below it: 4 KB nested
 * 2,000 deep printed 8 MB.
 *
 * So manifest.json, the primary file and a claim's JSON members may nest arrays and objects at most
 * MAX_JSON_DEPTH deep: a property of the bytes, counted by one linear pass that never recurses and
 * never parses, and checked right after the size check. No file the schemas describe comes near it
 * (a manifest with every optional part is 4 deep, common's deepest schema document 9). It is the
 * value of @verdikta/common 1.10.0-beacon.2's JSON_MAX_DEPTH (src/utils/limits.js) and has no
 * setting: arbiters that differed would answer the same archive differently.
 */
const { WorkBudgetError } = require('./workBudget');

const MAX_JSON_DEPTH = 32;

/**
 * Whether `text` opens more than `max` arrays and objects inside one another. `[` and `{` open,
 * `]` and `}` close (never below zero), and nothing counts inside a double-quoted string, where a
 * backslash takes the next character with it. For JSON this is the value's nesting depth; for any
 * other text it is still one number that every arbiter computes alike. The same scan as common's
 * jsonDepthExceeds: keep the two alike.
 * @param {string} text
 * @param {number} [max]
 * @returns {boolean}
 */
function jsonDepthExceeds(text, max = MAX_JSON_DEPTH) {
  let depth = 0;
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if (inString) {
      if (c === 0x5c) i++;                   // backslash: skip what it escapes
      else if (c === 0x22) inString = false; // closing quote
    } else if (c === 0x22) {
      inString = true;
    } else if (c === 0x5b || c === 0x7b) {   // [ {
      depth++;
      if (depth > max) return true;
    } else if ((c === 0x5d || c === 0x7d) && depth > 0) { // ] }
      depth--;
    }
  }
  return false;
}

/** Refuse (WorkBudgetError) text nested deeper than MAX_JSON_DEPTH. `what` names the file. */
function assertJsonDepth(text, what) {
  if (typeof text === 'string' && jsonDepthExceeds(text)) {
    throw new WorkBudgetError(`${what} nests arrays and objects more than ${MAX_JSON_DEPTH} deep`);
  }
}

/**
 * Whether a VALUE nests objects more than `max` deep, walked with a list instead of the stack. A
 * value that contains itself counts as too deep.
 */
function valueDepthExceeds(value, max) {
  if (value === null || typeof value !== 'object') return false;
  const seen = new Set();
  const pending = [[value, 1]];
  while (pending.length > 0) {
    const [current, depth] = pending.pop();
    if (depth > max || seen.has(current)) return true;
    seen.add(current);
    for (const key of Object.keys(current)) {
      const child = current[key];
      if (child !== null && typeof child === 'object') pending.push([child, depth + 1]);
    }
  }
  return false;
}

const SAFE_STRINGIFY_DEPTH = 64;

/**
 * JSON text of any value, for a message, a justification or a log line: never throws. A value
 * nested more than 64 deep is not written at all (the same fixed words on every host, where
 * JSON.stringify would overflow the stack at a depth of the host's own), and neither is anything
 * else JSON.stringify refuses (a BigInt, a string past the engine's limit). The caller clips the length.
 * @returns {string}
 */
function safeStringify(value) {
  try {
    if (valueDepthExceeds(value, SAFE_STRINGIFY_DEPTH)) {
      return `[not shown: nested more than ${SAFE_STRINGIFY_DEPTH} deep]`;
    }
    const text = JSON.stringify(value);
    return typeof text === 'string' ? text : String(text);
  } catch (_error) {
    return '[not shown: it cannot be written as JSON]';
  }
}

module.exports = { MAX_JSON_DEPTH, jsonDepthExceeds, assertJsonDepth, valueDepthExceeds, safeStringify };
