'use strict';

/**
 * Reading what a hunter wrote, in the runner's own process (review of
 * 2026-12-09, H3). A patch's added lines, a path a patch names and a failure
 * message are read here on the host, between awaits: while one is read, no
 * timer fires, /health does not answer and the run cannot be cancelled. One
 * added line can be as long as the patch (maxPatchBytes, 2,000,000), and a
 * pattern with two neighbouring `\s*` took hours on one.
 *
 * So the work on a line is bounded by its length times a constant, by how the
 * readers are written and not by what a regex engine happens to do:
 *
 * - a pattern that runs over such text holds no `*`, `+` or `{n,}` (bounded()
 *   refuses one when the module loads): from any place in the text it can
 *   only look a fixed number of characters ahead;
 * - where a pattern needs "any run of spaces", the line is read with every
 *   run made one space first (collapseSpace), which changes no answer of a
 *   pattern that only asks whether a run is there;
 * - what needs an unbounded look (a quoted string, a call's arguments, a
 *   `{…}` group) is read by a scanner that goes over the line once, and each
 *   such look is over a part of the line no other look covers.
 *
 * Nothing is cut: a line is read whole whatever its length, so padding a line
 * hides nothing, and a long honest line (a creation bytecode in a `hex"…"`
 * literal) is no flag. The answers are a function of the text alone, the same
 * on every arbiter, and the same as before the readers were rewritten
 * (test/unit/lines.test.js holds each to the pattern it replaced).
 */

const SPACE_RUN = /\s+/g;
const SPACES = /\s*/y;

/** The text with every run of white space (JavaScript's `\s`) made one space. One pass: the pattern has nothing after its run to go back for. */
function collapseSpace(text) {
  return text.replace(SPACE_RUN, ' ');
}

/** The index of the first character at or after `from` that is no white space (the text's length when there is none). */
function skipSpace(text, from) {
  SPACES.lastIndex = from;
  SPACES.test(text);
  return SPACES.lastIndex;
}

/**
 * `re`, once it is seen to hold no unbounded quantifier and no backreference:
 * such a pattern matches at most as many characters as its source has, so a
 * search costs the text's length times a constant. Thrown at load, so a
 * pattern added later cannot bring the backtracking back unnoticed.
 * @param {RegExp} re
 * @returns {RegExp}
 */
function bounded(re) {
  if (/\\[1-9]|\\k</.test(re.source)) throw new TypeError(`${re} holds a backreference`);
  // An escaped character and a character class are one character each, whatever they hold.
  const bare = re.source.replace(/\\[\s\S]/g, 'x').replace(/\[[^\]]*\]/g, 'x');
  if (/[*+{]/.test(bare)) throw new TypeError(`${re} holds an unbounded quantifier: it may not run over text a hunter writes`);
  return re;
}

/** `text` without its trailing `ch` characters (a loop: `/x+$/` goes over a run of x once from each of its characters). */
function trimEndChar(text, ch) {
  let end = text.length;
  while (end > 0 && text[end - 1] === ch) end -= 1;
  return end === text.length ? text : text.slice(0, end);
}

module.exports = { collapseSpace, skipSpace, bounded, trimEndChar };
