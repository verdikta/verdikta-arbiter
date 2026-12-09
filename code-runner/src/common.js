'use strict';

/**
 * What the runner reads from @verdikta/common (pinned exactly, like the EA,
 * the AI Node and e2e): the class hard limits and the platform, the function
 * that applies the class time floors (effectiveTimeLimits; owner decision Q84,
 * node A26: the runner holds no copy of the floors), the pinned
 * forge base image, the fuzz seed every forge run uses, the gVisor release and
 * the Semgrep rule set, the test-paths gate with its glob matcher (so the
 * runner, the site and the EA match paths the same way), the stake documents'
 * selection, text rule, limits and place in the pack (node A19, owner decision
 * Q61 (a): so the runner and the site pick alike), the baseline rule and
 * schema the listing check writes baseline.json by (node A2b), the report's
 * schema, limits and hash, the class envelopes that set the pack's budget
 * (node A3b), and the canary's published hash and the package's own version,
 * which a conformance pass is held to (node A8).
 *
 * Only these modules are loaded (they need nothing but ajv): the package's
 * main entry brings the IPFS client and its HTTP stack, which the runner has
 * no use for.
 */

const { BASE_IMAGE_PINS, FORGE_FUZZ_SEED, GVISOR_RELEASE, SEMGREP_RULES_VERSION, CONFORMANCE_CANARY } = require('@verdikta/common/src/codeReview/pins');
const COMMON_VERSION = require('@verdikta/common/package.json').version;
const { pocPatchPathsGate, matchesAny, normalizePath, plainRepoPath, splitByStakeScope, selectDocuments, isDocumentText } = require('@verdikta/common/src/codeReview/scope');
const { baselineSets, validateBaseline } = require('@verdikta/common/src/codeReview/baseline');
const {
  BASELINE_RUNS, CLASS_HARD_LIMITS, SPEC_LIMIT_MAXIMA, effectiveTimeLimits, OCI_PLATFORM, CONTEXT_PACK_TIERS, STAKE_DOCUMENT_LIMITS
} = require('@verdikta/common/src/codeReview/constants');
if (typeof effectiveTimeLimits !== 'function') throw new Error(`@verdikta/common ${COMMON_VERSION} has no effectiveTimeLimits: the runner needs 1.9.0-attest.6 or later (the class time floors)`);
const { REPORT_LIMITS, POC_RUNS, validateClaimReport, canonicalReportJson, reportSha256 } = require('@verdikta/common/src/codeReview/report');
const { MAX_PRIOR_FINDINGS } = require('@verdikta/common/src/codeReview/request');
const { canonicalJson } = require('@verdikta/common/src/codeReview/canonical');
const { validateFinding, validateKnownIssues } = require('@verdikta/common/src/codeReview/validate');
const { getCodeClass, CODE_CLASSES } = require('@verdikta/common/src/codeReview/classes');
const SPEC_SCHEMA = require('@verdikta/common/schemas/code_review.v1.json');
const REPORT_SCHEMA = require('@verdikta/common/schemas/claim_report.v1.json');

/**
 * Which of `paths` match one of `globs`: for each path what `matchesAny(path, globs)` answers, with the globs compiled
 * once for the whole list (review of 2026-12-09, M9). matchesAny compiles its globs on every call, and the runner asked
 * it once per file of a snapshot: 64 globs over 20,000 files took 10 s of the runner's own process, of up to a million
 * files, several times a claim.
 *
 * common exports no compiled matcher (compileGlobs is its own), and the runner keeps no copy of the matching: it asks
 * the gate common does export, which compiles `paths.protected` once and matches every path it is given. The gate
 * reads a path through plainRepoPath and matchesAny through normalizePath; the two are the same string wherever
 * plainRepoPath answers, so such paths go to the gate in one call, and any other (one whose normal form holds a `.`,
 * `..` or empty segment, which no listing of files has) is asked of matchesAny as before.
 * @param {Iterable<string>} paths
 * @param {readonly string[]|undefined} globs
 * @returns {Set<string>} the paths that match, as given
 */
function matchingPaths(paths, globs) {
  const hits = new Set();
  if (!Array.isArray(globs) || globs.length === 0) return hits;
  /** Normal form → the paths given that have it. */
  const plain = new Map();
  for (const p of paths) {
    const normal = normalizePath(p);
    if (plainRepoPath(normal) !== normal) {
      if (matchesAny(p, globs)) hits.add(p);
    } else if (plain.has(normal)) {
      plain.get(normal).push(p);
    } else {
      plain.set(normal, [p]);
    }
  }
  if (plain.size) {
    for (const normal of pocPatchPathsGate([...plain.keys()], { paths: { protected: globs } }).protected) {
      for (const p of plain.get(normal)) hits.add(p);
    }
  }
  return hits;
}

/** The report's bounds its limits object does not name: a line number and a test id. */
const REPORT_MAX_LINE = REPORT_SCHEMA.definitions.Line.oneOf[0].maximum;
const REPORT_MAX_TEST_ID = REPORT_SCHEMA.definitions.TestId.maxLength;
const REPORT_MAX_REGRESSIONS = REPORT_SCHEMA.properties.fix.properties.regressionCount.maximum;

module.exports = {
  BASE_IMAGE_PINS,
  FORGE_FUZZ_SEED,
  GVISOR_RELEASE,
  SEMGREP_RULES_VERSION,
  CONFORMANCE_CANARY,
  COMMON_VERSION,
  pocPatchPathsGate,
  matchesAny,
  matchingPaths,
  normalizePath,
  plainRepoPath,
  splitByStakeScope,
  selectDocuments,
  isDocumentText,
  CONTEXT_PACK_TIERS,
  STAKE_DOCUMENT_LIMITS,
  baselineSets,
  validateBaseline,
  BASELINE_RUNS,
  CLASS_HARD_LIMITS,
  SPEC_LIMIT_MAXIMA,
  effectiveTimeLimits,
  OCI_PLATFORM,
  REPORT_LIMITS,
  REPORT_MAX_LINE,
  REPORT_MAX_TEST_ID,
  REPORT_MAX_REGRESSIONS,
  POC_RUNS,
  validateClaimReport,
  canonicalReportJson,
  reportSha256,
  MAX_PRIOR_FINDINGS,
  canonicalJson,
  validateFinding,
  validateKnownIssues,
  getCodeClass,
  CODE_CLASSES,
  SPEC_SCHEMA
};
