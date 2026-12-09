/**
 * @fileoverview What one request may make this arbiter do, before any of it is done.
 *
 * The requester writes the manifest: the jury (AI_NODES with NO_COUNTS), ITERATIONS, the attachments
 * and the archives. The node is paid at most its fee, so the work a request asks for must be bounded
 * by the node, not by the requester. common's manifest schema alone allows 10 models x 5 counts x 5
 * iterations = 250 model calls per run, and attachments are neither counted nor sized (the same CID
 * may be listed under many names, and each listing is read and sent again).
 *
 * The defaults are the class map's ceilings (@verdikta/common data/classmap.v1.json: every ACTIVE
 * class allows a panel of 5, NO_COUNTS 2, ITERATIONS 3 = 30 calls, 10 supporting files, 40 MiB of
 * evidence and 20 MiB per file), widened where a multi-CID request legitimately carries more
 * (attachments from several bCID archives). A request over a limit is refused (errored, no commit,
 * no model call): never truncated, since truncating would change what the jury sees.
 *
 *   EA_MAX_MODEL_CALLS        sum of NO_COUNTS x ITERATIONS          (default 30)
 *   EA_MAX_ITERATIONS         ITERATIONS                              (default 3)
 *   EA_MAX_ATTACHMENTS        attachment entries read for one run     (default 20)
 *   EA_MAX_ATTACHMENT_BYTES   their bytes on disk, in all             (default 40 MiB)
 *   EA_MAX_ARCHIVE_ENTRIES    ZIP entries in one evidence archive     (default 2,000)
 *   EA_MAX_EXTRACTED_BYTES    bytes one evidence archive inflates to  (default 256 MiB)
 *
 * What the adapter and common then hold in memory, parse, print and send to every juror is one
 * archive MEMBER, and neither the archive total nor common 1.10.0-beacon.1's schema bounds that
 * (`references` and `outcomes` items have no length, `references` no count): a 25 KB ZIP with a
 * 24 MiB primary file was a 25-million-character prompt on every seated arbiter (review 2026-12-09,
 * H2). So the two files that are read whole are sized BEFORE they are read, and the text they may
 * add to a prompt is bounded here. A requester's query is at most 32,000 characters and a
 * submission's 10,000 (common); a primary file at every limit with every character written as a
 * \uXXXX escape is about 400 KiB, so 512 KiB holds any file the schema accepts.
 *
 *   EA_MAX_MANIFEST_BYTES     manifest.json of one archive            (default 512 KiB)
 *   EA_MAX_PRIMARY_FILE_BYTES the primary file of one archive         (default 512 KiB)
 *   EA_MAX_REFERENCES         `references` entries in a primary file  (default 64)
 *   EA_MAX_REFERENCE_CHARS    characters in one of them               (default 500)
 *   EA_MAX_OUTCOME_CHARS      characters in one `outcomes` entry      (default 200)
 *   EA_MAX_PROMPT_CHARS       the prompt sent to the AI node          (default 1,000,000)
 * These six, and the two archive limits above, are the values of @verdikta/common 1.10.0-beacon.2
 * (src/utils/limits.js), which applies them itself once the adapter pins it: keep the defaults
 * equal to that file. The references of one primary file are also bounded together, by the query
 * limit of the archive's role (REFERENCES_TOTAL_CHARS: 32,000 for the requester's package, 10,000
 * for a submission), a budget beside the query's and with no setting, as in common.
 *
 * These are consensus-relevant: arbiters that changed one would answer the same archive differently
 * (a verdict here, a jury there). Leave them at the defaults unless the whole network moves.
 */

const MIB = 1024 * 1024;

const DEFAULT_WORK_BUDGET = Object.freeze({
  maxModelCalls: 30,
  maxIterations: 3,
  maxAttachments: 20,
  maxAttachmentBytes: 40 * MIB,
  maxArchiveEntries: 2000,
  maxExtractedBytes: 256 * MIB,
  maxManifestBytes: 512 * 1024,
  maxPrimaryFileBytes: 512 * 1024,
  maxReferences: 64,
  maxReferenceChars: 500,
  maxOutcomeChars: 200,
  maxPromptChars: 1000000
});

const ENV_KEYS = Object.freeze({
  maxModelCalls: 'EA_MAX_MODEL_CALLS',
  maxIterations: 'EA_MAX_ITERATIONS',
  maxAttachments: 'EA_MAX_ATTACHMENTS',
  maxAttachmentBytes: 'EA_MAX_ATTACHMENT_BYTES',
  maxArchiveEntries: 'EA_MAX_ARCHIVE_ENTRIES',
  maxExtractedBytes: 'EA_MAX_EXTRACTED_BYTES',
  maxManifestBytes: 'EA_MAX_MANIFEST_BYTES',
  maxPrimaryFileBytes: 'EA_MAX_PRIMARY_FILE_BYTES',
  maxReferences: 'EA_MAX_REFERENCES',
  maxReferenceChars: 'EA_MAX_REFERENCE_CHARS',
  maxOutcomeChars: 'EA_MAX_OUTCOME_CHARS',
  maxPromptChars: 'EA_MAX_PROMPT_CHARS'
});

