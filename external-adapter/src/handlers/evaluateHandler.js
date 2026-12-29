const path = require('path');
const fs = require('fs');
const os = require('os');
const {
  createClient, validateRequest, validator, DEFAULT_IPFS_GATEWAYS,
  MalformedArchiveError: LibMalformedArchiveError
} = require('@verdikta/common');
const { buildIpfsGatewayConfig } = require('../utils/ipfsGatewayConfig');
const aiClient = require('../services/aiClient');
const crypto = require('crypto');
const commitStore = require('../services/commitStore');
const { markFetchFailure, declineFor } = require('../utils/decline');
const { singleBlockCidV0 } = require('../utils/localCid');
const ethers = require('ethers');
const { collectVersionInfo } = require('../utils/versionInfo');
const {
  assertBareCID, assertSafeManifest, extractEvidenceArchive, isUnsafeEvidenceError
} = require('../utils/evidenceBoundary');
const {
  fetchAndTriageArchives,
  buildMalformedSubmissionVerdict,
  isMalformedArchiveError,
  submissionOverAttachmentLimits
} = require('../utils/bcidValidation');
const { workBudgetFromEnv, halfAttachmentBudget } = require('../utils/workBudget');
const { safeStringify } = require('../utils/jsonDepth');
const {
  installCidFetchCache,
  cidFetchCacheOptionsFromEnv,
  runWithRequestContext,
  setRunTag
} = require('../services/cidFetchCache');
const codeReviewMode = require('../codeReview');
const { getCodeReviewConfig, devTrustActive } = require('../codeReview/config');
const { roundDeadlineAt, deadlineMsFor, COMMIT_RESERVE_MS } = require('../codeReview/time');
const { getCurrent: getReadiness } = require('../health/readiness');
const { addendumForLog, redactMachineLines } = require('../codeReview/addendum');
const { describeCanaryFault } = require('../canaryFault');
const { fence, oneLine, addendumSection } = require('../utils/promptFence');
// Validator is sourced from @verdikta/common; remove local validator import

const OPERATOR_ADDRESS = (() => {
  const addr = process.env.OPERATOR_ADDR;
  if (!addr) {
    throw new Error('OPERATOR_ADDR missing – set it in .env or the shell');
  }
  try {
    return ethers.utils.getAddress(addr);    // checksums & validates
  } catch (e) {
    throw new Error(`OPERATOR_ADDR is not a valid address: ${addr}`);
  }
})();

// Operator-preferred IPFS gateways (IPFS_GATEWAY, tried first) and the optional
// dedicated-gateway key (IPFS_GATEWAY_TOKEN); see utils/ipfsGatewayConfig.js.
// @verdikta/common ≤ 1.6.x ignores these keys (and exports no
// DEFAULT_IPFS_GATEWAYS), so they are forward-compatible.
const ipfsGatewayConfig = buildIpfsGatewayConfig(process.env, {
  builtInGateways: DEFAULT_IPFS_GATEWAYS
});

// Initialize verdikta-common client with configuration
const verdikta = createClient({
  ipfs: {
    pinningService: process.env.IPFS_PINNING_SERVICE || 'https://api.pinata.cloud',
    pinningKey: process.env.IPFS_PINNING_KEY,
    timeout: 30000,
    ...ipfsGatewayConfig.ipfs
  },
  logging: {
    level: process.env.LOG_LEVEL || 'warn',
    console: true,
    file: false,
    // Disable colors when output is not a TTY or when explicitly disabled
    colors: process.env.DISABLE_COLORS === 'true' ? false : process.stdout.isTTY
  }
});

const { manifestParser, archiveService, logger, ipfsClient } = verdikta;

for (const warning of ipfsGatewayConfig.warnings) {
  logger.warn(`IPFS gateway configuration: ${warning}`);
}

// One dispatcher request fans out to several of this node's jobs within
// milliseconds, and each used to download the same archive CIDs on its own.
// Downloads of a CID are shared while in flight and kept briefly for the next
// selected job (#69). Wrapping the library client covers the archive fetches
// and the manifest parser's ipfs/cid additional-file fetches alike.
const fetchCache = installCidFetchCache(ipfsClient, { ...cidFetchCacheOptionsFromEnv(process.env), logger });
logger.info(`IPFS fetch cache: ttl=${fetchCache.ttlMs}ms maxEntries=${fetchCache.maxEntries} maxBytes=${fetchCache.maxBytes}`);
const COMMIT_TTL_MS = 3 * 24 * 60 * 60 * 1000;
const revealOperations = new Map();
const requestError = (message, statusCode) => Object.assign(new Error(message), { statusCode });

// Code-review (stake attestation) mode: off unless the operator enabled it with
// a runner; dev trust only on a test chain (codeReview/config.js).
{
  const codeReviewConfig = getCodeReviewConfig();
  if (codeReviewConfig.trust.refused) {
    logger.error(`Code review: ${codeReviewConfig.trust.refused}; code-review requests are refused`);
  } else if (devTrustActive(codeReviewConfig)) {
    logger.warn('Code review: CODE_REVIEW_TRUST=dev: attestations signed by caller-supplied dev builder keys are accepted (never on mainnet)');
  }
  logger.info(`Code review: ${codeReviewConfig.ready ? 'ready' : 'off'} (trust=${codeReviewConfig.trust.mode})`);
  const canaryFault = describeCanaryFault();
  if (canaryFault.state === 'armed') {
    logger.warn(`CANARY FAULT SWITCH ARMED for ${canaryFault.namedClaims} named claim(s): it acts only on a request for class 5555, measured on Base Sepolia. Remove the flag when the canary run ends (docs/release-runbook.md, 3b).`);
  } else if (canaryFault.state === 'refused') {
    logger.error(`Canary fault switch refused, and it acts on nothing: ${canaryFault.problems.join('; ')}`);
  }
}

