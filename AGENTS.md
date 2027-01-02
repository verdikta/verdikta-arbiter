# AGENTS.md — Verdikta Arbiter Onboarding

> Fast-start guide for AI agents (and new engineers) working in this repository.
> Read this first. It reflects the **actual code** as of this writing, not
> aspirational marketing docs. Where older docs disagree with code, the code
> wins — see [Known doc caveats](#known-doc-caveats).

---

## 1. What this repo is

A **Verdikta Arbiter** is a self-hostable node that acts as a **decentralized,
AI-powered oracle for dispute resolution / evaluation** on the Base blockchain
(Base Sepolia testnet and Base Mainnet).

A smart-contract client (an "application") asks a question with a fixed set of
possible **outcomes** plus supporting **evidence**. A panel ("jury") of AI models
scores the outcomes, and the arbiter returns a numeric score vector plus a
written justification, recorded on-chain and on IPFS. Multiple independent
arbiters are aggregated by an on-chain **Dispatcher** so no single node decides.

This repo is **one arbiter node** (the operator-hosted software + the operator
smart contract). It is *not* the Dispatcher/aggregator contract, the
`@verdikta/common` library, or the client applications — those live elsewhere.

---

## 2. The five components

| Component | Dir | Tech | Role |
|---|---|---|---|
| **AI Node** | `ai-node/` | Next.js 14 + TypeScript | Runs the model panel, aggregates weighted scores, writes the justification. The "brains". |
| **External Adapter (EA)** | `external-adapter/` | Node.js + Express | Chainlink bridge. Fetches evidence from IPFS, calls the AI Node, handles commit-reveal, uploads justification to IPFS (Pinata). |
| **Chainlink Node** | `chainlink-node/` | Chainlink Core + Postgres (Docker) | Watches chain for oracle requests, runs the job pipeline, submits results on-chain. |
| **Arbiter Operator** | `arbiter-operator/` | Solidity 0.8.19 + Hardhat | `ArbiterOperator.sol` — a Chainlink Operator with multi-word responses + a ReputationKeeper allow-list. |
| **Installer** | `installer/` | Bash + Docker | Installs, upgrades, funds, registers, and diagnoses a node. |

Supporting dirs: `testing-tool/` (AI-Node-level scenario harness), `docs/`
(MkDocs operator docs), `installer/docs/` (operator guides), `testing-tool` and
`external-adapter/doc/` (specs).

---

## 3. End-to-end request lifecycle (the mental model)

```
Client contract ──► ReputationAggregator ──► drawJury: selects arbiters by class (ReputationKeeper)
  requestAIEvaluationWithApproval          └─► ArbiterOperator (per node)
                                                      │ emits OracleRequest log
                                                      ▼
                                              Chainlink Node (directrequest job)
                                                      │ "verdikta-ai" bridge
                                                      ▼
                                              External Adapter  POST /evaluate
                                                      │  (fetch IPFS archive)
                                                      ▼
                                              AI Node  POST /api/rank-and-justify
                                                      │  (query model panel)
                                                      ▼
                                    scores[] (sum 1,000,000) + justification
                                                      │  (EA uploads justification → IPFS CID)
                                                      ▼
              Chainlink job encodes (requestId, uint256[] scores, string cid)
                        └─► ArbiterOperator.fulfillOracleRequestV ──► callback
                        └─► ReputationAggregator aggregates commit-reveal responses
                        └─► client reads getEvaluation(aggId)
```

### How applications call the network (client contract API)

Clients never talk to an arbiter directly. They interact with the **ETH-funded
`ReputationAggregator`** (a.k.a. "Verdikta Aggregator"), which lives in a
separate repo/deployment (`verdikta-dispatcher/reputationBasedAggregator`). This branch targets the
**v2** aggregator (dispatcher `beacon` branch; not deployed yet, addresses set at the v2
deployment). The v1 interface (7-argument request, `maxTotalFee(maxFee)`, no draw) is in the
dispatcher's `MIGRATION.md`. The two example apps
(`verdikta-applications/example-frontend`, `.../example-bounty-program`) both use:

```solidity
struct Jury { uint8 K; uint8 M; uint8 N; uint8 P; uint40 timeout; }
// K drawn, M promoted, N counted, P clustered; timeout in seconds, run from the draw.
// A late close (30 s to promote) and promotion (revealWindow, 120 s) extend the deadline:
// a result can come up to draw + timeout + 150 s. Read getRoundInfo(aggId).deadline.

// submit (payable; ETH prepay topped up from ethOwed credit, any excess back to credit)
function requestAIEvaluationWithApproval(
  string[]  cids,                    // one or more IPFS CIDs (evidence packages / bCIDs)
  string    addendumText,            // real-time text appended to the prompt
  uint256   alpha,                   // selection blend of quality and timeliness, 0..1000 (e.g. 500)
  uint256   maxFee,                  // per-arbiter fee ceiling, in wei (capped at maxOracleFee())
  uint256   minFee,                  // fee floor (item 8): each juror is paid max(posted fee, minFee); 0 = none
  uint256   estimatedBaseCost,
  uint256   maxFeeBasedScalingFactor,
  uint64    requestedClass,          // ClassID (default 128) → which arbiter pool serves it
  bool      withBeacons,             // optional jury-beacon stage
  Jury      jury                     // checked per request, else BadJury
) external payable returns (bytes32 aggId);   // aggId = bytes32(roundId), sequential

function maxTotalFee(uint256 maxFee, uint256 minFee, bool withBeacons, uint8 K, uint8 P) view returns (uint256);
function drawJury(bytes32 aggId);    // from block B+2; with beacons, a second call once 2 beacon values are in
function getJury(bytes32 aggId) view returns (uint8 K, uint8 M, uint8 N, uint8 P, uint40 timeout);

// read back once finalized (phase 6) or settled
function getEvaluation(bytes32 aggId)
  returns (uint256[] likelihoods, string justificationCID, bool valid);

// events
event RequestAIEvaluation(bytes32 indexed aggRequestId, string[] cids);
event FulfillAIEvaluation(bytes32 indexed aggRequestId, uint256[] aggregated, string justifications);
```

`BadJury` unless K >= M >= N >= P >= 1, N <= 40, P >= 2 unless N == 1, K <= `maxJury()` (default 50)
and K <= the keeper's `shortlistSize()` (60), and `tPlus()` (155 s) < timeout <= `maxTimeout()`
(7,200 s), timeout >= 900 s (`AggregatorLib.MIN_TIMEOUT`) and <= one day (86,400 s, `AggregatorLib.MAX_TIMEOUT`, whatever `maxTimeout()` says). The aggregator has no `K()`/`M()`/`N()`/`P()`/`responseTimeoutSeconds()`: the jury is the
request's. Class presets (Small 6/5/4/3/900 s, Medium 8/5/4/3/900, Large 21/16/13/10/900, Jumbo
50/38/27/17/900 with beacons) are app-level, not protocol constants.

`likelihoods` are on the arbiters' 0..1,000,000 scale (an n-outcome answer sums to 1,000,000; a
one-number answer is a single score); the rich JSON (scores + justification text) lives at
`justificationCID` on IPFS. A round: request (block B) → `drawJury` → commits → the commit phase closes
at the M+-th commit or after T+ with at least M (`closeCommits`) → `promote` (from C+2) draws M of the
commits → reveals → finalization at the N-th counted reveal → `settle` after the deadline applies the
scores. M+ = K - max(1, floor((K - M) / 2)), never below M (Small 6/5: 5, Medium 8/5: 7, Large 21/16:
19, Jumbo 50/38: 44): a Small round's fifth commit closes the phase, all five committers are promoted,
and the sixth seat's later commit is ignored. A round's T+ is `tPlus()` (155 s) or its timeout /
`tPlusDivisor()` (6 by default, an owner setting), whichever is longer (900 s → 155, 1,800 → 300, 3,600 → 600, 7,200 → 1,200);
`getRoundInfo(aggId).windowEnd` holds it. These rules, the 7,200 s `maxTimeout()`, the bonus factor and
the -20 idle charge below are the source's since 2026-12-24; the deployed testnet contracts still use
the earlier values (M+ = M + ceil((K - M) / 2), T+ = `tPlus()`, 3,600 s, bonus 3 x the fee, idle -50)
until the next deployment. Known **v1** aggregator deployments used by the example apps: Base Sepolia
`0xe8a385E473EA710c5a88Cc72681a16a26fe380e4`, Base Mainnet
`0xd8F38bCBEE43bE3bd31655a563f20c9B3e67142a` (v1 only; verify before relying on these —
they are network state, not tracked in this repo; see `docs/deployments.md`).

**Request admission (security hardening).** The operator now checks the real
ERC-677 sender against configured ReputationKeepers before creating a commitment
or emitting `OracleRequest`. Empty lists deny access; keeper calls are bounded
and malformed/reverting responses cannot grant it. Both request entry points
require a version-2 request with requester = callback. The Chainlink job checks
`isAuthorizedRequest` at `latest` before its bridge and again before `ethtx`;
all fulfillment methods retain a final approval check. The adapted Operator is
pinned to `@chainlink/contracts@1.4.0`; its exact diff is tested. See
`docs/development/request-authorization.md`.
`installer/tests/job-timeouts.integration.sh` runs the job template on the real
2.23.0 binary against this checkout's operator (credential, answer on chain, both
gates, an answer after `EXPIRYTIME`) and against a legacy one (the fixture
`contracts/test/LegacyArbiterOperator.sol`: the in-place update, an unapproved
requester stopped before the bridge, the migration's move of the jobs);
`arbiter-operator/test/support/job.js` is a model of it and proves nothing about
Chainlink by itself.

**An operator deployed before that ("legacy") is not a proxy and cannot get the
check, and its node takes every release all the same.** Until 2026-11-26 the
upgrade refused such a node, and the first owner outside the canaries who was
asked to upgrade got a seven-step manual migration back from their agent. Now
`upgrade-arbiter.sh` reads which operator the node has before it stops anything
(`job-template.cjs mode`; rules in `check-request-authorization.cjs`,
`describe`) and goes on: a legacy node's jobs ask the ReputationKeeper
`isContractApproved(requester)` at the template's two gates (three task lines
differ, `legacyGate`), so an unapproved sender's run stops before the adapter,
with nothing on chain. Replacing the contract is the owner's own step,
`installer/bin/migrate-operator.sh` (`--check` reads only): deregister, wait
out rounds in flight, deploy, carry the node keys over, repoint, move each job
under its own id, register the same ids on the same classes and fee, verify. A
registration is on (operator, job id), so a migrated job starts with a new
job's reputation: that cost is why it is not part of an upgrade. "Legacy" is
read only from a version call that *reverts* on a contract that answers
`isReputationKeeperListEmpty()`; an RPC failure is never legacy. A legacy
operator's keeper is its aggregator's, believed only if it holds a registration
of one of the node's jobs (a stale `AGGREGATOR_ADDRESS` would make every job
refuse the live dispatcher).

Key files to trace this:
- Job pipeline: `chainlink-node/basicJobSpec` (a `directrequest` template; `{...}` placeholders are filled at registration).
- EA entry + modes: `external-adapter/src/handlers/evaluateHandler.js`.
- EA → AI Node: `external-adapter/src/services/aiClient.js`.
- Deliberation: `ai-node/src/app/api/rank-and-justify/route.ts`.
- Fulfillment: `arbiter-operator/contracts/ArbiterOperator.sol` (`fulfillOracleRequestV`).

### Commit-reveal aggregation (important, non-obvious)

Because several arbiters answer the same request, the Dispatcher uses
**commit-reveal** so nodes can't copy each other. The EA encodes this in the
`data.cid` string via a **mode prefix**:

- **Mode 0** (`Qm...`): standard — evaluate now, upload justification, return `scores + cid`.
- **Mode 1** (`1:Qm...`): **commit** — evaluate, store `{result, salt}` locally (`commitStore`), return only the 256-bit hash commitment (as a decimal) in `aggregatedScore[0]`. No CID yet.
- **Mode 2** (`2:<64 hex>`): **reveal** — require the same job ID, aggregation ID and configured operator as the commit, upload once, and return `scores` + `justificationCid:salt` (the salt as 32 hex chars). Retain the result/CID/salt until the commit's three-day expiry so concurrent calls and retries are idempotent.
- **The commit store is on disk** (`services/commitStore.js`): one file per commitment, `<install>/commit-store/<64 hex>.json` (dir 0700, file 0600; `COMMIT_STORE_DIR` overrides), written to a unique temp file, fsynced and renamed before the commit is answered, loaded at startup, expired records removed every 15 min. A restart or upgrade between commit and reveal keeps the reveal; losing it would be a failed reveal (`T_MISS_FAILED`, a block, a ban on repeats). Tests: `__tests__/services/commitStore.test.js`; `jest.setup.js` points every test file at its own temp dir.
- **v2 format only.** A node still registered on the v1 dispatcher makes commits v1 can never open: exit v1 before upgrading (`installer/docs/maintenance/upgrading.md`). There is no dual mode: `aggId` is opaque to the node, and test fixtures use hash-shaped ids.

The commit hash = `keccak256(abi.encode(bytes32 aggId, address OPERATOR_ADDRESS, uint256[] scores, uint256 salt))`, all 32 bytes, with a 128-bit salt (the v2 aggregator, verdikta-dispatcher items 4 and 5; v1 took 128 bits of a SHA-256 without the round). Binding the round and keeping every bit means no commit can be opened two ways in practice. This is why the EA **requires `OPERATOR_ADDR`** in its env. `evaluateHandler.commitFormat.test.js` pins the formula to the dispatcher's own test helper.

**Health calls (v2 keeper).** The keeper sends health calls (`HealthCall(key, sentAt)`) to jurors,
random probes and beacons. Each must be answered within 60 s with the next value of the job's hash
chain, or the arbiter is frozen (not selectable) until it answers.
- **The chain:** a secret seed `s`, `v[n] = s`, `v[i-1] = keccak256(v[i])`. The head `v[0]` is
  registered with `registerArbiter`.
- **Where it lives:** `external-adapter/src/health/chainStore.js` keeps one file per job key,
  `<install>/health-chains/<key>.json`, 0600, outside what an upgrade replaces (override with
  `HEALTH_CHAIN_DIR`). The file holds the seeds: **back it up with the node's keys**.
- **Re-sync (keeper, 2026-11-23):** when the keeper's head is on none of a key's chains (registered
  with head 0 from a browser, or the file lost) or the chain is used up, the adapter answers with a
  fresh chain's head (`resync: true`). The keeper adopts a mismatched plain answer as its head and keeps
  the arbiter frozen until it answers a call sent after the re-sync; the job's next answer sends that
  call and the one after answers it. Always a fresh chain: revealed values would be predictable beacon
  values. A chain file that exists but can't be read still stops the adapter (restore or remove it).
- **How it is answered:** the Chainlink cron job `chainlink-node/healthJobSpec`, one per arbiter job,
  every 10 s:
  1. It reads `keeper.healthState(key)` with an `ethcall`.
  2. While a call is pending, it asks the adapter over the same bridge. The body is
     `data.healthKey` plus `data.head`, handled by `src/health/healthHandler.js`.
  3. It sends `rotateChain(key, preimage, newHead)` from the node's key. With `newHead == preimage`
     that is a plain answer; a different `newHead` installs the next chain.
- **What the adapter controls:** the job fixes the keeper address and the key, so the adapter only
  supplies the two values. It never reads the chain itself.
- **Rotation:** a new chain is created and saved 1,000 values before the old one ends.
- **No repeats:** a head answered in the last 20 s is not answered again.
- **Stale reads (2026-11-25):** old chains are kept for `RETAIN_MS` (1 day) after the keeper's head
  reaches the newest chain (`landedAt`) and it has been answered from (`chainStore` `prune`), so a
  lagging read is recognised instead of forcing a re-sync. The file's `mark` (last head answered) and
  each chain's `served` (highest index handed out) are saved before every answer. A head behind the
  mark, or the unknown head a landed re-sync replaced (`from`), is skipped for `STALE_GRACE_MS`
  (25 s); after that it is answered, or re-synced if more than 2 behind on the same chain. A head
  beyond `served` abandons that chain (`abandoned`) and re-syncs. The keeper's `StaleAnswer` makes a
  stale answer harmless either way. Bridge-token holders can still step a chain one value ahead of
  the keeper (the adapter never reads the chain); that ends in a re-sync of the node.
- **Registration:** `arbiter-operator/scripts/register-oracle-cl.js` creates each job's chain before
  registering its head.

**Arbiter lifecycle on the v2 keeper (`ReputationKeeper.sol`, dispatcher `beacon` branch).** An
arbiter is one job: its key is `keyOf(oracle, jobId)` = `keccak256(abi.encodePacked(oracle, jobId))`.
- **Operator gate:** the `ArbiterOperator` admits requests only from aggregators approved by a keeper on
  its list, so the operator owner must call `addReputationKeeper(<v2 keeper>)`. The v2 keeper keeps
  `isContractApproved` for this. `register-oracle-cl.js` (via `lib/request-authorization.js`) adds the
  keeper when the signer owns the operator, and stops before staking if the aggregator is not approved
  by the keeper or not authorized by the operator.