class WorkBudgetError extends Error {
  constructor(reason) {
    super(`Request exceeds this arbiter's work limits: ${reason}`);
    this.name = 'WorkBudgetError';
    this.code = 'WORK_BUDGET';
    this.statusCode = 400;
  }
}

function isWorkBudgetError(error) {
  return error instanceof WorkBudgetError;
}

/** The limits in force: each EA_MAX_* that is a positive integer, else its default. */
function workBudgetFromEnv(env = process.env) {
  const budget = {};
  for (const [key, name] of Object.entries(ENV_KEYS)) {
    const raw = env[name];
    const parsed = typeof raw === 'string' && /^\d+$/.test(raw.trim()) ? Number(raw.trim()) : NaN;
    budget[key] = Number.isSafeInteger(parsed) && parsed > 0 ? parsed : DEFAULT_WORK_BUDGET[key];
  }
  return budget;
}

/** The model calls a query asks for: ITERATIONS x the sum of every model's count (1 when unset). */
function modelCalls(query) {
  const models = Array.isArray(query && query.models) ? query.models : [];
  const iterations = Number(query && query.iterations) || 1;
  const perIteration = models.reduce((sum, m) => sum + (Number(m && m.count) || 1), 0);
  return { iterations, perIteration, total: iterations * perIteration };
}

/** Refuse a jury larger than the budget, before any model call. */
function assertJuryBudget(query, budget = workBudgetFromEnv()) {
  const { iterations, perIteration, total } = modelCalls(query);
  if (!Number.isInteger(iterations) || iterations < 1 || iterations > budget.maxIterations) {
    throw new WorkBudgetError(`ITERATIONS ${iterations} (at most ${budget.maxIterations})`);
  }
  if (total > budget.maxModelCalls) {
    throw new WorkBudgetError(`${total} model calls (${iterations} iteration(s) x ${perIteration}; at most ${budget.maxModelCalls})`);
  }
}

/**
 * The share of the attachment limits each side of a request with submitted archives has to itself:
 * half the count and half the bytes (rounded down), for the requester's package and for the
 * submissions together. The whole limits still bound the run.
 */
function halfAttachmentBudget(budget) {
  return {
    ...budget,
    maxAttachments: Math.floor(budget.maxAttachments / 2),
    maxAttachmentBytes: Math.floor(budget.maxAttachmentBytes / 2)
  };
}

/** All the references of one primary file together (String.length), by the archive's role: its query limit in common. */
const REFERENCES_TOTAL_CHARS = Object.freeze({ primary: 32000, bCID: 10000 });

/**
 * Bound what a primary file's `references` and `outcomes` may add to a prompt, a justification and
 * a log line. Only shapes the schema accepts are measured (arrays of strings): anything else is the
 * schema's to refuse, in its own words.
 * @param {unknown} primaryData - the parsed primary file
 * @param {object} [budget]
 * @param {'primary'|'bCID'} [role] - whose archive it is; anything else takes the submission's limit
 */
function assertPrimaryContentBudget(primaryData, budget = workBudgetFromEnv(), role = 'bCID') {
  if (!primaryData || typeof primaryData !== 'object') return;
  const { references, outcomes } = primaryData;
  if (Array.isArray(references)) {
    if (references.length > budget.maxReferences) {
      throw new WorkBudgetError(`the primary file lists ${references.length} references (at most ${budget.maxReferences})`);
    }
    for (const reference of references) {
      if (typeof reference === 'string' && reference.length > budget.maxReferenceChars) {
        throw new WorkBudgetError(`a reference in the primary file is ${reference.length} characters (at most ${budget.maxReferenceChars})`);
      }
    }
    const totalLimit = REFERENCES_TOTAL_CHARS[role === 'primary' ? 'primary' : 'bCID'];
    const total = references.reduce((sum, reference) => sum + (typeof reference === 'string' ? reference.length : 0), 0);
    if (total > totalLimit) {
      throw new WorkBudgetError(`the references in the primary file are ${total} characters together (at most ${totalLimit})`);
    }
  }
  if (Array.isArray(outcomes)) {
    for (const outcome of outcomes) {
      if (typeof outcome === 'string' && outcome.length > budget.maxOutcomeChars) {
        throw new WorkBudgetError(`an outcome in the primary file is ${outcome.length} characters (at most ${budget.maxOutcomeChars})`);
      }
    }
  }
}

/** Refuse a prompt longer than the budget, before it is sent (or logged) anywhere. */
function assertPromptBudget(prompt, budget = workBudgetFromEnv()) {
  if (typeof prompt === 'string' && prompt.length > budget.maxPromptChars) {
    throw new WorkBudgetError(`the prompt is ${prompt.length} characters (at most ${budget.maxPromptChars})`);
  }
}

module.exports = {
  assertPrimaryContentBudget, assertPromptBudget, REFERENCES_TOTAL_CHARS,
  DEFAULT_WORK_BUDGET, WorkBudgetError, isWorkBudgetError, workBudgetFromEnv, halfAttachmentBudget, modelCalls, assertJuryBudget
};