/** The listing manifest of an extracted primary archive, or null when it cannot be read. */
async function readManifestJson(extractedPath) {
  try {
    return JSON.parse(await fs.promises.readFile(path.join(extractedPath, 'manifest.json'), 'utf8'));
  } catch (_error) {
    return null;
  }
}

const evaluate = async (received, options = {}) => {
  const { id } = received || {};
  // The job passes the request's own CBOR parameters on whole as data.request (the round's deadline
  // is one, when the aggregator sends it). It is read for that and then set aside: the request that
  // is validated and evaluated is the cid and the aggId the job names, as before.
  const { request: roundParameters, ...data } = (received && typeof received.data === 'object' && received.data !== null && !Array.isArray(received.data)) ? received.data : {};
  const request = received && received.data !== undefined ? { ...received, data: (typeof received.data === 'object' && received.data !== null && !Array.isArray(received.data)) ? data : received.data } : received;
  const aggId = typeof data.aggId === 'string' ? data.aggId.toLowerCase() : '';
  // When the request reached this adapter. A commit answered asynchronously may have waited in the
  // queue (services/asyncRuns.js): its deadlines run from its arrival, not from when a slot came free.
  const t0 = Number.isFinite(options.receivedAt) ? options.receivedAt : Date.now();
  // A code-review commit's budget follows its round's deadline, when the request carries one
  // (codeReview/time.js): less when the round leaves less, more, up to the operator's ceiling, when
  // the commit is answered asynchronously and the round leaves more.
  const roundAt = roundDeadlineAt({ request: roundParameters }, t0);
  // The archive fetches keep the fixed deadline at most, long round or not: the mode is only known
  // once they are done, and a text-mode request must not hold its slot longer for naming a long round.
  const fetchBoundConfig = () => {
    const config = getCodeReviewConfig();
    return { ...config, deadlineMs: Math.min(config.deadlineMs, codeReviewConfigFor().deadlineMs) };
  };
  const codeReviewConfigFor = () => {
    const config = getCodeReviewConfig();
    return { ...config, deadlineMs: deadlineMsFor({ deadlineMs: config.deadlineMs, maxDeadlineMs: config.maxDeadlineMs, receivedAt: t0, roundDeadlineAt: roundAt, deferred: options.deferred === true }) };
  };
  let   runTag;
  let tempDir; // Declare here so we can reuse if provider error happens
  let modeString = '0'; // visible to the catch: a provider error in mode 1 must not look like a commit
  let cidArray = [];    // visible to the catch: a malformed archive must not stay cached

  try {
    // console.log('Validating request:', request);
    try {
      await validateRequest(request);
    } catch (validationError) {
      // The caller gets a fixed message; the operator's log keeps the reason (it can quote
      // data.cid, whose addendum carries the stake-attestation machine lines: redacted).
      logger.warn(`Request validation failed: ${redactMachineLines(String(validationError && validationError.message))}`);
      throw requestError('Invalid evaluation request', 400);
    }

    // console.log('Processing CID string:', data.cid);

    // Process mode if present
    let cidString;
    if (data.cid.length >= 2 && data.cid.charAt(1) === ":" && data.cid.charAt(0) !== ":") {
      modeString = data.cid.substring(0, 1);
      cidString = data.cid.substring(2);
    } else {
      modeString = "0";
      cidString = data.cid;
    }
    logger.debug(`Mode: ${modeString}`);
    if (!['0', '1', '2'].includes(modeString)) throw requestError('Invalid evaluation mode', 400);
    // id is jobSpec.externalJobID in basicJobSpec: stable across commit/reveal,
    // unlike the Chainlink run ID or the per-phase on-chain request ID.
    if (modeString !== '0' && (typeof id !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(id) || !/^0x[0-9a-f]{64}$/.test(aggId))) {
      throw requestError('Commit/reveal requires a job ID and bytes32 aggregation ID', 400);
    }
    const scope = { jobId: id, aggId, operator: OPERATOR_ADDRESS.toLowerCase() };
    runTag = `[EA ${id} agg=${aggId} mode=${modeString}]`;
    setRunTag(runTag); // fetch-cache log lines made by library code carry this job's tag
    // A commit for a round whose deadline has passed, or is closer than the time a commit needs to
    // land (the 60 s commit reserve), can no longer count: nothing is fetched and no model is called
    // for it (the request waited in the queue, or the clock of this host is off).
    if (modeString === '1' && roundAt !== null && roundAt - t0 <= COMMIT_RESERVE_MS) {
      logger.warn(`${runTag} the round's deadline is ${Math.round((roundAt - t0) / 1000)} s from this request's arrival, within the ${COMMIT_RESERVE_MS / 1000} s a commit needs: not evaluated (no commit for this seat)`);
      throw requestError('The round\'s deadline leaves no time for a commit', 500);
    }
    if (devTrustActive(getCodeReviewConfig())) {
      logger.warn(`${runTag} CODE_REVIEW_TRUST=dev: listing attestations signed by caller-supplied dev builder keys are accepted on this arbiter`);
    }

    // if mode 2, there is nothing to calculate--just reveal previously calculated information
    // (input in this case is 2:<hash>)
    if (modeString === '2') {
      const hashHex = cidString.toLowerCase();
      const t_mode2 = Date.now();
      const { result, justificationCid } = await handleMode2Reveal(hashHex, scope, runTag);
      logger.info(`${runTag} Mode 2 reveal took ${Date.now() - t_mode2}ms`);
      logger.info(`${runTag} TOTAL execution time: ${Date.now() - t0}ms`);
      return createSuccessResponse(id, result, justificationCid);
    }

    // Process CID string with mode removed and parse addendum if present
    const firstColonIndex = cidString.indexOf(':');
    
    let addendumString = "";
    
    if (firstColonIndex !== -1) {
      addendumString = cidString.substring(firstColonIndex + 1);
      cidString = cidString.substring(0, firstColonIndex);
      // the stake-attestation machine lines carry keys: never logged (design §16)
      logger.info(`Found addendum string: ${addendumForLog(addendumString)}`);
    }
    
    // Split multiple CIDs if present
    cidArray = cidString.split(',').map(cid => cid.trim()).filter(cid => cid);
    for (const cid of cidArray) await assertBareCID(cid);
    // logger.info(`Processing ${cidArray.length} CIDs:`, cidArray);
    logger.debug(`CID list count = ${cidArray.length}`);
    
    // Create temp directory
    tempDir = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'verdikta-extract-'));
    
    // For backward compatibility, if only one CID, process as before
    if (cidArray.length === 1) {
      logger.info('Single-CID flow start');
      
      const t1 = Date.now();
      const archiveData = await archiveService.getArchive(cidArray[0])
        .catch((fetchError) => { throw markFetchFailure(fetchError, 0); });
      logger.info(`${runTag} IPFS getArchive took ${Date.now() - t1}ms`);
      
      const t2 = Date.now();
      const extractedPath = await extractEvidenceArchive(
        archiveService,
        archiveData,
        'archive.zip',
        tempDir
      );
      logger.info(`${runTag} extractArchive took ${Date.now() - t2}ms`);
      
      const t3 = Date.now();
      // sizes manifest.json and the primary file before common reads them (utils/workBudget.js)
      await assertSafeManifest(extractedPath, { fetchFromIPFS: (cid) => ipfsClient.fetchFromIPFS(cid) });
      await archiveService.validateManifest(extractedPath);
      logger.info(`${runTag} validateManifest took ${Date.now() - t3}ms`);

      // A code-review listing needs its claim: [listing, claim, prior findings…]
      if (codeReviewMode.isCodeReviewManifest(await readManifestJson(extractedPath))) {
        codeReviewMode.refuseSingleCid(getCodeReviewConfig());
      }
      
      const t4 = Date.now();
      const parsedManifest = await manifestParser.parse(extractedPath);
      logger.info(`${runTag} manifestParser.parse took ${Date.now() - t4}ms`);
      // fail closed: a code-review listing never reaches the text-mode jury
      if (parsedManifest && parsedManifest.codeReview !== undefined) {
        codeReviewMode.refuseSingleCid(getCodeReviewConfig());
      }
      
      // Construct query object
      const queryObject = {
        prompt: parsedManifest.prompt,
        models: parsedManifest.models,
        iterations: parsedManifest.iterations,
        additional: parsedManifest.additional,
        outcomes: parsedManifest.outcomes
      };
      
      // If addendum is present and manifest has addendum field, append it
      if (addendumString && parsedManifest.addendum) {
        const sanitizedAddendum = addendumString.replace(/[<>{}]/g, '');
        logger.info(`Adding addendum to query: ${parsedManifest.addendum}: ${addendumForLog(sanitizedAddendum)}`);
        queryObject.prompt += addendumSection(parsedManifest.addendum, sanitizedAddendum);
      }
      
      logger.debug(`${runTag} AI service call…`);
      const t5 = Date.now();
      const result = await aiClient.evaluate(queryObject, extractedPath, runTag);
      logger.info(`${runTag} aiClient.evaluate took ${Date.now() - t5}ms`);
      
      if (modeString === '1') {
        const hashDecimal = await handleMode1Commit(result, scope, runTag);
        await archiveService.cleanup(tempDir);
        logger.info(`${runTag} TOTAL execution time: ${Date.now() - t0}ms`);
        logger.info(`${runTag} RETURN commit (empty CID)`);
        return {
          jobRunID: id,
          status: 'success',
          statusCode: 200,
          data: {                     // Vector contains only the commitment
            aggregatedScore: [hashDecimal],
            justificationCid: ''      // posted later in Mode 2
          }
        };
      }
 
      // MODE 0 (standard flow) 
      const t6 = Date.now();
      const justificationCid = await createAndUploadJustification(result, tempDir);
      logger.info(`${runTag} createAndUploadJustification took ${Date.now() - t6}ms`);
      await archiveService.cleanup(tempDir);
      logger.info(`${runTag} TOTAL execution time: ${Date.now() - t0}ms`);
      return createSuccessResponse(id, result, justificationCid);
    } 
    // Multi-CID processing
    else {
      logger.info(`Multi-CID (${cidArray.length}) start`);

      // Fetch + extract all archives and triage the bCID (submitted-work) ones.
      // IPFS/extraction failures and anything wrong with the PRIMARY archive throw
      // here and stay on the errored path below; only a deterministically malformed
      // bCID archive is collected, because that is the one case every arbiter can
      // settle identically without an AI call (see utils/bcidValidation.js).
      const t7 = Date.now();
      let stoppedWaiting = false;
      const triage = fetchAndTriageArchives(
        cidArray, tempDir, {
          archiveService, validator, logger, runTag,
          // a primary file named by hash is sized through the cached client before common fetches it
          fetchFromIPFS: (cid) => ipfsClient.fetchFromIPFS(cid),
          // a code-review request on an arbiter that does not serve one, or with a
          // bad layout, is refused before any claim archive is extracted
          checkPrimary: (manifest) => {
            if (codeReviewMode.isCodeReviewManifest(manifest)) {
              codeReviewMode.assertCodeReviewRequest(getCodeReviewConfig(), cidArray);
            }
          },
          shouldStop: () => stoppedWaiting
        }
      );
      const { extractedPaths, malformedBCIDs, archiveData, primaryManifestJson } =
        await codeReviewMode.boundFetches(fetchBoundConfig(), t0, triage, () => {
          stoppedWaiting = true;
          // An extraction already under way may still write into tempDir after this
          // job answers: remove it again once the triage settles, without waiting for that.
          const sweep = () => archiveService.cleanup(tempDir).catch((cleanupError) => {
            logger.error(`${runTag} Error cleaning up temporary directory: ${cleanupError.message}`);
          });
          triage.then(sweep, sweep);
        });
      logger.info(`${runTag} fetchAndTriageArchives took ${Date.now() - t7}ms`);
      // Malformed archives are never kept: jobs fetching at the same moment shared
      // the bytes (and reach the same verdict), but no later job reuses them.
      for (const malformed of malformedBCIDs) fetchCache.forget(malformed.cid);

      let result;
      if (codeReviewMode.isCodeReviewManifest(primaryManifestJson)) {
        // Stake-attestation claim (cids = [listing, claim, prior findings…]): the
        // code-review front gates settle requester errors (thrown: errored, no
        // commit) and claim gate failures (a deterministic INVALID verdict) before
        // any runner or model call; a claim that passes goes to the run: the runner's
        // gates, then the jury (A4b). Whatever it returns is a commitable vector or a throw.
        const t8 = Date.now();
        result = await codeReviewMode.evaluateCodeReview({
          cidArray,
          extractedPaths,
          archiveData,
          malformedBCIDs,
          addendum: addendumString,
          config: codeReviewConfigFor(),
          deps: { archiveService, validator, logger },
          runTag,
          receivedAt: t0, // the deadline runs from receipt: the fetches above count (design §11)
          canaryRequest: { aggId, jobId: id } // what the fault switch measures this request by; it reads nothing else of it
        });
        logger.info(`${runTag} code-review evaluation took ${Date.now() - t8}ms`);
      } else if (malformedBCIDs.length > 0) {
        // The requester's package must itself be sound (it supplies the outcomes),
        // and the request must be consistent with it; both failures are the
        // requester's, not the submitter's, so they keep the errored path.
        const t8 = Date.now();
        const primaryManifest = await manifestParser.parse(extractedPaths[cidArray[0]]);
        await validator.validateMultiCIDLogic(primaryManifest, cidArray);
        logger.info(`${runTag} primary manifest parse (malformed-bCID path) took ${Date.now() - t8}ms`);

        result = buildMalformedSubmissionVerdict(primaryManifest, malformedBCIDs);
        logger.warn(`${runTag} Malformed bCID archive(s) ` +
          `${malformedBCIDs.map(e => `${e.cid}:${e.check}`).join(', ')} → deterministic verdict ` +
          `"${result.scores[0].outcome}" (no AI evaluation)`);
      } else {
        // Validate all manifests
        const t8 = Date.now();
        for (const cid of cidArray) {
          await archiveService.validateManifest(extractedPaths[cid]);
        }
        logger.info(`${runTag} validateManifest (all) took ${Date.now() - t8}ms`);

        // Parse all manifests
        const t9 = Date.now();
        const { primaryManifest, bCIDManifests } =
          await manifestParser.parseMultipleManifests(extractedPaths, cidArray);
        logger.info(`${runTag} parseMultipleManifests took ${Date.now() - t9}ms`);

        logger.info(`Parsed primary manifest and ${bCIDManifests.length} bCID manifests`);

        // Construct combined query
        const t10 = Date.now();
        let combinedQueryData = await manifestParser.constructCombinedQuery(
          primaryManifest,
          bCIDManifests,
          addendumString
        );
        logger.info(`${runTag} constructCombinedQuery took ${Date.now() - t10}ms`);

        // Fallback implementation if constructCombinedQuery returns invalid result
        if (!combinedQueryData || !combinedQueryData.prompt) {
          logger.warn('constructCombinedQuery returned invalid result, using fallback implementation');

          // Build combined query manually
          let combinedPrompt = primaryManifest.prompt || primaryManifest.query || '';
          let combinedReferences = primaryManifest.references || [];

          // Add bCID content, quoted: it is written by a party to the request, not the requester
          for (const bCIDItem of bCIDManifests) {
            if (bCIDItem && bCIDItem.manifest) {
              const manifest = bCIDItem.manifest;
              if (manifest.prompt || manifest.query) {
                const name = bCIDItem.expectedName || manifest.name || 'bCID';
                combinedPrompt += `\n\n=== SUBMITTED MATERIAL: ${oneLine(primaryManifest.bCIDs?.[name] || name)} ===\n` +
                  fence('SUBMITTED', `${name}, written by the submitter`, manifest.prompt || manifest.query);
              }
              if (manifest.references && Array.isArray(manifest.references)) {
                combinedReferences = [...combinedReferences, ...manifest.references];
              }
            }
          }

          // Add addendum if present
          if (addendumString && primaryManifest.addendum) {
            const sanitizedAddendum = addendumString.replace(/[<>{}]/g, '');
            combinedPrompt += addendumSection(primaryManifest.addendum, sanitizedAddendum);
          }

          combinedQueryData = {
            prompt: combinedPrompt,
            references: combinedReferences,
            outcomes: primaryManifest.outcomes || ['outcome1', 'outcome2'],
            models: primaryManifest.models || [],
            iterations: primaryManifest.iterations || 1
          };

          logger.info('Created fallback combined query with length:', combinedQueryData.prompt.length);
        }

        logger.info('Constructed combined query with length: ' + combinedQueryData.prompt.length);

        // Collect all attachments, each marked with who supplied it: the AI node labels a
        // requester file (the grading rubric) apart from submitted ones (aiClient.js).
        let allAttachments = (primaryManifest.additional || []).map(file => ({ ...file, evidenceSource: 'requester' }));
        for (const bCIDItem of bCIDManifests) {
          if (bCIDItem && bCIDItem.manifest && bCIDItem.manifest.additional && bCIDItem.manifest.additional.length > 0) {
            logger.info(`Adding ${bCIDItem.manifest.additional.length} attachments from ${bCIDItem.manifest.name || 'unnamed manifest'}`);
            allAttachments = [...allAttachments,
              ...bCIDItem.manifest.additional.map(file => ({ ...file, evidenceSource: 'submitted' }))];
          }
        }

        // Create final query object
        const queryObject = {
          prompt: combinedQueryData.prompt,
          models: primaryManifest.models,
          iterations: primaryManifest.iterations,
          additional: allAttachments,
          outcomes: primaryManifest.outcomes
        };

        // Attachments the submission adds past the limits: a deterministic verdict, as for a malformed
        // archive, rather than an error no arbiter commits on (see utils/bcidValidation.js)
        const primaryPath = extractedPaths[cidArray[0]];
        const primaryManifestJson = JSON.parse(await fs.promises.readFile(path.join(primaryPath, 'manifest.json'), 'utf8'));
        // each side has half of the attachment limits to itself (see submissionOverAttachmentLimits)
        const half = halfAttachmentBudget(workBudgetFromEnv());
        const evidenceRoots = Object.values(extractedPaths);
        const overLimits = submissionOverAttachmentLimits({
          requesterAttachments: allAttachments.filter(file => file.evidenceSource === 'requester'),
          bCIDManifests,
          checkRequester: (query) => aiClient.assertAttachmentBudget(query, primaryPath, evidenceRoots, primaryManifestJson, half),
          checkSubmitted: (query) => aiClient.assertAttachmentBudget(query, primaryPath, evidenceRoots, null, half)
        });
        if (overLimits) {
          fetchCache.forget(overLimits.cid);
          result = buildMalformedSubmissionVerdict(primaryManifest, [overLimits]);
          logger.warn(`${runTag} bCID archive ${overLimits.cid} is over the work limits → deterministic verdict "${result.scores[0].outcome}" (no AI evaluation)`);
        } else {
          logger.info(`${runTag} Evaluating combined query with AI service...`);
          const t11 = Date.now();
          result = await aiClient.evaluate(queryObject, primaryPath, runTag,
            Object.values(extractedPaths));
          logger.info(`${runTag} aiClient.evaluate (multi-CID) took ${Date.now() - t11}ms`);
        }
      }

      if (modeString === '1') {
        const hashDecimal = await handleMode1Commit(result, scope, runTag);
        await archiveService.cleanup(tempDir);
        logger.info(`${runTag} TOTAL execution time: ${Date.now() - t0}ms`);
        logger.info(`${runTag} RETURN commit (empty CID)`);
        return {
          jobRunID: id,
          status: 'success',
          statusCode: 200,
          data: {                     // Vector contains only the commitment
            aggregatedScore: [hashDecimal],
            justificationCid: ''      // posted later in Mode 2
          }
        };
      }

      // MODE 0 (standard flow)
      const t12 = Date.now();
      const justificationCid = await createAndUploadJustification(result, tempDir);
      logger.info(`${runTag} createAndUploadJustification (multi-CID) took ${Date.now() - t12}ms`);
      await archiveService.cleanup(tempDir);
      logger.info(`${runTag} TOTAL execution time: ${Date.now() - t0}ms`);
      return createSuccessResponse(id, result, justificationCid);
    }
  } catch (error) {
    // an error can quote the request's addendum, whose machine lines carry keys
    const errorMessage = redactMachineLines(error.message);
    logger.error(`Error processing evaluation for jobRunID ${id}:`, {
      message: errorMessage,
      stack: redactMachineLines(error.stack),
      name: error.name,
      code: error.code
    });

    // A commit that ends in an error leaves its seat without a commit. The readiness state brings
    // its next model probe forward and, if the arbiter turns out unable to evaluate, does not let
    // it answer health calls again before this round's deadline (health/readiness.js). The request
    // itself changes nothing else there.
    if (modeString === '1') {
      const readiness = getReadiness();
      if (readiness) {
        readiness.evaluationFailed();
        readiness.commitFailed(roundAt);
      }
    }

    // A malformed archive on the errored path (the primary, or one the library's
    // parser rejected) must not be served from cache to the next job either.
    if (isUnsafeEvidenceError(error) || isMalformedArchiveError(error) ||
        (typeof LibMalformedArchiveError === 'function' && error instanceof LibMalformedArchiveError)) {
      for (const cid of cidArray) fetchCache.forget(cid);
    }

    // If we detect the custom PROVIDER_ERROR prefix, handle that differently.
    // Mode 0 keeps its historical contract (200 + [0] + an error justification).
    // In mode 1 the aggregator reads aggregatedScore[0] as a COMMITMENT HASH, so a
    // [0] would be accepted as a commit that can never be revealed (mode 2 has no
    // stored result for hash 0). A provider outage is transient, so it must look
    // like every other transient failure: errored, no commit, retry-able.
    if (error.message && error.message.startsWith('PROVIDER_ERROR:') && modeString !== '1') {
      const providerMessage = error.message.replace('PROVIDER_ERROR:', '').trim();
      const justificationCid = await handleProviderError(providerMessage, tempDir);
      
      logger.info(`${runTag} RETURN provider-error cid=${justificationCid}`);
      return {
        jobRunID: id,
        statusCode: 200,
        data: {
          aggregatedScore: [0],
          justification: '',
          error: providerMessage,
          justificationCid
        }
      };
    }

    // A commit run whose input could not be fetched answers with a decline, not with silence:
    // [blame, mode] in place of the commitment (utils/decline.js). Half of a round's seats
    // declining alike ends the round and tells the requester why.
    const decline = modeString === '1' ? declineFor(error) : null;
    if (decline) {
      if (tempDir) await archiveService.cleanup(tempDir).catch(() => {});
      logger.warn(`${runTag} RETURN decline blame=${decline[0]} mode=${decline[1]}`);
      return {
        jobRunID: id,
        status: 'success',
        statusCode: 200,
        data: { aggregatedScore: decline, justificationCid: '' }
      };
    }

    // If it's some other error, clean up and return 500
    if (tempDir) {
      logger.info('Cleaning up temporary directory after error...');
      await archiveService.cleanup(tempDir);
    }

    // Return aggregatedScore with [0] instead of null
    return {
      jobRunID: id,
      status: 'errored',
      statusCode: error.statusCode || 500,
      error: errorMessage,
      data: {
        aggregatedScore: [0],
        justification: '',
        error: errorMessage
      },
    };
  }
};