- **Register:** `registerArbiter(address oracle, bytes32 jobId, uint64 fee, uint64[] classes, bytes32
  chainHead)`. Caller: the operator's `owner()` or the keeper owner (`NotArbiterOwner`). `fee` in wei
  of ETH, > 0 (`BadParams`); 1 to 5 classes (`BadClasses`); `AlreadyRegistered` for a live key. Pulls
  `stakeRequirement()` (default 100e18 wVDKA, the keeper's immutable `verdiktaToken()`) from the caller
  with `transferFrom`. Head 0 is allowed (a browser registration, which cannot hold a chain): the
  arbiter starts frozen in re-sync and the health job sets its chain. A returning key (after
  `completeExit`) starts anew, like a new key: both scores at the start value (500), no offenses, and
  the classes of the new registration; a banned key can never
  register. The script refuses a fee above the aggregator's `maxOracleFee()` (default 4e14 wei), since
  such an arbiter is never eligible.
- **Owner controls:** `setPaused(key, bool)` (not selected while paused), `setFee(key, uint64)`,
  `topUpStake(key, uint96)`. Caller: operator owner or keeper owner. No installer script wraps them.
- **Health:** `healthState(key)` → `(pending, sentAt, head)`; `isFrozen(key)`; `callDeadline()` (60 s).
  Answers: `answerHealthCall(key, preimage)` or `rotateChain(key, preimage, newHead)` from an authorized
  sender of the operator or its owner (`NotAuthorizedResponder`). `requestHealthCall(key)` (same callers)
  asks for a call, to end a re-sync or check a restart. Events: `HealthCall`, `HealthAnswered`,
  `ChainResynced`. A frozen arbiter is not selected. One frozen at a round's deadline is not scored for
  that round (`OutcomeSkippedFrozen`) unless it committed in it: a commit proves it was up.
- **Exit:** `requestExit(key)` (selection stops at once; `AlreadyExiting` on a second call), then
  `completeExit(key)` once `getArbiter(key).exitAt` has passed (`StillBonded` before; `Blocked` while
  blocked). `unbondingPeriod()` is 2 days by default, never below one day plus the keeper's `maxRound()` (the longest round, 1 day by default, owner-set). The stake
  goes to the operator's `owner()`, and the key's class slots are freed. A frozen arbiter can exit.
  `unregister-oracle-cl.js` does whichever step is due.
- **Selection:** from the class list as of the request block, by a seeded random walk (shortlist 60,
  `maxScan` 350), weighted by reputation (`alpha` blends quality and timeliness) and fee. Eligible: registered,
  not paused/banned/exiting/under-staked/blocked/frozen, posted fee <= the request's ceiling. Every
  juror and `liveRandom` (3) other shortlisted arbiters get a health call. **A thin pool repeats
  arbiters:** with m < K eligible, slot k holds pick k mod m, and a repeated arbiter answers, is paid
  and is scored once per slot. The draw fails (refunded) only with zero eligible (`NoEligibleArbiters`).
- **Earnings (ETH, in the aggregator's `ethOwed`, to the operator's `owner()`):** each dispatched slot
  is credited `max(posted fee as of B, the request's minFee)` at the draw (`BasePayment`); each
  revealed answer in the cluster gets that x `bonusFactor()` / 10 x K / P more at finalization
  (`BonusPayment`; `bonusFactor()` is in tenths, default 10, so a round's P bonuses total its K base
  fees: 2 fees each for Small, 2.67 Medium, 2.1 Large, 2.94 Jumbo); a jury beacon whose value is used gets one fee, the same max (`BeaconPayment`).
  **Committer share:** a round with at least M commits that was never promoted (phase 4 at the
  deadline, or phase 3 with commits >= M) splits its unspent prepay equally among the slots that
  committed, at `settle` (`CommitPayment(aggId, payee, amount)`, one per committed slot; counted in the
  round's `rewards`). **Arbiter pool:** forfeits (a cancelled undrawn round, a missed beacon quorum, a
  seed-dependent draw failure after a beacon stage, a committer share's indivisible remainder) credit
  `ethOwed(address(0))`, which nobody can withdraw. Each `drawJury` that draws a jury pays an eighth of
  it to one registered arbiter picked uniformly by the keeper's `poolPayee(seed)` from that draw's seed
  (`PoolPayment(aggId, payee, amount)`, emitted by the aggregator). At most two picks, skipping arbiters
  that are paused, banned, exiting or understaked; both miss and nobody is paid that draw. So a
  registered arbiter in good standing can be paid without being drawn; no job code is involved.
  Withdraw with `withdrawEth()` from the owner wallet (or `withdrawEthFor(owner)`). No script here
  does it. Selection weighs the fee the requester pays, so a posted fee below the floor gains no weight.
- **Scoring (settlement, `applyOutcomes`):** two scores, quality and timeliness, 0..`cap` (1000), new
  keys start at 500. Timeliness: promoted and revealed +20; promoted, no reveal, round finished -200;
  promoted, no reveal, round failed -500; no commit when the round failed for lack of commits -400
  (only to a slot that was sent the job, and only if at least half of the K seats committed: a round with
  fewer commits charges nobody, since that is the request's or a shared outage's fault); committed but not promoted, no change;
  no commit (sent the job) when the round finished with a result -20 (`idle`; small, because commits close early
  and an honest juror can lose that race; a frozen arbiter is not charged).
  Quality (the revealed answer against the round's median and spread): close +20, off -50, far -200.
  A score that reaches 0 blocks the arbiter for `lockDuration` (24 h) x 2^offenses and restarts it at
  500; one offense is forgiven per `decayPeriod` (90 days); the `maxOffenses`-th (3) block is a
  permanent ban. Burns (`burnPerBlock`, `burnOnBan`) are off by default. Points are owner-set
  (`setPoints`).
- **Jury beacons** (a request with `withBeacons`): the keeper picks up to 4 beacons from the class and
  sends each a health call; the beacon value is the arbiter's next chain value, so the health job
  answers it with no beacon-specific code. The first 2 values revealed within 120 s are used and paid.
  Answer promptly: a slow node loses the payment, and one past `callDeadline` is frozen.
- **Views:** `getArbiter(key)` → `(oracle, quality, timeliness, offenses, flags, blockedUntil, fee,
  callSentAt, callAnsweredAt, stake, checkpoints, exitAt)`, flags 1 registered, 2 paused, 4 banned,
  8 exiting, 16 call pending, 32 under-staked, 64 re-sync; `arbiterClasses(key)`, `jobIdOf(key)`,
  `isEligible(key, maxFee)`, `eligibleCount(cls, maxFee)`. `arbiter-operator/scripts/query-oracle-classes.js`
  reads `getArbiter` and `healthState`.

Multiple comma-separated CIDs after the prefix ⇒ multi-CID (multi-party)
evaluation; an optional trailing `:addendum` appends real-time text to the prompt.

**Malformed bCID (submitted-work) archives settle, they do not abort.** In the
multi-CID path the EA pre-validates every archive after the first
(`external-adapter/src/utils/bcidValidation.js`). A bCID archive that is
deterministically malformed (not a ZIP, no/invalid `manifest.json`, no
`primary`, primary file missing or not JSON, no `query`, name mismatch) yields a
verdict with the full 1,000,000 on the **first outcome** of the primary
manifest (`DONT_FUND` for bounties) and a justification naming the failed check;
that verdict goes through the normal commit/reveal tail. Transient failures
(IPFS, AI provider, disk) and problems in the **primary** archive still return
the errored/500 response and never commit.

**A stake-attestation claim settles from the runner's report**
(`external-adapter/src/codeReview/`; its README has the table). One deadline runs
from receipt (780 s; it follows the round's own deadline when the request carries one: less when
the round leaves less, more, up to `CODE_REVIEW_MAX_DEADLINE_MS`, when it leaves more), one runner call serves all of this operator's jobs on a
claim, and only fields of a report common accepts decide: a failed gate or a tamper
flag is a deterministic INVALID, a failed integrity check alone is all weight on
DUPLICATE (bond back, owner decision Q35), every gate passing goes to the jury.
Anything else abstains: errored, no commit. The uploaded justification starts with a
deterministic Execution evidence block, which holds no text a hunter wrote.

---

## 4. Data contracts (get these right)

### Manifest / evidence archive
Evidence is a ZIP archive stored on IPFS containing a `manifest.json`. Parsing
is done by **`@verdikta/common`** (`manifestParser`), not local code. Full spec:
`external-adapter/doc/MANIFEST_SPECIFICATION.md`. Shape:

```json
{
  "version": "1.0",
  "primary": { "filename": "primary_query.json" },
  "juryParameters": {
    "NUMBER_OF_OUTCOMES": 2,
    "AI_NODES": [ { "AI_PROVIDER": "OpenAI", "AI_MODEL": "gpt-4o", "WEIGHT": 0.5, "NO_COUNTS": 1 } ],
    "ITERATIONS": 1
  },
  "additional": [ /* attachment file descriptors */ ],
  "bCIDs": { /* multi-party archive name → description */ },
  "addendum": "optional real-time data description"
}
```
`primary_query.json` holds `{ "query": "...", "outcomes": ["A","B"], "references": [] }`.

### AI Node `POST /api/rank-and-justify` (the core internal API)
Request:
```json
{
  "prompt": "…",
  "outcomes": ["Yes", "No"],
  "models": [ { "provider": "OpenAI", "model": "gpt-4o", "weight": 0.5, "count": 1 } ],
  "iterations": 1,
  "attachments": ["data:image/png;base64,…", "raw text …"],
  "attachmentNames": ["submission/page.png", "notes.txt"]
}
```
(`attachmentNames` and `requestTag` are optional; the EA sends both.)
Response (see `ai-node/API_RESPONSE_SPECIFICATION.md`):
```json
{
  "scores": [ { "outcome": "Yes", "score": 650000 }, { "outcome": "No", "score": 350000 } ],
  "justification": "…",
  "metadata": { "models_requested": 2, "models_successful": 2, "success_threshold_met": true },
  "model_results": [ … ],
  "warnings": [ … ]
}
```
Rules that matter:
- **Scores are integers summing to 1,000,000** (enforced in prompt + parsing).
  A reply the parser cannot read (prose instead of the JSON object, or scores
  with another sum) gets **one** repair call to the same model, without tools:
  it returns the scores its reply states, rescaled to 1,000,000, and the reply
  stays the justification (`ai-node/src/utils/repairModelResponse.ts`). Only if
  that fails is the model a `parsing_error`.
- Models run **in parallel** with per-model + per-request timeouts.
- **The arbiter answers with the jurors that are available; one is enough** (owner
  decision 2026-12-31; `ai-node/src/utils/juryQuorum.ts`). A juror that times out,
  cannot be parsed after the repair call, or is refused or unknown at its provider is
  excluded from aggregation and named in the result record. Only when no juror answers
  does the request end with HTTP 400; the EA then errors in commit mode and commits
  nothing (mode 0 keeps its `200 + [0]`). The cost is known: until 2026-11 half the jury
  was enough, and a two-model jury was one model's verdict whenever the other failed
  (12 of 314 two-juror evaluations in a month of bounty records, three of bounty 398's
  six), so from 2026-11 to 2026-12-31 every juror was required by default.
  `MIN_SUCCESSFUL_MODELS_PERCENT` (default 0; no installer sets it) is the operator's
  setting: `1` requires every juror, `0.5` half. The e2e scenario `incomplete-jury`
  expects the every-juror rule and passes only against canaries set to `1`. Whole-request timeout ⇒ HTTP 408.
- The final **justification** is generated by a separate `JUSTIFIER_MODEL` (env, `provider:model` form).
  It starts with a block the arbiter computes itself (`ai-node/src/utils/resultRecord.ts`):
  the result by outcome name, each juror's own scores and weight, and every juror that
  gave no score. The justifier is handed that block and asked to explain it; given only a
  bare vector it explained a FUND of 432,500 as "FUND = 865,000" (bounty 398). The same
  numbers are `model_results[].weight` / `.scores`.
- **No provider message enters a response as it came.** The EA publishes
  `justification`, `model_results` and `warnings` on IPFS, and in mode 0 the
  `error` of a 400; one of bounty 398's public records holds OpenAI's 401 with
  the operator's key (masked by OpenAI, which nothing guarantees) in three
  fields. `error_message`, the warning built from it and each reason of the
  400 go through `redactProviderText` (`ai-node/src/utils/`), once, where they
  enter the response; `error_type`, `http_status` and `error_code` are as they
  were; the justification's line for a failed model, which the justifier reads
  too, and the justifier-failure fallback are written from those fields in the
  record's words (`jurorFailure`), never from the message; the whole message is
  in the node's log only. Code mode's error body is redacted the same way.
  Contract: `ai-node/API_RESPONSE_SPECIFICATION.md`, "Provider text in a
  response"; `rank-and-justify.redaction.test.ts` replays the bounty-398
  message on the 200 and 400 paths.
- **A PDF reaches each juror in the best form that juror can read**
  (`ai-node/src/lib/attachments/pdfRouting.ts`): the file itself for a juror whose
  provider, model and route read PDFs, the extracted text plus a line in that
  juror's own prompt ("Only its text is shown to you ...") for any other. Every
  other document is always its extracted text. `model_results[].pdf_inputs` says
  which form each juror got. See §8, "PDFs are routed per attachment and per juror".
- **Code mode** (a `codeReview` field: a claim against a stake listing) is a
  separate path (`ai-node/src/lib/code-review/`): the field is validated with
  `@verdikta/common`'s `validateCodeReviewRequest` and the panel with
  `validateClassEnvelope`; one hash-fenced claim prompt for every juror; every
  juror required; jurors until `deadlineMs` − 45 s (at most 480 s), then the
  justifier with at least 45 s and whatever the deadline leaves (until
  `deadlineMs`, never past it; `codeReview.justifierMs` says how long it ran),
  each cancelled with an `AbortController` whose signal
  reaches the provider's HTTP request; web access off, effort high, the
  envelope's output tokens. Node's fetch alone gives up after 300 s without
  response headers, so each juror call gets an undici dispatcher of its own
  with limits above its window (`ai-node/src/lib/llm/juror-transport.ts`;
  `undici` pinned to Node 20's major, 6): a new juror path needs it too, and
  `juror-transport-limit.test.ts` proves each one. A juror timeout is 503 `CODE_REVIEW_JUROR_TIMEOUT`
  (`retryable: true`); a justifier timeout comes only at the deadline, so the EA
  has no time to retry it; a provider error the 400 shape. Contract:
  `ai-node/API_RESPONSE_SPECIFICATION.md`, "Code mode". The deterministic mock
  provider (`VERDIKTA_TEST_MOCK_PROVIDER=1`) is test-only and refused in
  production builds.

### Provider naming
Payloads use display names (`OpenAI`, `Anthropic`, `xAI`, `Hyperbolic`,
`Open-source`/`Ollama`, `openrouter`). `ai-node/src/lib/llm/llm-factory.ts` maps
these (case-insensitively, plus ClassID aliases like `Hyperbolic API`) to
providers. `ai-node/src/config/models.ts` lists known models per provider.

### AI Gateway (native vs OpenRouter)
Provider classes route to a native API key when present, else fall back to
OpenRouter. Overrides: `AI_GATEWAY=native|openrouter` and per-class
`<PROVIDER>_CLASS_PROVIDER`. Ollama is always local. See `ai-node/README.md`
("AI Gateway") and `ai-node/DESIGN-OPENROUTER-GATEWAY.md`.
**A code-class operator needs an OpenRouter key that serves Gemini, or the arbiter
abstains on every claim**: the Q63 panels (owner, 2026-11-09; with `@verdikta/common`
1.9.0-attest.4) are `google/gemini-4-argon` + `gpt-6-luna` and `claude-opus-5-5` +
`google/gemini-4-argon`, and the AI Node has no Google class. Luna and Opus take either
route with the same effort, output limit and no sampling parameter
(`q63-juror-routes.test.ts`; GPT-6 ids are GPT-5's family, `openai-model-family.ts`).
The doctor's `ai.code_jurors` reads the installed common's panels and the AI Node's env
files as Next does, and decides each route as `provider-config.ts` does
(`code-review-check.js jurors`, held to both by `code-jurors-doctor.test.ts`), with no model call.

---

## 5. AI Node API surface (actual)
- `POST /api/rank-and-justify` — core deliberation.
- `POST /api/generate` — single-model generation; `GET /api/generate` — list providers/models.
- `GET /api/health` — health check.
- `GET /api/test-hyperbolic` — Hyperbolic connectivity probe.

There is **no** `/api/arbitrate` or `/api/models` endpoint (older docs mention them).

---

## 6. Dev & ops workflows

### Local dev
Before starting services, run `node installer/util/configure-service-auth.cjs configure .`
from the repository root. It writes separate private credentials for Chainlink → EA
and EA → AI, preserving existing valid keys. Protected APIs require
`Authorization: Bearer <service-token>`, including in development. See
`docs/development/service-authentication.md` for migration and tests.

```bash
cd ai-node && npm install && npm run dev      # http://localhost:3000
cd external-adapter && npm install && npm start   # http://localhost:8080  (needs AI_NODE_URL, OPERATOR_ADDR, IPFS_PINNING_KEY)
```
The **testing-tool** exercises the AI Node directly without any chain/EA:
```bash
cd testing-tool && npm install && npm start -- init && npm start -- test
```
It reads scenarios from `testing-tool/scenarios/scenarios.csv` and juries from
`testing-tool/config/juries/*.json`, calling `/api/rank-and-justify`. This is the
closest existing thing to an automated functional test of the AI layer. Its `claim`
type (`npm start -- test --type claim --jury real`, README "Claim scenarios") sends a
stake claim with the External Adapter's own request builder.

### Tests
```bash
cd ai-node && npm test
cd external-adapter && npm test     # see external-adapter/TESTING.md (unit vs integration; integration hits IPFS/AI)
cd arbiter-operator && npm test     # explicit local Hardhat network; Python 3.11+ for job parsing
forge build && forge test            # at the root: ArbiterOperator's Foundry layout and suite; see arbiter-operator/README.md, "Foundry"
cd e2e && node src/index.js l2 --mock --boot-adapter --suite claim   # the claim pipeline, local; see e2e/README.md
cd code-runner && npm run calibration -- --subset adversarial && npm run conformance   # the runner against its corpus and canary; see code-runner/README.md
for t in installer/tests/*.test.sh; do bash "$t" || exit 1; done
```

### Release gate: testnet canaries before mainnet
Backend changes go to the **class-5555** arbiters on the testnet VPS first
(`upgrade-arbiter.sh --unattended`), then `e2e` L4 runs a real Base Sepolia
request against 5555 and asserts every revealing arbiter's self-reported
version (`--class-id 5555 --expect-common <ver> --expect-release <sha>`, or the
`e2e.yml` dispatch inputs), and only then mainnet arbiters are upgraded. See
`docs/release-runbook.md` §3b. L4's claim scenarios (`claim-l4-*`, `e2e/README.md`)
run on class 5555 and nothing else: nothing on an arbiter stops a claim on another
class, so L4 refuses it, with no `--class-id` too, before anything is sent. L4 speaks v1 and v2
(`config.l4.protocol`, `v2` on this branch): on v2 the request only escrows, so L4 sends
`drawJury`, `closeCommits` and `promote` for its own rounds, and an aggregator that does not answer
the protocol named is refused (`e2e/README.md`, "The two protocols"). The nightly
holds none of them and stays on class 128. A change to what the providers are sent
has manual scenarios of its own for that step, each named when it applies:
`bounty-171-replay` (images), `link-canary` (web tools), `pdf-canary` (a PDF whose
answer is only a picture; every juror must report it `native`). A change to the quorum
rule, or to what a failed juror costs, has `incomplete-jury`: a request one of whose two
jurors is a model its provider has retired, which nobody may commit to, then a control
the same arbiters must answer on the release the run names.

### Install / upgrade a full node (operator machine)
```bash
./installer/bin/install.sh            # 9-phase install; installs to ~/verdikta-arbiter-node by default
./installer/bin/upgrade-arbiter.sh    # in-place upgrade: backs up, copies new code, rebuilds, regenerates job specs
```
Install phases: prereqs → env setup → AI Node → EA → Docker/Postgres → Chainlink
→ deploy contracts → configure jobs/bridges → register oracle. Config lands in
`installer/.env`, `installer/.contracts`, `installer/.api_keys`.

**Operators run the AI Node as a production build**, not `next dev` (which
stays the local dev loop). Install and upgrade run `ai-node/build.sh`
(`next build`) once; `ai-node/start.sh` serves `.next` with `next start` on
:3000 and runs `build.sh --if-needed` first, which rebuilds only when the
fingerprint of sources, dependencies and Node version changed (a ClassID
`models.ts` sync or `@verdikta/common` update needs a rebuild; `.env.local`
does not — it is read at runtime). A failed build falls back to `next dev`;
`ai-node/.run-mode` records `production` / `dev` / `dev-fallback`, shown by
`arbiter-status.sh` and the doctor's `svc.ai_node_mode`. Operator notes:
`installer/docs/maintenance/upgrading.md`, "AI Node production build".

### The code-review sandbox (optional)
`installer/util/code-review-sandbox.sh enable`, offered by `install.sh` and by
`upgrade-arbiter.sh` (`VA_*_CODE_REVIEW_SANDBOX`, unattended default `n`): gVisor by SHA-512, a
second `dockerd` and containerd of the runner's own on a fixed-size loop-mounted ext4 image (40 GB),
warm images, the conformance self-test against `@verdikta/common`'s hash. **The runner holds itself to the
pass** (`CODE_RUNNER_CONFORMANCE_FILE`, `code-runner/src/conformance.js`): no pass for its version, gVisor,
common, the published hash and a hash of its own `src/` and lockfile, and `/health` is 503 and claims abstain,
however an upgrade ended. No installer step turns claims off, and text requests never call the runner. **It never restarts,
reloads or configures the arbiter's Docker and installs no package** (apt can restart Docker): a new
gVisor reaches a running daemon by `systemctl reload verdikta-code-runner-docker`. A first enable
that fails removes what it made; a failed refresh keeps it. The runner's
daemon has its own empty bridge `vcr0` and no iptables, so nothing there can publish a port: the
self-test's registry uses the host network. **Never give a second dockerd `"bridge": "none"`: it deletes
the host's `docker0` when it starts** (measured on Docker 29; `removeDefaultBridgeInterface`). A loop
device turns a discard, and a write of zeroes, into a hole in its file, so `mkfs.ext4` gets `-E nodiscard` (it
otherwise left 40 GB `fallocate`d at 3 GB, measured) and `lazy_itable_init=0,lazy_journal_init=0` (left lazy, ext4
zeroes its inode tables after the first mount: 1,280 MiB of holes in a 40 GB image), and the disk unit sets the
device's `discard_max_bytes` to 0. **That setting stops a trim from kernel 5.19 on only.** Before it (Ubuntu 22.04's
5.15, 20.04's 5.4) the block layer asks a queue flag, not the limit, so the unit's check reads 0 and a trim of the
mount still punches the image's free space out: on the first 5.15 server a fully allocated image was at 3 GB half
an hour after a repair (2026-12-29; from the kernel's source and that server's two figures, not reproduced: neither
CI's runners nor Docker Desktop have such a kernel). Nothing of ours trims; whatever trims every mounted
filesystem does. So the allocation is a reserve made at every start of the unit, and the doctor's `sandbox.disk`
judges what matters when it is short: whether the filesystem beside the image has room for the missing bytes with
10 GB to spare (PASS, saying so), and WARN only when it has not. Do not make a hole in the image a warning again:
a node then warns about its own fresh install and after every trim, with a repair that does not hold. `register-oracle*.sh` refuse a code class, or 5555 with code review
on, without a pass, and one job on both code classes. `code-runner/start.sh` refuses any Docker
endpoint but its own socket. The token, the pass and the lock are in `<install>/code-runner-state/`, outside
what an upgrade replaces. Operator notes: `installer/docs/maintenance/code-review-sandbox.md`.

**A host can pass `enable` and still be too slow for claims.** The self-test measures against the class's 360 s cap; a
listing may ask for the 180 s floor. The first v2 canary host passed and then timed out on every claim of a floor
listing (2026-12-22): cores and memory to spare, slow at waking a process on another vCPU.
`installer/util/host-check.sh` (stand-alone, also `<install>/host-check.sh`; `--json`) is the check to run before an
install: the host's facts, the guide's quick check and that hand-over, five times each, and one verdict, PASS /
UNPROVEN / FAIL, whose two bars are the two hosts that were measured. Memory is 9,472 MiB available with the arbiter
running (two 4,096 MiB sandboxes for a fix-patch claim and the runner's 1,280 MiB reserve): 16 GB, not the 8 GB the
guide used to say. The self-test now says how long the canary's claim run took (`conformance/run.js` keeps it,
`code-review-check.js timings` judges it against half the floor and says `SLOW`); it fails nothing.
**Only Ubuntu is proven.** On Debian `install_docker` (`installer/bin/setup-environment.sh`) adds Docker's UBUNTU
package repository with Debian's suite name and the index update fails (reproduced on Debian 13, 2026-12-28; not
fixed, because nothing else of the install was ever run on Debian): the host check says FAIL for Debian without Docker
and UNPROVEN with it. **A minimal server image has no `bzip2`**, which `code-review-sandbox.sh` needs and does not
install (it installs no package: apt can restart Docker). `install_docker` adds it with Docker's prerequisites, the
one place a fresh host gets packages; the host check names any tool of the sandbox's list that is missing
(`SANDBOX_TOOLS`, held to the sandbox script's own list by the test) and unpacks gVisor with python3 where there is
no `bzip2`, so it runs on such an image and installs nothing.

**What a class is and needs is data: `installer/util/class-listing.json`.** A tool that installs and registers arbiters (a
Verdikta agent is one) must know, before anything is installed, which provider keys a class needs, whether the node must
have the sandbox, which classes may not share a job and which are reserved. A table of class numbers inside such a tool
was already missing class 132. `installer/util/class-listing.js` builds the listing from the pinned `@verdikta/common`
(the class map for text classes; `CODE_CLASSES` and every juror of the code panels for code classes) and from
`installer/config/class-policy.json` for what common does not say (the canary class, the default class);
`code-runner/test/unit/classListing.test.js` holds the shipped file to both, and `installer/tests/class-listing.test.sh`
holds it to the pin with no dependency installed, so after a common bump run
`node installer/util/class-listing.js write`. It decides nothing: `register-oracle.sh` and `code-review-check.js gate`
still judge the sandbox. **Nothing in the installer checks the keys a class needs or that a class is reserved**: a tool
that reads the listing is the only place those two are held, so a release line without the file leaves them unchecked
(the agents then read another line's listing and say so). Every text field is one line of bounded length (`NAME_MAX`,
`WORDS_MAX`), because a tool puts them into a plan an owner approves. When a class gets a new kind of need, add a field
there, not a number in a tool.

### Runtime management (post-install, in the install dir)
`start-arbiter.sh`, `stop-arbiter.sh`, `arbiter-status.sh`, `arbiter-doctor.sh`
(health check + `--fix`; reports pending health calls), `register-oracle.sh` (v2 `registerArbiter`, with
the stake and hash chains) / `unregister-oracle.sh` (`requestExit`, rerun after unbonding for
`completeExit`), `apply-health-jobs.sh` (one Chainlink health job per registered job),
`fund-chainlink-keys.sh`, `update-pinata-key.sh`, `update-justifier-model.sh`,
`chainlink-health-watchdog.sh` (cron alerting: components not running /
0-live-RPC / failing health checks / a provider refusing the API key;
`--self-heal` starts what is down through `start-arbiter.sh`), `rotate-logs.sh` (app-log rotation),
`arbiter-boot-service.sh` (start at boot, below), `arbiter-firewall.sh` and
`apply-chainlink-loopback.sh` (port exposure, below),
`regenerate-chainlink-config.sh` / `apply-chainlink-finality-tolerance.sh` (Chainlink config from the template, §8),
`job-template.cjs` (`node job-template.cjs check|apply`: this release's job template on the live
jobs, under their own ids, §8), `justifier-check.sh` (asks the configured justifier one question, §8)
and `justifier-models.py` / `.json` (the justifier models this release offers).

**The doctor's log text goes through `redact_log`.** Chainlink logs to stderr,
with its RPC URLs whole and the provider keys in their paths; the doctor once
read it as `2>&1 > file`, which pasted it into its own output, and the 2026-11-07
canary upgrade printed RPC keys into its log that way (#126). Everything the
doctor prints, saves or bundles from a log, a config file or the TXM tables now
passes `redact_log` (`arbiter-doctor.sh`; `remote-doctor.sh` holds a byte-identical
copy): URLs keep scheme and host only, key/token/Bearer values and JWTs go. Route
any new excerpt through it. Its post-upgrade run shows the upgrade's own code-runner
maintenance lock as INFO (`CODE_REVIEW_LOCK_PARENT`), any other lock as FAIL.

**A provider that refuses the node's key raises a watchdog alert: the doctor's
`ai.provider_auth`, on a record a submitter cannot write.** The doctor reads
`PROVIDER_AUTH_FAILED` and the success lines from the AI Node's log, which has no
times and prints prompts and model replies as they come: evidence that holds the
line would make it FAIL, and the same in a check that pages would page every
arbiter that judged the submission. So `logProviderAuthFailure` (the route) also
records the refusal, and the two places the doctor finds an answer record the
first answer after one, in `ai-node/logs/provider-auth.log`
(`ai-node/src/lib/llm/provider-auth.ts`): an ISO time, then
`PROVIDER_AUTH_FAILED: provider=... model=... role=... http_status=...` or
`PROVIDER_AUTH_OK: provider=...`, names without spaces, nothing else in the
file. `ai-node/start.sh` removes it: a restart is a new record, as it is a new
log for the doctor. The watchdog's check 4: a provider whose last event is a
refusal younger than `WATCHDOG_AUTH_WINDOW_MINUTES` (default 60, the doctor's
"last 5000 log lines" in minutes), subject
`model provider REFUSED the API key: <providers>`, no self-heal; its text holds
no count or time, because the alert cooldown compares the problem text. A
refusal is what the route types as authentication or authorization (a `status`
of 401 / 403), **and** what that typing cannot see: the providers reached
through fetch (xAI, Hyperbolic, OpenRouter, which is every class's fallback)
put the status in the message only, and xAI answers a bad key with a 400
(`isCredentialRefusal`). Before that, a revoked OpenRouter key
("User not found", typed `model_not_found`) logged no line at all. Text mode
only: in code mode a failed juror ends the request. `provider-auth.test.ts`
runs the real watchdog on a file the module wrote.

**Boot behaviour.** A node comes back on its own after a host reboot (the
2026-10-18 provider reboots left every arbiter down for hours): `setup-docker.sh`
and `setup-chainlink.sh` create `cl-postgres` and `chainlink` with
`--restart unless-stopped`, and `arbiter-boot-service.sh enable` (run by
`install.sh` and offered by `upgrade-arbiter.sh`, answer `VA_INSTALL_BOOT_SERVICE`)
installs the systemd unit `verdikta-arbiter.service`, a oneshot unit that runs
the install's `start-arbiter.sh` after `docker.service` and
`network-online.target`. It has no `Restart=`: `stop-arbiter.sh` stops the node
and leaves `.arbiter-stopped`, which the watchdog reports as "STOPPED by
operator" and never self-heals; `start-arbiter.sh` (by hand or at boot) clears
it. Disable with `arbiter-boot-service.sh disable` (also puts the containers
back to `--restart no`, so a disabled node is fully down after a reboot rather
than half up). `arbiter-status.sh` and the doctor's `svc.boot_start` show the
state. Unit text: `arbiter-boot-service.sh print-unit`.

**Port exposure.** A 2026-10-21 port review found 5432 (Chainlink Postgres), 6688
(Chainlink UI/API), 3000 (AI Node) and 8080 (External Adapter) reachable from the
internet on the hosts it checked; before service authentication, the last two had no authentication in front of
the operator's LLM keys. Fresh installs publish no database port (`secrets.toml`
says `cl-postgres:5432`, reached over `verdikta-network`), publish 6688 on
`127.0.0.1`, write `<install-dir>/.ai-node-loopback` (`ai-node/start.sh` then
passes `-H 127.0.0.1` to Next) and offer `arbiter-firewall.sh enable`. Existing
installs get the same through `upgrade-arbiter.sh`: `arbiter-firewall.sh
enable|disable|status` inserts iptables DROP rules on the default-route
interface only (DOCKER-USER `--ctorigdstport 5432|6688 --ctdir ORIGINAL`, INPUT
3000/8080, ip6tables INPUT; tagged `verdikta-arbiter-ports`, persisted by a
systemd oneshot of plain iptables lines), so container-to-host and loopback
traffic is untouched. `enable` refuses if the Chainlink bridge URL names an
address that is not this host's (the call would leave through the public NIC and
the 8080 drop would cut it off; `check-bridge --probe` re-checks it after the
upgrade restarts the arbiter), keeps the NICs of an installed unit on re-run, and
exits 1 when Docker publishes a port but there is no DOCKER-USER chain to hold
the rule. Both prompts are opt-in when unattended
(`VA_UPGRADE_HARDEN_PORTS`, `VA_UPGRADE_BIND_CHAINLINK_LOCAL`, default `n`);
`apply-chainlink-loopback.sh` recreates only the `chainlink` container, only
while it is RUNNING (the upgrade asks after its restart), creating the
replacement first and restoring the old container on failure. **Never recreate
`cl-postgres`** (anonymous data volume) and **never publish 5432 on 127.0.0.1
while `secrets.toml` says `host.docker.internal`** (that is the docker0
gateway). The adapter stays on all interfaces (the bridge URL is the host's own
address); the firewall is its control. Doctor: `svc.public_ports`.

---

## 7. Key env vars

**External Adapter** (`external-adapter/.env`): `PORT`, `AI_NODE_URL`
(code default `http://localhost:3000`; installs write `http://127.0.0.1:3000`),
`AI_TIMEOUT`, `OPERATOR_ADDR` (**required**),
`IPFS_PINNING_KEY` (Pinata **JWT**, **required** for reveals), `IPFS_GATEWAY`
(optional comma-separated list of operator-preferred gateways, tried before the
library's built-in ones), `IPFS_GATEWAY_TOKEN` (optional Pinata dedicated-gateway
key, sent only to those gateways), `IPFS_PINNING_SERVICE`, `LOG_LEVEL`,
`SERVER_TIMEOUT` (default 840000; code mode is refused below its deadline + 60 s),
`CODE_REVIEW_DEADLINE_MS` (default 780000, from receipt), `CODE_REVIEW_MAX_DEADLINE_MS`
(the most one asynchronous commit may work when its round's deadline, which the v2 aggregator
sends with the request, allows more; default 7140000, the longest round less the commit reserve), `HOST`
(optional listen address; unset or a wildcard — `0.0.0.0`, `::`, which the
installer has always written — = the default dual-stack listener, which Chainlink
needs, see Port exposure).

**Service authentication**: `EA_API_TOKEN` in EA `.env` authenticates Chainlink
bridge tasks; `AI_NODE_API_TOKEN` must match in EA `.env` and AI `.env.local`.
They must be distinct, randomly generated tokens. The installer configures them
and adds the EA credential to private rendered jobs. AI `start.sh` honors `AI_NODE_HOST` and the installer's `.ai-node-loopback` marker;
without either it uses Next.js's default bind. EA honors specific `HOST` addresses
and keeps dual-stack listening for unset/wildcard hosts for Docker reachability. Restrict port 8080 to Chainlink's
private network. Health/version monitoring remains unauthenticated and read-only.

**AI Node** (`ai-node/.env.local`): provider keys (`OPENAI_API_KEY`,
`ANTHROPIC_API_KEY`, `XAI_API_KEY`, `HYPERBOLIC_API_KEY`, `OPENROUTER_API_KEY`),
`JUSTIFIER_MODEL` (`provider:model`), `MODEL_TIMEOUT_MS`, `REQUEST_TIMEOUT_MS`,
`JUSTIFICATION_TIMEOUT_MS`, `MIN_SUCCESSFUL_MODELS_PERCENT`, `AI_GATEWAY`, `LOG_LEVEL`,
`DROP_UNPROCESSABLE_IMAGES` (default on: an undecodable image is omitted with a
prompt note instead of failing the request), `AI_WEB_ACCESS` (`auto` default: OpenAI
and Claude jurors get the providers' web tools when the request contains a URL;
`always`; `off`) and `AI_WEB_MAX_USES` (tool calls per juror request, default 5).
Under `auto` only the REQUESTER's text counts (review 2026-12-09, M4): the request's
own text outside every hash-fenced block, and blocks of kind `REQUESTER FILE`. A URL
in submitted work, an addendum, a juror reply or an unfenced attachment turns nothing
on, and the note tells jurors to open the requester's links only (`requesterText`,
`requestHasUrl` in `web-access.ts`). Text extracted from a document (PDF, Word) is
fenced `FILE` with no source, so a link that exists only inside a requester's PDF
does not turn the tools on; that needs the attachment's source threaded into
`attachment-processor.ts`.
Without web tools a model cannot open a link: it only sees the text it is sent.
The note the node puts before the prompt (`WEB_ACCESS_NOTE`, `web-access.ts`) says that a
link the tools could not open is a fact about the tools, not evidence about the link, and
leaves what an unread source means for the verdict to the request.
What each juror's tools did (pages opened, searches, fetch errors with the
provider's code) is in `model_results[].web_retrieval` and the `WEB_RETRIEVAL` log
line; OpenAI does not report a page it could not read (see
`ai-node/API_RESPONSE_SPECIFICATION.md`). Telemetry only, no score uses it yet;
the opt-in rule that would is a proposal in `docs/design/web-access-required.md`.

Ollama runs locally and is unaffected by gateway settings.

**A provider that refuses the operator's key does not stop the node.** The juror fails
and, since 2026-12-31, the request is answered by the rest of the panel (§4, "The
arbiter answers with the jurors that are available"); it is a 400 only when no juror is
left, or on a node set to `MIN_SUCCESSFUL_MODELS_PERCENT=1`. Requests for other
providers are answered as before. Until 2026-11 the request succeeded with the rest of the panel, and
a two-model jury became one model's verdict: one arbiter answered bounty 398 that way
(OpenAI 401, 2026-11-20). The AI Node writes one fixed line per refusal,
`PROVIDER_AUTH_FAILED: provider=… model=… role=juror|justifier http_status=…`, with none
of the provider's text (it can quote the key), and the doctor's `ai.provider_auth` reads
it: FAIL until that provider answers again. No model is called. The watchdog alerts on
the same condition, from a record of its own (§6, "A provider that refuses the node's
key raises a watchdog alert").

---

## 8. Conventions & gotchas

- **Shared logic lives in `@verdikta/common`** (IPFS, archive, manifest parse,
  validation, logging). Don't reimplement it locally; both EA and AI Node pin
  the **same version** and the installer verifies this.
- **Evidence must pass the EA filesystem boundary before common reads it.**
  `external-adapter/src/utils/evidenceBoundary.js` gates extraction, bare CIDs,
  and every manifest file reference: `@verdikta/common` (1.9.0-attest.6) refuses a
  manifest that supplies `path` but does not confine `filename`, and the adapter
  read whatever it named. Keep schema/parsing in common, but never call those
  readers on an archive that has bypassed the boundary. AI payload reads also
  require the explicit extraction roots for this request (including each bCID
  root). Unsafe primary archives error without committing; unsafe bCIDs follow the
  existing deterministic malformed-submission policy (check
  `unsafe-evidence-reference`). The claim path has its own confinement
  (`codeReview/archiveMembers.js`). Regression tests: `evidenceBoundary.test.js`
  and `evaluateHandler.evidenceBoundary.test.js`.
- **The adapter extracts evidence archives itself, and sizes files before reading them**
  (review 2026-12-09, H2/M7/M8). `extractEvidenceArchive` writes the entries of the
  directory object it inspected (`planExtraction` → `_extraction.write`); it does not
  call common's `extractArchive`, which parsed the ZIP a second time with another
  unzipper version. `manifest.json` and the primary file are sized (512 KiB) before
  any read or parse, `references`/`outcomes` and the combined prompt are bounded
  (`utils/workBudget.js`; the table is in `external-adapter/doc/MANIFEST_SPECIFICATION.md`,
  "Size limits"). The defaults are the values of `@verdikta/common` 1.10.0-beacon.2's
  `limits.js`: keep the two equal, and treat a change as a consensus change. Every
  failure that is a property of the archive's bytes (entry count, name or path
  length, file/directory collision, an entry that does not inflate, a file
  reference naming a directory) is a `WorkBudgetError` or an
  `UnsafeEvidenceError({ deterministic: true })`: a verdict for a bCID, a refusal
  for the requester's package, never a retry. Tests: `evidenceLimits.test.js`.
- **The pinning service's answer is a CID or the upload failed** (`pinnedCid` in
  `evaluateHandler.js`): it goes on chain as `<cid>:<salt>`. Handler tests use real
  CIDs (`__tests__/helpers/cid.cjs`) for the justification.
- **`GET /version` gives its detail to this host only** (`isLocalPeer` in `app.js`,
  by socket address): another caller gets `{ service, status }`. The Chainlink
  container's bridge probe needs no more.
- **ClassID**: a curated model-pool identifier (default 128). Model pool data
  ships via `@verdikta/common`; the installer integrates it into the AI Node
  (`npm run integrate-classid`, `src/scripts/display-classids.js`).
- **Anthropic sampling parameters are per model.** Claude Opus 4.7+ and every
  Claude 5 model reject `temperature`/`top_p`/`top_k` with HTTP 400
  ("`temperature` is deprecated for this model"); Claude ≤ 4.6 still accepts
  `temperature` (never together with `top_p`). `ai-node/src/lib/llm/anthropic-request-params.ts`
  derives the rule from the model version — unrecognised IDs get no sampling
  parameters, because omitting can never 400 — and the provider retries once
  without them if the API rejects one anyway. The pinned `@langchain/anthropic`
  always sends `thinking: {type: "disabled"}` (accepted by Sonnet 5 / Opus 5,
  rejected with a 400 by Sonnet 5.5 / Opus 5.5; code mode replaces it with
  adaptive thinking and `output_config.effort` through `invocationKwargs`,
  `anthropicControlParams`) and gives models outside its table only 2048 output
  tokens, so modern models get `maxTokens` set explicitly. Do not re-add a
  blanket `temperature`.
- **Above 21,333 max tokens the Anthropic SDK needs a client timeout.** The SDK nested
  under `@langchain/anthropic` (0.71.2; the top-level 0.27.3 has no such check) refuses a
  non-streaming request above that, with no request sent, unless the client has a timeout
  of its own, and LangChain then retries the refusal for one to two minutes. Code mode's
  jurors pass `deadlineAt`, and `anthropicClientOptions` sets the timeout to the time left;
  text mode and the justifier keep the SDK's default. `anthropic-sdk-limit.test.ts` runs the
  real client against a local stub, so bump the SDK with that test in view.
- **`redactProviderText` runs in the route, on text a provider controls, so it is
  linear in the text's length.** Its first layer is the doctor's `redact_log`
  (§6), and `redactProviderText.test.ts` runs the shell function and the
  TypeScript one on the same lines, 4,000 of them generated: change the two
  together. Two of the seven sed expressions are not ported as regular
  expressions, because an engine that backtracks runs them in quadratic time on
  one long token (the scheme before `://user@`, and the JWT): a first, direct
  port took minutes on a megabyte of base64, which a provider that echoes a
  request with its images can send. A new rule gets a case in the test's
  "megabytes take no time".
- **Images are fitted to provider limits before the jury sees them.**
  `ai-node/src/lib/attachments/normalizeImages.ts` (sharp, pinned exactly) runs
  once per request: images within every limit (8000 px/side, 30,000 OpenAI
  32-px patches, 5 MB base64; 2000 px/side when > 20 images and Claude is in
  the jury) pass through byte-for-byte; over-limit tall/wide images are split
  into labelled, overlapping tiles; others are downscaled; undecodable ones are
  omitted with a prompt note. The whole request is then held to the jury's
  request-wide limits (Claude: 100 images incl. PDFs, 20 MB — Bedrock's figure,
  since the gateway is operator config; OpenAI: 1,500, 512 MB): fewer tiles
  first, then JPEG / downscaling of the already-changed images, untouched images
  only when that is not enough, omitting the last images as a last resort — all
  decided from the request alone. A single oversized screenshot used to fail every
  model and time the request out across the network (bounty 171). Keep the
  limits in its `IMAGE_LIMITS` object, with their doc sources.
- **A juror is told about every attachment it does not see as it was delivered.**
  A document the extractor cannot read is not sent to the models, a PDF is sent as
  its text layer only to a juror that does not read PDFs, and long text is cut; each
  gets a line in the prompt's "Notes on the attachments" beside the image notes
  (`documentNotes`, `ai-node/src/utils/attachment-processor.ts`), naming the file and
  stating what the arbiter did, never what to conclude. The document lines are each
  juror's own: a juror that is sent the PDF itself gets none about it. Before that a dropped PDF was only a
  server-side warning, and both jurors of bounty 398's second submission failed a
  mandatory criterion on a file "not included in the actual submission". When you add
  a way for an attachment to be dropped, shortened or converted, add its line.
- **`pdf-parse` is imported by its library file, and given a `Uint8Array`.** The
  package's `index.js` runs a self-test when `module.parent` is unset, which is always
  the case inside the Next bundle, and throws `ENOENT ... test/data/05-versions-space.pdf`:
  every PDF then fell through to textract, which needs poppler's `pdftotext`, which no
  installer step provides, so a host without it read no PDF at all. And the pdf.js it
  bundles (1.10.100) clones a Node `Buffer` back into the shared 8 KB pool and reads
  the pool from offset 0: any PDF under 4 KB was "bad XRef entry".
  `format-handlers/pdf-handler.ts` has both; `pdfHandler.test.ts` holds them, and a
  change there is checked in a `next build` + `next start` on a `PATH` without
  `pdftotext`, not in jest alone (jest gives a test its own copy of `process.env`,
  so emptying `PATH` there hides nothing from a child process).
- **PDFs are routed per attachment and per juror; only a PDF is ever sent as a
  file.** Until 2026-11 four hardcoded model lists (two in the route, one in the
  attachment processor that looked at the first model only, one in the Anthropic
  provider) decided one path for the whole request. They stopped at GPT-4.1 and
  Claude 4.x and compared `'OpenAI'` / `'Anthropic'` exactly while manifests send
  lower case, so every current jury got extracted text: on bounty 398 nobody
  could look at 16 recording frames inside a 19-page PDF. They had been left
  narrow on purpose, because the "native" path sent every non-image attachment
  as a raw base64 document and broke Word files
  (`docs/ATTACHMENT_PROCESSING_ISSUE.md`). Now
  `ai-node/src/lib/llm/pdf-support.ts` (`nativePdfSupport`) is the one answer to
  "does this provider and model take a PDF here", read from the model's version
  like the sampling rule (Claude 3.5+, GPT-5+ and GPT-4o; an id it cannot read
  gets text), any case of the provider name, and false for a class the gateway
  routes to OpenRouter, whose request has no PDF block here. It means "this node
  sends it", not "the model could read it": GPT-4.1 and the o-series read PDFs
  on OpenAI's API, but the file request `openai-provider.ts` builds
  (`completeWithNativeClient`) sends them `max_tokens` and a `reasoning` object,
  so they get text until that request is rebuilt for them. Do not add a list.
  `pdfRouting.ts` gives each
  juror its attachments: a PDF as a file where the juror reads PDFs and the
  request stays inside `PDF_LIMITS` (100 pages for both providers, counted with
  the images for Claude; Claude's 20 MB request, OpenAI's 32 MB of files; doc
  sources beside the constants, and the OpenAI figures were not re-read when
  written, see the note there), otherwise the extracted text and that juror's
  own `documentNotes` line: the document notes are per juror now, because one
  juror sees the pages and another only the text. Images are fitted first and
  count each PDF in full, so a PDF takes what is left. A PDF with no text layer
  still goes to the jurors that read PDFs. If a provider answers 400 / 413 / 422
  to a request with a PDF file, that juror is asked once more with the text
  (`PDF_FALLBACK`). No provider drops an attachment silently any more: what a
  request cannot carry is named in the prompt (`provider-attachments.ts`), a
  model that is sent no attachments is told what was delivered, and a juror
  whose request carries images only (Ollama, `sendsTextAttachments`) is told
  that and not that a PDF's text "is shown". A PDF sent as a file carries its
  extracted text beside it (`extractedText`, never sent). Since the 2026-12-09
  review a link inside a PDF no longer turns the web tools on under
  `AI_WEB_ACCESS=auto` (see `AI_WEB_ACCESS` above). The page count
  (`pdfInfo.ts`) opens a submitter's PDF with pdf.js in the server's own
  process, as the text extraction does; it is skipped when no juror reads PDFs
  and for a file over 32 MB. Unlike the image decisions, the routing depends on
  the operator's gateway, so two operators can send the same model different
  things. Request shapes are held by
  `rank-and-justify.pdf.test.ts`, which runs the real client libraries against a
  local stub; that the real APIs accept them is the `pdf-canary` scenario
  (`e2e/README.md`), which is what to run on class 5555 after touching any of this.
- **Native PDFs cost a Claude juror its LangChain request.** A Claude call with a
  PDF goes through the direct client (`generateResponseWithNativePDFSupport`),
  like the web-tools request: `max_tokens` 8192 (it said 1000 until 2026-11,
  which cut justifications short), no `thinking` field, so Claude 5 runs its
  default adaptive thinking where the LangChain request sends
  `thinking: disabled`. Each page adds 1,500 to 3,000 text tokens and up to
  1,568 image tokens (Anthropic's figures). `MODEL_TIMEOUT_MS` is still 120 s,
  and on bounty 398 Claude took 82 to 117 s before any of this: watch
  `model_timeout` warnings on requests with long PDFs before changing anything.
- **IPFS gateway order lives in `@verdikta/common`**, not here. The EA only
  forwards `IPFS_GATEWAY` / `IPFS_GATEWAY_TOKEN` (`external-adapter/src/utils/ipfsGatewayConfig.js`)
  as operator-preferred gateways; releases ≤ 1.6.x ignore them and use a
  hard-coded order (ipfs.io, the retired cloudflare-ipfs.com, Pinata, dweb.link)
  in which only Pinata serves content today. Fix gateway problems in the library.
- **A `GET` route handler needs `export const dynamic = 'force-dynamic'`.**
  `next build` prerenders a GET handler that never reads its request: before
  this was added, `/api/health` (timestamp, gateway routing the doctor reads)
  was frozen at build time and `/api/test-hyperbolic` ran live calls during the
  build. Check the route table `next build` prints: API routes must show `ƒ`.
- **IPFS fetches are shared per process.** A dispatcher request selects several
  of one operator's jobs within milliseconds; `external-adapter/src/services/cidFetchCache.js`
  wraps the library client so one download serves every job asking for that CID
  and the bytes are kept for a short TTL (bounded; malformed archives evicted).
  Fetch-time log lines carry the job's run tag via AsyncLocalStorage.
- **Two networks**: `base_sepolia` (testnet) and `base_mainnet`. Network-specific
  wrapped-VDKA and RPC config live in `installer/.env`. See `docs/deployments.md`.
- **Checked-in Chainlink config is applied to every node by default.**
  `upgrade-arbiter.sh` runs `installer/util/regenerate-chainlink-config.sh`
  (`VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG`, default `y`, unattended too): the
  template filled with the node's own RPC entries, ChainID and gas caps, plus
  any setting the template does not mention (kept; the `RETIRED` list in the
  script names any the template dropped on purpose, none today), validated by
  Chainlink's `node validate` before it is written. Until 2026-11 the default
  was `n`, and a host whose config dated from May missed the July 2026 finality
  fix (`NoNewFinalizedHeadsThreshold='0s'`, `EnforceRepeatableRead=false`) and
  stayed at 0 live RPC nodes after upgrading to e6afc6e (2026-11-09).
  `apply-chainlink-finality-tolerance.sh` adds just those two when the
  regeneration is declined. A Verdikta agent shows the owner `--check`'s list
  before it upgrades, and answers with their decision. When you add a template
  setting, check that `--check` on an old config lists it; when you remove one
  that installs wrote, add it to `RETIRED`. Doctor: `cfg.chainlink_template`,
  `cfg.chainlink_finality`.
- **An install has its own copy of the template, and the installed tools read that
  copy.** `<install>/chainlink-node/config_template.toml` is the first place the
  installed `regenerate-chainlink-config.sh` looks, so also the doctor's
  `cfg.chainlink_template` (it runs that script, and its hint is that script's
  `--apply`), and the installed `update-rpc-endpoints.sh` writes `config.toml`
  from it. Only the upgrade's own question reads the checkout's. Until 2026-11
  the upgrade's preserve list for `chainlink-node/` said `*.toml`: written in
  May 2025 for the rendered `verdikta_job_spec.toml` of a single-arbiter
  install, it matched the template too, so every upgrade put the install's old
  one back and an install kept the template of its first installation. On the
  class-5555 canaries (2026-11-23), right after an upgrade had applied the
  checked-in template in full, the installed `--check` listed
  `SyncThreshold: 100 -> 10` against a template of 2026-09-10 and the doctor
  warned of one setting; on a config the template was never applied to, the
  same pair says "matches" and PASS. An upgrade now replaces the copy. A node
  last upgraded before that still has the old one: read it with the checkout's
  script (`installer/util/regenerate-chainlink-config.sh --check --target-dir
  <install>`), and do not run its installed `--apply` or
  `update-rpc-endpoints.sh` (`cmp` the two templates to tell). A preserved file
  is copied back over the checkout's, so no `upgrade_component` list may match
  a file the repository ships: `upgrade-chainlink-template.test.sh` runs the
  real call and holds all five lists to `git ls-files`. The rendered jobs
  (`chainlink-node/jobs/`) are in no list: they reach the install from the
  checkout that rendered them (`configure-node.sh` writes there), so an upgrade
  from another checkout leaves the install without those files. The live jobs
  are in Chainlink's database either way.
- **A Chainlink node's RPC bill is per node and set by block count, not by
  work.** Base has 200 ms blocks since 2026-11-05 (Sepolia too): 432,000 a day,
  and every block-count setting is ten times shorter in time than it was. The
  head tracker fetches every block back to head - `FinalityDepth`
  (`FinalityTagBypass` is on by default), one call each; at the chain default
  of 200 that was 82% of ~525k calls a day to the active provider, the same on
  a node with 10 arbiters and on an idle one. The template sets
  `FinalityDepth = 10` (-59% on the class-5555 canaries, 2026-11-11),
  `SyncThreshold = 100` (10 blocks is 2 s now, less than a provider's own 8 s
  poll leaves it stale, so the fallback flapped out of sync ~390 times a day)
  and `FinalizedBlockPollInterval = "60s"`. Ship the first two together: with
  the lower depth alone the fallback took the active role and kept it.
  `NewHeadsPollInterval`, `SamplingInterval` and `HistoryDepth` do not move the
  bill (the first two only add job-start latency), and WS `newHeads` would be
  dearer than polling. cde657a (July 2026) removed an earlier `FinalityDepth=5`
  as inert; it is not. Measure with
  `curl -s 127.0.0.1:6688/metrics | grep evm_pool_rpc_node_calls_total`.
- **An `ethabidecode` task's `abi` is a bare argument list: `abi="bool allowed"`.**
  `ethabiencode` takes `name(args)` or `(args)`; `ethabidecode` hands its string
  straight to `ParseETHABIArgsString`, which splits on commas and spaces and keeps
  the second word as the key. `abi="(bool allowed)"` therefore decodes (go-ethereum's
  type regexp is not anchored, `(bool` is a bool) under the key `allowed)`, and
  `$(task.allowed)` is a keypath that is not found: the first version of PR #210's
  gates failed every run before the bridge, on a job its own JS model passed
  (measured on 2.23.0, 2026-11-19). A change to the DAG is checked on the binary
  (`job-timeouts.integration.sh`), never on the model alone.
- **A file that holds a credential is 0600 by what writes it; no installer script
  sets a `umask` for its whole run.** A `umask 077` at the top of `install.sh` is
  inherited by `setup-chainlink.sh`, which then makes `~/.chainlink-<net>` 0700 and
  its `config.toml` / `secrets.toml` 0600, and the Chainlink container (uid 14933,
  a bind mount of that directory, root-owned on the hosts) cannot read its config.
  One at the top of `upgrade-arbiter.sh` is inherited by everything
  `start-arbiter.sh` starts, until the next boot. `configure-service-auth.cjs`
  writes the two env files and each rendered job 0600 itself, and
  `apply-job-timeouts.sh` its saved specs; `credential-file-modes.test.sh` holds both.
  `installer/lib/private-files.sh` has the two ways (review 2026-12-09, M13):
  `write_private_file` (stdin to a 0600 file, by a subshell's umask) and
  `container_private_file` for `secrets.toml` and `.api`, which the container must
  read: 0600 plus one ACL entry for uid 14933, or 0644 as before where no ACL can be
  set (no `setfacl`, or a Docker that remaps uids). Never 0600 without the entry.
  A provider's minimal Ubuntu image has no `acl` package: the first node installed
  from one ended with both files 0644 and two doctor warnings on a fresh install
  (2026-12-29). The install's Chainlink step now adds it first (`ensure_setfacl`:
  root or sudo without a password, apt told to ask nothing, never fatal), and
  Docker's prerequisites carry it. An upgrade installs no package: there the
  doctor's hint names `apt-get install acl` and `private-files.sh apply`.
  `configure-service-auth.cjs configure` also makes the `.bak*` copies of the env
  files and `installer/.env`, `.api_keys`, `.postgres`, `.chainlink` and
  `chainlink-node/info.txt` 0600 on every install and upgrade.
- **Temporary files of the installer are in a `mktemp -d` directory removed by an
  EXIT trap**, never a fixed or pid-derived name in `/tmp` (session cookies, the
  rendered job, the re-authorization copy that holds the owner key).
- **A failed upgrade leaves the node stopped when it fails between the code copy and
  the end of `npm install`** (`CODE_COPY_STARTED` / `DEPENDENCIES_INSTALLED` in
  `cleanup_on_error`), and restarts it otherwise. Before it stops a running node the
  upgrade waits for pending reveals (`wait_for_pending_reveals`, bounded). The
  restore steps keep `commit-store`, `health-chains` and `code-runner-state` from
  the failed tree (`ROLLBACK_KEEP_DIRS`). Test: `upgrade-failure-safety.test.sh`.
- **`common-pin.js --agree` compares what is installed too**, and no script or hint
  installs `@verdikta/common@latest` in place of an exact pin.
- **A changed job template is applied to the live jobs under their own ids; it
  does not make new jobs.** Each job id is a registration on the keeper with its
  own stake and reputation, so new ids cost a deregistration, a re-registration
  and the reputation, and until 2026-11-26 every template change did that (and an
  unattended upgrade was refused without `VA_UPGRADE_REGENERATE_JOBS=y`). After its
  restart the upgrade now runs `job-template.cjs check` and, on a stale job,
  `apply`: the job this release wants is rendered from `basicJobSpec` for that
  job's contract and chain, with the adapter's credential and the gate its
  operator needs (§3), compared with the live `dotDagSource`, and put with
  `PUT /v2/jobs/:id`; the old spec is saved 0600 and put back if the node does not
  show the new one. It is not asked: a job without the credential answers nothing.
  A failure is `JOB UPDATE FAILED:` and exit 3. `VA_UPGRADE_REGENERATE_JOBS=y`
  still regenerates (the question defaults to no); `job_template_preflight` then
  refuses a node registered on separate classes before the stop.
  `check_job_spec_template` runs after the stop and has no `exit`
  (`upgrade-regenerate-jobs-trap.test.sh`, `upgrade-job-template-trap.test.sh`).
  The tool decodes the template's TOML string itself (the hosts' Python 3.8 has no
  tomllib); `job-template.test.cjs` holds it to tomllib, with a fake node that
  parses every spec it is sent with tomllib too, and
  `job-timeouts.integration.sh` shows on the 2.23.0 binary that a job created from
  the template reads as current and that `check` after `apply` is clean. A job on
  another contract than `installer/.contracts` names is moved only with
  `--move-to-operator` (the migration). A job's tasks hold the credential: the
  tool, the doctor's `job.template` and the tests print none of them.
- **Through Hardhat's provider a contract's revert is a `ProviderError` with code
  3, not ethers' `CALL_EXCEPTION`.** The registration scripts run on it, so a
  check for the ethers code alone took a legacy operator's missing function for
  an RPC failure (found by running against a mainnet operator, 2026-11-26;
  Hardhat's local network had passed it). `contractRefused`
  (`arbiter-operator/scripts/lib/request-authorization.js`) reads both. A script
  that tells "the contract refused" from "the call failed" is tried against a
  real chain, read-only, before it is believed.
- **A test's stub must not be driven by a variable the script under test also
  sets.** `migrate-operator.sh` has `PLAN_RC=0` and the like; a `PLAN_RC=1` given
  to the test's stub in the environment was overwritten for the stub too
  (assigning an exported variable changes what a child sees), so a case that
  should have refused ran on. Stub settings are `STUB_*`.
- **v2 (the verdikta-dispatcher `beacon` branch): a job id is an arbiter key.**
  The in-place update above is what keeps a registered node's keys; a
  regeneration that is asked for is refused on a registered node before the stop
  (`job_template_preflight`, and again in `regenerate_job_specs`): it would exit
  the old keys (stake locked for the 2-day unbonding period), take a second stake
  and reset scores. `apply-job-timeouts.sh` still sets the two timeouts and the
  transaction gas limit (9M, for the v2 finalizing reveal) on the live jobs, and
  `apply-health-jobs.sh` creates or updates the health jobs (cron jobs, which
  `job-template.cjs` does not touch), both after the restart.
  `migrate-operator.sh` reads the v1 keeper's registry and stops at its plan on
  a v2 keeper (`lib/migration.js`).
- **Node.js reaches a fresh server in step 2, and only `installer/lib/node-env.sh` carries it
  to the rest.** `setup-environment.sh` installs it through nvm into its own shell. `install.sh`
  runs each step as a child `bash`, and until 2026-12-29 neither its own `node` calls nor
  `configure-node.sh` (step 8) loaded nvm: the first unattended install of a server that had
  never had nvm ended with `configure-node.sh: line 72: node: command not found`, exit 127, by
  agent or by hand (every earlier install had an nvm from before). On the way `install.sh` had
  skipped the `@verdikta/common` update with a warning that named no reason. `install.sh` now
  calls `require_node_env` right after step 2, so every later step inherits the PATH, and
  before step 9 for `--resume-registration`; `configure-node.sh` calls it too, for a run by
  hand. A script that calls `node`, `npm` or `npx` does the same: it never assumes the caller's
  PATH. "Runs" is `node --version` succeeding, and nvm.sh is read with `set -e` and `set -u`
  off (it is written for neither). `install-node-path.test.sh` runs the real `install.sh` and
  `configure-node.sh` with no node on PATH and no nvm in HOME, and holds the run without the
  loader calls, which ends as the real one did. Run once for real in a clean Ubuntu 22.04
  container (2026-12-29; real nvm, Node.js and Chainlink 2.23.0, a local chain in place of Base
  Sepolia): this release ends with exit 0 after its nine steps, the one before it with exit 127
  at step 8. **There is no resume at a failed step.** A second `install.sh` removes
  `installer/.contracts` and deploys a new operator contract; `--resume-registration` skips
  steps 1 to 8 and leaves out the key funding and the sandbox. An install that failed at step 8
  is finished on its first contract by running `configure-node.sh` by hand and then
  `--resume-registration` (`installer/docs/installation/unattended.md`, "If an install stops
  part way"; done once in that container). **The doctor loads Node.js itself, before its first
  check** (`load_doctor_node`): it used to load it before the code-review checks only, so
  `job.template` and `op.request_authorization` were dropped with an INFO in a shell without
  nvm, and the same node showed 48 checks from a plain ssh session and 50 from a shell with nvm
  (2026-12-29). A check that has no Node.js is a WARN that names every check that did not run.
  **`if ! cmd`, never `if !cmd`.** `install.sh` had `if !"$INSTALL_DIR/ai-node/build.sh"
  --if-needed`: bash ran a command named `!/…/build.sh`, and neither the rebuild after the
  common update nor its warning ever ran (no stale build was served: `start.sh` runs the same
  check). `install-node-path.test.sh` searches every shell script for the pattern.
- **An unattended run's log holds no address** (`_va_public`, `log_url` in
  `installer/lib/prompts.sh`). `prompt_value` echoed its answer whole, so the two RPC lists of
  an install were in the job log with the provider's key (2026-12-29); the upgrade's and
  `update-rpc-endpoints.sh`'s questions also carry the node's current lists in their own
  text. An answer with `://` in it is written `(provided, N chars)`, a question's addresses
  `(address hidden)`, and an endpoint a script lists is named by its host in an unattended
  run. A new place that prints an endpoint goes through `log_url`. `prompts-lib.test.sh`
  (which ended with an `echo` until then, so a failed case never failed the run). **The rule is
  where the lines go, not how the questions are answered**: an interactive run whose output is
  piped ("install.sh 2>&1 | tee log") writes a log too. An address is shown whole only when the
  script's own standard output and standard error are both a terminal (`shows_addresses`, read
  when the library is sourced: inside `$(...)` the output never is one); the questions' own text
  goes through `_va_prompt`.
- **The justifier models a release offers are data: `installer/util/justifier-models.json`.**
  The install's menu was ten `echo` lines, and its first, the default of every unattended
  install, was `gpt-5-nano-2025-08-07`, which OpenAI retired in December 2026: a node
  installed with it registers and then fails every code-review claim at the justifier
  (`CODE_REVIEW_JUSTIFIER_FAILED`) and writes no justification for anything else. The file
  holds the models offered, in menu order, and the ones known to be retired;
  `justifier-models.py` reads it for the shell (python3 only: `validate-answers.sh` runs
  before anything is installed). `installer/lib/justifier.sh` asks (a choice number or
  `Provider:model`, at the prompt and in `VA_JUSTIFICATION_MODEL`); the default is the first
  model one of the operator's keys serves. `validate-answers.sh`, `update-justifier-model.sh`
  and the upgrade refuse a retired model, and the doctor's `ai.justifier_model` fails on one.
  `code-runner/test/unit/justifierModels.test.js` holds every offered model to the models the
  pinned `@verdikta/common` names for a class or a code class, so a model common drops fails
  a test at the bump: refresh the file then, and move what a provider retired to `retired`.
  No script writes a model name of its own (`justifier-models.test.sh` greps for one).
  **The choice is kept in four files, and a tool that changes it writes all four**: the
  install's `ai-node/.env.local` (the one the AI Node reads), `installer/.env` in the install
  and in the checkout (`JUSTIFICATION_MODEL_PROVIDER` / `_NAME`, which `install-ai-node.sh`
  applies), and the checkout's `ai-node/.env.local`. `update-justifier-model.sh` wrote the
  first only until 2026-12-30. An upgrade never brought an old model back (it keeps the
  install's `.env.local`), but `install.sh --resume-registration` copied the checkout's
  components over the install, env files included: a resume now keeps the install's own
  `ai-node/.env.local` and `external-adapter/.env` (`keep_live_env`), because they are the
  node's live settings and the checkout's are what they were on the day of the install. The
  resume copies every entry of the component but that file (`copy_component`): the file is never
  moved, so a copy that fails leaves the node's settings in place. **A model name is written into
  files the installer reads as shell** (`JUSTIFICATION_MODEL_NAME="..."` in `installer/.env`), so
  the tool holds it to the characters model names have before it writes anything, and every write
  goes to a temporary file in the same folder and is renamed over the target: these files hold
  the node's keys, and a write in place on a full disk empties them. **Every upgrade says when the
  node's model is a retired one**, on its last lines too, whatever its questions are answered
  with; until 2026-12-30 those lines stood inside the API-key review, which an unattended upgrade
  never enters, and the test ran them cut out of the script. `VA_UPGRADE_UPDATE_JUSTIFIER=y` with
  `VA_JUSTIFIER_MODEL` changes the model through the tool, before anything is stopped.
  `upgrade-justifier.test.sh` runs the real `upgrade-arbiter.sh` from its first line: a test of
  the upgrade that cuts lines out of it proves nothing about what an upgrade reaches.
  `justifier-check.sh` judges the install it lies in, or the one at its usual place, never a
  checkout's own `ai-node/.env.local`. A choice NUMBER is a position in one release's list:
  `validate-answers.sh` prints what it stands for, and the docs say to write the name.
  **None of this calls a provider.** `justifier-check.sh` does: one short question to the
  configured justifier through the running AI Node (`POST /api/generate`), PASS / FAIL /
  UNKNOWN, the reason in its own words and never the provider's. It spends a few tokens, so it
  is a tool of its own and not a doctor check; a Verdikta agent runs it before it registers
  a node. Known gap, not fixed here: in text mode the route splits `JUSTIFIER_MODEL` at every
  colon (`route.ts`, `split(':')`), so an Ollama justifier loses its tag there, while code
  mode and the check split at the first.
- `set -e` is used in installer scripts — check exit codes carefully when editing.
- **`upgrade-arbiter.sh` also has `trap cleanup_on_error ERR`, and the ERR trap
  fires on any failing plain command whether or not errexit is on.** So
  `set +e; cmd; rc=$?; set -e` does not protect a command whose non-zero exit
  is the information wanted: the trap prints "Upgrade failed!" and exits (that
  killed the first canary upgrade of #98 at the start-at-boot block, #97).
  Read exit codes as `rc=0; cmd || rc=$?` — a command on the left of `||`
  never triggers the trap — and never add a `set +e` guard to that script
  (`installer/tests/upgrade-reconfigure-guards.test.sh` pins zero of them;
  `upgrade-boot-service-trap.test.sh` / `upgrade-reconfigure-trap.test.sh` /
  `upgrade-firewall-trap.test.sh` / `upgrade-bridge-check-trap.test.sh` /
  `upgrade-chainlink-loopback-trap.test.sh` run the real blocks under the real
  trap). The opt-in `installer/tests/*.integration.sh` scripts (need Docker) check
  the firewall rules with real iptables and packets, the unit under a real
  systemd, and the container recreate against real Docker.
- **The keeper, not `installer/.contracts`, says what is registered.** With the
  v2 keeper every registered job id is an arbiter key with its stake, and one
  left registered with no node behind it is still drawn. A node the file
  records as registered is refused by anything that gives it new job ids (the
  count change, and "regenerate job specs" in `upgrade-arbiter.sh`); for a node
  the file calls unregistered but with an aggregator recorded, those paths
  first run `unregister-oracle.sh` with `VA_DEREGISTER_ALL_REGISTERED=y` /
  `--all-registered` (`arbiter-operator/scripts/lib/registry.js`: every key the
  keeper's `ArbiterRegistered` events name for the operator contract is exited,
  and it fails unless none is left selectable), and a failure leaves the jobs
  as they are. On the v1 keeper before 2026-11 only the ids in `.contracts` were
  tried and "Not registered – skipping" for all of them was a success: a 1 → 10
  count change on Base mainnet (2026-11-11) left the old job id registered with
  its stake and no node behind it. One job id is exited with
  `unregister-oracle-cl.js --jobids "<id>"`, sent by the operator contract's
  owner or the keeper's owner; after the unbonding period a second run
  completes the exit and the refund goes to the operator contract's owner. Tests: `registry.test.js`,
  `upgrade-reconfigure-trap.test.sh`, `upgrade-regenerate-jobs-registry.test.sh`.
- **Inside a function the ERR trap does not fire at all** (no `errtrace`), but errexit
  still does: a failing plain command in a function ends the upgrade with no "Upgrade
  failed!" and no restart of the arbiter it stopped (measured on bash 5.2 and 3.2). Call
  such a function with `fn || rc=$?`, which turns errexit off inside it, and check each
  step in it. Do not add `set -E`: the trap would fire inside `run_echo_capture`'s subshell.
  `upgrade-regenerate-jobs-trap.test.sh` and `upgrade-job-timeouts-trap.test.sh` run the
  real functions and blocks with each step failing.
- **A job spec and a Chainlink config change reach no running node by themselves.** A job
  keeps the `maxTaskDuration` and DAG it was created with, and the upgrade's copy overwrites
  the installed template, so a template diff never asks twice. Anything a live job must have
  is measured from `GET /v2/jobs`, as `installer/util/job-template.cjs` does for the whole
  job and `apply-job-timeouts.sh` for the 840 s limits, and replaced with
  `PUT /v2/jobs/:id`, keeping `externalJobID` so nothing happens on chain. `job-timeouts.integration.sh` runs this against the real 2.23.0 binary in CI
  (`installer.yml`). The image is linux/amd64 only. The upgrade writes `MaxRunDuration`
  before the template regeneration and the finality step, which keep it (the template sets
  the same 15m) and restart a running Chainlink only once it is in;
  `upgrade-chainlink-config-order.test.sh` runs the three in every combination of answers.
- **`lsof -i:<port>` can be blind to the AI Node.** Next.js titles its process
  "next-server (v14.2.5)"; the kernel keeps 15 characters as comm,
  "next-server (v1", and lsof 4.93.2 (Ubuntu 20.04, the canary host) drops a
  process whose comm has an unbalanced "(" — `lsof -p <pid>` lists nothing
  while `ss` and `/api/health` see it. Scripts that need to know whether a
  component is up ask the service (`/api/health`, `/version`) or `ss` first;
  the doctor and the watchdog already do, `start-arbiter.sh` does since its
  status line said "AI Node: Not Running" right after "AI Node is healthy".
- The Solidity version is pinned to **0.8.19** to match imported Chainlink
  contracts (see `arbiter-operator/README.md`); don't bump it casually.
- **Line endings are pinned in `.gitattributes`.** Text is LF in every checkout, whatever
  `core.autocrlf` says, and the bytes a test hashes are never converted
  (`arbiter-operator/foundry/lib/**`, `arbiter-operator/contracts/vendor/**`,
  `external-adapter/test-artifacts/**`, which holds one CRLF fixture, and
  `e2e/archives/pdf-canary/evidence.pdf`, whose bytes are a pinned archive's). A stake listing names a
  commit of this repository, and a hunter on Windows got CRLF copies of the vendored files:
  `VendoredFiles.t.sol` failed on a hash before any proof was added (2026-11). When you vendor
  more hashed bytes, add their path there. A listing made earlier names an earlier commit and
  does not gain the rule.
- Repo hygiene: large stray logs (`docker.log`, `grepevm8453.log`) and
  `external-adapter/test-artifacts/*.zip` may be present untracked; ignore them.

---

## 9. Where to look for what

| Question | File(s) |
|---|---|
| How does deliberation/scoring work? | `ai-node/src/app/api/rank-and-justify/route.ts`, `ai-node/src/config/prePromptConfig.ts` |
| How are models routed to providers? | `ai-node/src/lib/llm/llm-factory.ts`, `provider-config.ts`, `config/models.ts` |
| Which form of an attachment does a juror get? | `ai-node/src/lib/attachments/pdfRouting.ts`, `normalizeImages.ts`, `ai-node/src/lib/llm/pdf-support.ts`, `ai-node/src/utils/attachment-processor.ts` |
| Commit-reveal / IPFS upload | `external-adapter/src/handlers/evaluateHandler.js`, `services/commitStore.js` |
| Health calls (v2 keeper) | `external-adapter/src/health/`, `chainlink-node/healthJobSpec`, `arbiter-operator/scripts/register-oracle-cl.js` |
| On-chain fulfillment/access control | `arbiter-operator/contracts/ArbiterOperator.sol` |
| Chainlink job pipeline | `chainlink-node/basicJobSpec`, `installer/util/job-template.cjs` (the template on live jobs, the legacy gate), `installer/bin/register-oracle-dispatcher.sh` |
| Which operator contract a node has, and moving to a new one | `installer/util/check-request-authorization.cjs` (`describe`), `installer/bin/migrate-operator.sh`, `arbiter-operator/scripts/lib/migration.js` |
| Manifest format | `external-adapter/doc/MANIFEST_SPECIFICATION.md`, `external-adapter/doc/multi-cid-implementation.md` |
| AI response contract | `ai-node/API_RESPONSE_SPECIFICATION.md` |
| Install/upgrade | `installer/bin/install.sh`, `installer/bin/upgrade-arbiter.sh`, `installer/docs/` |
| Architecture overview | `docs/development/architecture.md` (note: some code snippets are illustrative) |

---

## 10. Known doc caveats

- The **client-facing API is on-chain**: `ReputationAggregator.requestAIEvaluationWithApproval` +
  `getEvaluation` (in the separate `verdikta-dispatcher` repo). The AI Node's
  `POST /api/rank-and-justify` is an **internal** endpoint the External Adapter
  calls; clients do not call it directly. There is no `POST /api/arbitrate`.
- **Payment is native ETH**, attached to the request (`msg.value`); there is no
  LINK for the consumer. Unused prepay becomes a withdrawable `ethOwed` credit.
  The `ReputationAggregatorLINK` contract is the retired legacy variant.
- Some snippets in `docs/development/architecture.md` are intentionally
  *simplified* from the real handlers (`ai-node/src/app/api/rank-and-justify/route.ts`,
  `external-adapter/src/handlers/evaluateHandler.js`) — trust the source files for
  exact behavior.
- **`@verdikta/common`'s `parseMultipleManifests` throws a plain `Error` for
  every archive it cannot parse, primary and bCID alike**, so the library alone
  cannot tell "the requester's package is broken" from "the submitter's archive
  is broken". The EA draws that line itself before calling the parser (see
  §3, "Malformed bCID archives settle"). Until the library exposes a typed
  error (`archiveRole`, `cid`, `reason`), keep any new archive-level error
  handling in `bcidValidation.js`, not in string matching on `error.message`.
- **A mode-1 (commit) response must carry a real commitment or an error.** The
  aggregator submits whatever is in `aggregatedScore[0]` as the commit hash; a
  `200` with `[0]` is a commit that can never be revealed. The handler's
  provider-error branch therefore returns the errored/500 shape in mode 1 and
  keeps the historical `200 + [0] + error justification` only in mode 0.
- `external-adapter/doc/MANIFEST_SPECIFICATION.md`, "Submitted-work (bCID)
  archives", is the contract hunters/agents that pin their own archives must
  follow; the bounty API's `POST /jobs/:id/submit` builds exactly that shape.