/**
 * Entry point. Runs the evaluation inside a request context so that fetches
 * made by library code (which never sees the job) are logged with this job's
 * run tag. The fetch cache is exposed for /version and tests.
 */
const evaluateHandler = (request, options) =>
  runWithRequestContext({ runTag: `[EA ${request && request.id}]`, deadlineAt: options && options.deadlineAt },
    () => evaluate(request, options));
evaluateHandler.fetchCache = fetchCache;
evaluateHandler.logger = logger;

/**
 * Mode-1 (commit) helper
 * ----------------------
 * The aggregator (v2) checks a reveal against
 *   keccak256(abi.encode(bytes32 aggId, address operator, uint256[] scores, uint256 salt))
 * in full (all 32 bytes), with a 128-bit salt. The node picks its own salt, so only the hash
 * keeps it from opening one commit two ways; binding the round (aggId) and keeping every bit
 * put a reusable collision out of reach. Stores the result, salt, caller scope and expiry under
 * the 64-hex hash and returns the hash in decimal (what the aggregator reads from scores[0]).
 */
async function handleMode1Commit(result, scope, runTag) {
  const scores = (result.scores || [{ score: 0 }]).map(s => BigInt(s.score));
  const saltHex = crypto.randomBytes(16).toString('hex');   // 128 bits, exactly 32 lowercase hex
  const hashHex = commitmentHash(scope.aggId, OPERATOR_ADDRESS, scores, BigInt('0x' + saltHex));

  logger.info(`EA commit → hash=${hashHex}`);
  await commitStore.save(hashHex, {
    result: boundResult(result),     // the scores are kept as they are: the hash above is over them
    salt: saltHex,
    aggId: scope.aggId,
    scope,
    expiresAt: Date.now() + COMMIT_TTL_MS,
    created: new Date().toISOString()
  });
  logger.info(`${runTag} COMMIT saved hash=${hashHex}`);

  return BigInt('0x' + hashHex).toString();        // decimal for likelihoods[0]
}

/** The v2 commitment: 64 lowercase hex chars, no prefix. */
function commitmentHash(aggId, operator, scores, salt) {
  const encoded = ethers.utils.defaultAbiCoder.encode(
    ['bytes32', 'address', 'uint256[]', 'uint256'],
    [aggId, operator, scores, salt]
  );
  return ethers.utils.keccak256(encoded).slice(2);
}

/**
 * Reveal previously committed result
 */
async function handleMode2Reveal(value, scope, runTag) {
  let hash;
  if (/^[0-9]{1,78}$/.test(value)) hash = BigInt(value);
  else if (/^(?:0x)?[0-9a-f]{1,64}$/.test(value)) hash = BigInt(`0x${value.replace(/^0x/, '')}`);
  else throw requestError('Invalid commitment hash', 400);
  if (hash >= (1n << 256n)) throw requestError('Invalid commitment hash', 400);
  const candidates = new Set([hash.toString(16).padStart(64, '0')]);
  // The dispatcher sends exactly 64 bare hex digits, which can occasionally
  // contain only 0–9. Also support decimal commitments returned by mode 1.
  // Resolve that ambiguity only against this caller's stored scope.
  if (/^[0-9]{64}$/.test(value)) candidates.add(value);
  const matches = [];
  for (const candidate of candidates) {
    const entry = await commitStore.get(candidate);
    if (entry?.scope && Number.isFinite(entry.expiresAt) && Date.now() < entry.expiresAt &&
        entry.scope.jobId === scope.jobId && entry.scope.aggId === scope.aggId &&
        entry.scope.operator === scope.operator) matches.push([candidate, entry]);
  }
  // Check every caller, including callers joining an in-flight upload. The
  // commitment hash and aggId are public protocol data, not credentials.
  if (matches.length !== 1) {
    throw requestError('Reveal not authorized for this request', 403);
  }
  const [hashHex, commit] = matches[0];
  const response = entry => ({ result: entry.result, justificationCid: `${entry.justificationCid}:${entry.salt}` });
  if (commit.justificationCid) {
    // revealed before with a locally computed CID whose upload never finished (a restart, a long
    // outage): take the upload up again, without making this answer wait for it
    if (commit.uploadPending && !justificationUploads.has(hashHex)) startJustificationUpload(hashHex, commit, runTag);
    return response(commit);
  }
  if (revealOperations.has(hashHex)) return revealOperations.get(hashHex);

  const operation = (async () => {
    // The document's bytes are fixed once (its timestamp is in them) and kept with the commit, so
    // every upload attempt, now or after a restart, pins the same bytes under the same CID.
    let entry = commit;
    if (typeof entry.justificationJson !== 'string') {
      entry = { ...commit, justificationJson: buildJustificationJson(commit.result) };
      await commitStore.save(hashHex, entry);
    }
    const upload = startJustificationUpload(hashHex, entry, runTag);
    const localCid = singleBlockCidV0(Buffer.from(entry.justificationJson, 'utf8'));
    // The reveal window is short (120 s by default, of which the node needs up to about 30 s to see
    // the request) and a missed reveal is the heaviest penalty there is, while the pinning service
    // is one shared dependency that can be slow for minutes. So the upload gets a limited time; past
    // it the reveal goes out with the CID computed from the bytes, and the upload carries on.
    const waited = await Promise.race([
      upload.then((cid) => ({ cid }), (error) => ({ error })),
      new Promise((resolve) => { const t = setTimeout(() => resolve({ timeout: true }), revealUploadWaitMs()); if (t.unref) t.unref(); })
    ]);
    if (waited.cid) return response(await commitStore.get(hashHex) || { ...entry, justificationCid: waited.cid });
    if (localCid && localCidCalibration.trusted) {
      const revealed = { ...entry, justificationCid: localCid, uploadPending: true };
      const current = await commitStore.get(hashHex);
      if (current && current.justificationCid) return response(current);   // the upload landed meanwhile
      await commitStore.save(hashHex, revealed);
      logger.warn(`${runTag} REVEAL with the locally computed CID ${localCid}: the justification upload ${waited.error ? `failed (${String(waited.error.message).slice(0, 120)})` : 'is still running'}; it continues in the background`);
      // an upload that had already failed has ended: start it again, now that the reveal depends on it
      if (waited.error) setImmediate(() => { startJustificationUpload(hashHex, revealed, runTag).catch(() => {}); });
      return response(revealed);
    }
    // No CID to give yet (a document of more than one block, or this process has not yet seen its
    // own computation agree with the pinning service): wait for the upload, as before.
    const justificationCid = await upload;
    return response(await commitStore.get(hashHex) || { ...entry, justificationCid });
  })();
  revealOperations.set(hashHex, operation);
  try {
    return await operation;
  } finally {
    revealOperations.delete(hashHex);
  }
}

// ---------------------------------------------------------------- the justification upload
// One upload per commitment, shared by every reveal request for it and outliving the request that
// started it. It ends by saving the CID with the commit; while it fails it tries again, spaced out,
// for as long as a round can matter (the commit itself is kept for three days).
const justificationUploads = new Map();                 // hashHex -> Promise<cid>
const localCidCalibration = { trusted: false, checked: 0, mismatches: 0 };
const BACKGROUND_UPLOAD_TRIES = 30;
const BACKGROUND_UPLOAD_GAP_MS = 60_000;

function backgroundUploadGapMs(env = process.env) {
  const n = Number(env.EA_BACKGROUND_UPLOAD_GAP_MS);
  return Number.isInteger(n) && n >= 0 ? n : BACKGROUND_UPLOAD_GAP_MS;
}

function revealUploadWaitMs(env = process.env) {
  const n = Number(env.EA_REVEAL_UPLOAD_WAIT_MS);
  return Number.isInteger(n) && n >= 0 ? n : 30_000;
}

function startJustificationUpload(hashHex, entry, runTag) {
  if (justificationUploads.has(hashHex)) return justificationUploads.get(hashHex);
  const json = entry.justificationJson;
  const localCid = singleBlockCidV0(Buffer.from(json, 'utf8'));
  const run = (async () => {
    for (let attempt = 1; ; attempt++) {
      const tempDir = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'verdikta-extract-'));
      try {
        const cid = await uploadJustificationJson(json, tempDir);
        // Calibration: the locally computed CID is used for a reveal only once this process has
        // seen it equal what the pinning service returned, and never again after a difference.
        if (localCid) {
          localCidCalibration.checked++;
          if (cid === localCid) { if (localCidCalibration.mismatches === 0) localCidCalibration.trusted = true; }
          else { localCidCalibration.mismatches++; localCidCalibration.trusted = false; }
        }
        const current = await commitStore.get(hashHex);
        if (current && current.uploadPending) {
          // already revealed with the local CID: that one is on chain and stays the record
          if (cid !== current.justificationCid) logger.error(`${runTag} the pinning service stored the justification as ${cid}, but the reveal gave ${current.justificationCid}: that CID may not resolve`);
          const { uploadPending, ...done } = current;
          await commitStore.save(hashHex, done);
        } else if (current && !current.justificationCid) {
          await commitStore.save(hashHex, { ...current, justificationCid: cid });
          logger.info(`${runTag} REVEAL prepared hash=${hashHex}`);
        }
        return cid;
      } catch (error) {
        if (attempt >= BACKGROUND_UPLOAD_TRIES) {
          logger.error(`${runTag} justification upload for ${hashHex} failed ${attempt} times; giving up: ${String(error && error.message).slice(0, 160)}`);
          throw error;
        }
        const current = await commitStore.get(hashHex).catch(() => null);
        // Nobody has been answered with a CID yet: fail as before (uploadToIPFS has made its own
        // attempts), and the next reveal request starts the upload again. Keep going, spaced out,
        // only for a reveal already sent with the locally computed CID.
        if (!(current && current.uploadPending)) throw error;
        logger.warn(`${runTag} justification upload for ${hashHex} failed (try ${attempt}): ${String(error && error.message).slice(0, 160)}; trying again`);
        await new Promise((resolve) => { const t = setTimeout(resolve, backgroundUploadGapMs()); if (t.unref) t.unref(); });
      } finally {
        await archiveService.cleanup(tempDir).catch(() => logger.error('Reveal temporary-directory cleanup failed'));
      }
    }
  })();
  justificationUploads.set(hashHex, run);
  run.catch(() => {}).finally(() => justificationUploads.delete(hashHex));
  return run;
}

/**
 * Creates and uploads a justification file to IPFS
 * @param {Object} result - The AI evaluation result
 * @param {string} tempDir - Temporary directory path
 * @returns {string} The CID of the uploaded justification
 */
/**
 * The largest justification document this adapter pins, in bytes. Under one IPFS chunk (262,144
 * bytes, utils/localCid.js), so its CID can always be computed here and a reveal never has to wait
 * for the upload; and small enough that a commit record (services/commitStore.js keeps them all in
 * memory for three days) cannot grow with what a requester or a hunter sent (review 2026-12-02).
 */
const MAX_JUSTIFICATION_BYTES = 200_000;
const SHORTENED = 'This justification was shortened by the arbiter: the full document was over its size limit.';

function clipText(value, max) {
  const text = typeof value === 'string' ? value : (value === undefined || value === null ? '' : safeStringify(value));
  return text.length > max ? `${text.slice(0, max)}… (${text.length - max} more characters)` : text;
}

/**
 * The result, cut down until its justification document fits MAX_JUSTIFICATION_BYTES. The scores'
 * numbers are never touched (the commitment is over them); what goes is, in order, the per-model
 * results, then the metadata and the length of the texts and outcome names. A result that still does
 * not fit (thousands of outcomes) is refused: no commit is made for it.
 */
function boundResult(result) {
  if (!result || typeof result !== 'object') return result;
  const fits = (candidate) => Buffer.byteLength(justificationDocument(candidate), 'utf8') <= MAX_JUSTIFICATION_BYTES;
  if (fits(result)) return result;
  const stages = [
    () => { const { model_results, ...rest } = result; return { ...rest, justification: clipText(result.justification, 20000), warnings: [SHORTENED] }; },
    () => {
      const scores = Array.isArray(result.scores)
        ? result.scores.map((s) => (s && typeof s === 'object' ? { ...s, outcome: clipText(s.outcome, 100) } : s))
        : result.scores;
      const bounded = { scores, justification: clipText(result.justification, 2000), warnings: [SHORTENED] };
      if (result.metadata && typeof result.metadata.verdict_source === 'string') {
        bounded.metadata = { verdict_source: clipText(result.metadata.verdict_source, 100) };
      }
      if (result.error) bounded.error = clipText(result.error, 500);
      return bounded;
    }
  ];
  for (const stage of stages) {
    const candidate = stage();
    if (fits(candidate)) return candidate;
  }
  throw requestError('The result is too large to justify (too many outcomes)', 400);
}

/** The justification document of a result, as the bytes that are pinned (never over the size limit). */
function buildJustificationJson(result) {
  return justificationDocument(boundResult(result));
}

function justificationDocument(result) {
  // Build justification content with backward compatibility
  const justificationContent = {
    scores: result.scores || [{outcome: 'default', score: 0}],
    justification: result.justification || '',
    timestamp: new Date().toISOString(),
    // Self-reported arbiter version: responses are the only remote observation
    // channel for deployed arbiters, so each justification identifies the
    // software that produced it (consumers ignore unknown fields).
    arbiter: collectVersionInfo()
  };

  // Include enhanced error reporting fields if present (backward compatible)
  if (result.metadata) {
    justificationContent.metadata = result.metadata;
  }

  if (result.model_results && result.model_results.length > 0) {
    justificationContent.model_results = result.model_results;
  }

  if (result.warnings && result.warnings.length > 0) {
    justificationContent.warnings = result.warnings;
  }

  // Include error field if present (for catastrophic failures)
  if (result.error) {
    justificationContent.error = result.error;
  }
  return JSON.stringify(justificationContent, null, 2);
}

/** Pin a justification document (its exact bytes) and return the CID the service gives it. */
async function uploadJustificationJson(json, tempDir) {
  const justificationPath = path.join(tempDir, 'justification.json');
  await fs.promises.writeFile(justificationPath, json);
  logger.info('Uploading justification to IPFS...');
  const ipfsUploadStart = Date.now();
  const justificationCid = await pinnedCid(await ipfsClient.uploadToIPFS(justificationPath));
  logger.info(`IPFS justification upload took ${Date.now() - ipfsUploadStart}ms (cid ${justificationCid})`);
  return justificationCid;
}

/**
 * What the pinning service answered, if it is a CID and nothing else. The value goes on chain as
 * `<cid>:<salt>` and into the commit record: the service's JSON is not trusted to hold a bare CID
 * (anything with a ':' or a ',' in it would be read as another field of the reveal). Not one: the
 * upload failed, as any other upload failure.
 */
async function pinnedCid(value) {
  try {
    await assertBareCID(value);
  } catch (_error) {
    throw new Error('The pinning service did not return a CID for the justification');
  }
  return value;
}

async function createAndUploadJustification(result, tempDir) {
  logger.info('Creating justification archive...');
  return uploadJustificationJson(buildJustificationJson(result), tempDir);
}

/**
 * Handles a provider error by creating an error justification
 * @param {string} providerMessage - The error message
 * @param {string} tempDir - Temporary directory path
 * @returns {string|null} The CID of the uploaded error justification or null
 */
async function handleProviderError(providerMessage, tempDir) {
  let justificationCid = null;
  if (tempDir) {
    try {
      const justificationPath = path.join(tempDir, 'justification.json');
      const justificationContent = {
        scores: [{outcome: 'error', score: 0}],
        justification: '',
        error: providerMessage,
        timestamp: new Date().toISOString()
      };
      await fs.promises.writeFile(
        justificationPath,
        JSON.stringify(justificationContent, null, 2)
      );

      const ipfsErrorUploadStart = Date.now();
      justificationCid = await pinnedCid(await ipfsClient.uploadToIPFS(justificationPath));
      logger.info(`IPFS error justification upload took ${Date.now() - ipfsErrorUploadStart}ms`);
      logger.info(`Error justification uploaded with CID: ${justificationCid}`);

      // Clean up after uploading error justification
      logger.info('Cleaning up temporary directory after provider error...');
      await archiveService.cleanup(tempDir);
    } catch (uploadError) {
      logger.error('Failed to upload provider-error justification to IPFS:', uploadError);
      // Still try to clean up
      await archiveService.cleanup(tempDir);
    }
  }
  
  return justificationCid;
}

/**
 * Creates a success response object
 * @param {string} id - The job run ID
 * @param {Object} result - The AI evaluation result
 * @param {string} justificationCid - The CID of the uploaded justification
 * @returns {Object} The success response object
 */
function createSuccessResponse(id, result, justificationCid) {
  logger.info(`RETURN`, {
    aggScore: (result.scores || []).map(s => s.score),
    cid: justificationCid
  });
  return {
    jobRunID: id,
    statusCode: 200,
    status: 'success',
    data: { 
      aggregatedScore: (result.scores || [{score: 0}]).map(s => s.score),
      justificationCid
    },
  };
}

module.exports = evaluateHandler;
module.exports.commitmentHash = commitmentHash;
// for tests: whether a locally computed justification CID is trusted yet, and the uploads in flight
module.exports._localCidCalibration = localCidCalibration;
module.exports._boundResult = boundResult;
module.exports.MAX_JUSTIFICATION_BYTES = MAX_JUSTIFICATION_BYTES;
module.exports._justificationUploads = justificationUploads;
