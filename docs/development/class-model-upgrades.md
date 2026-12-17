# Automatic model upgrades for Verdikta arbiters

**Revised design proposal | 16 December 2026**

See [Operating automatic model releases](model-releases.md) for the opt-in v1 implementation and its limits.

Each Verdikta class lists the AI models users can choose for a jury. A retired model can stall a verdict. Switching to a new one too soon can leave some arbiters unable to run it or cover the cost.

### Keep model choices current

Verdikta would track releases, prices and retirements. Arbiters would test access and cost automatically. Applications could offer a new model after a two-week notice period and a check that enough independently operated jobs can run it.

### Let users build the jury for each request

Users would still choose the models, weights and number of runs. The application would record the exact versions in the request. Each arbiter would run that jury or abstain. Later upgrades would leave existing requests intact.

### Let operators control cost and access

Operators would set a limit for the whole evaluation. Class 128 would keep affordable OpenAI and Anthropic options. Premium models would be opt-in. For open models, we recommend OpenRouter for standard servers and local hosting on capable hardware.

### Keep the blockchain independent

No smart contract changes are proposed. The network would still select arbiters by class, limit the influence of outliers and track reputation. Independent teams could still build their own clients and arbiters.

> **What if one operator cannot upgrade?** A missing report reduces available capacity. A single job has no veto. If too few independent jobs can run the list, hold the release or offer a successor class that operators can join voluntarily.

## What the query archive tells us

The class tells the network which arbiters can receive a request. The jury tells them which models to call. In the applications reviewed, the archive records the jury. A linked file may also name the class.

### Where the class appears today

| Source | What the reviewed code carries |
| --- | --- |
| Query archive | The [frontend builds a ZIP](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-frontend/client/src/pages/RunQuery.js#L608-L645) with the model jury in `manifest.json`. It sends the [selected class separately](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-frontend/client/src/pages/RunQuery.js#L771-L783) to the aggregator. |
| Bounty package | The [archive builder](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-bounty-program/server/utils/archiveGenerator.js#L267-L399) accepts `classId` but writes neither the class nor a catalog version into the two evaluation files. The [escrow](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-bounty-program/onchain/contracts/BountyEscrow.sol#L482-L483) stores the evaluation CID and class separately. |
| Linked rubric | The [bounty server](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-bounty-program/server/routes/jobRoutes.js#L1086-L1128) adds `classId` when it uploads a new rubric. It also accepts an existing rubric unchanged. That explains why the class may be visible when following a CID. |
| Arbiter job | The [Chainlink job](https://github.com/verdikta/verdikta-arbiter/blob/e951789/chainlink-node/basicJobSpec#L23-L28) passes the job ID, CID payload and aggregation ID to the adapter. A job can serve multiple classes. A label in a requester-supplied file cannot establish which class the contract used. |

### Keep the existing package format

Before submission, the app knows both the selected class and the proposed jury. Check every provider and model against that class, along with weights, run counts, iterations and evidence limits. Write the exact jury into `juryParameters.AI_NODES` and the iteration count into `ITERATIONS`. Resolve recommendations before creating the archive.

A local test of [Common’s class helper](https://github.com/verdikta/verdikta-common/blob/bab169d/src/classmap/validator.js#L98-L138) accepted an out-of-pool model in `AI_NODES`. It checks `panel.models`. Share the [bounty app’s membership check](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-bounty-program/server/utils/classPolicy.js#L71-L114) through Common and reject invalid choices without truncating the jury.

> **Compatibility** In local tests, two versions of Common rejected an added `classId` in the manifest, jury parameters or primary query. [Common’s schema](https://github.com/verdikta/verdikta-common/blob/bab169d/src/utils/validator.js#L206-L282) and the [wager verifier](https://github.com/verdikta/verdikta-applications/blob/db134a33/example-bounty-program/server/utils/wagerPackage.js#L57-L108) can reject extra fields or files. Never assume class 128 when the label is missing.

## How a new model becomes available

Use the existing Verdikta Common release process. Applications and arbiters can refresh a small model list automatically without reinstalling software or consulting a service for every request.

### 1. Find and stage candidates

Check provider catalogs and retirement notices daily. Track exact release IDs, available routes, input capabilities, prices and support dates. Investigate a missing listing before removing a model.

Publish a candidate version of the [existing class map](https://github.com/verdikta/verdikta-common/blob/bab169d/data/classmap.v1.json) as signed JSON alongside `@verdikta/common`. The reference software checks the publisher, version and content hash, caches the last working copy and rejects incompatible updates. A new protocol or adapter still needs a software release.

### 2. Test before advertising

Operators opt in once and set limits. Each node tests the list automatically with its own accounts and routes. A dated result signed by the operator identifies the network, affected job IDs and exact list by its hash. The maintainer checks signatures against registered operators and publishes a signed list if the capacity checks pass. Keep keys and private prompts local. Anyone can mirror the file and check the signatures. The list guides applications and cannot influence the contract’s selection logic.

### 3. Compare readiness with registrations

Check each network separately. Match fresh confirmations to every job that could receive requests for that class. Count silent, stale and failing jobs as unavailable. Target 95% readiness with room for one missing job in a small pool. Check the worst possible draw against the actual commit requirement and keep a spare seat where possible. Reject a pool so thin that selection can repeat jobs. Check ownership concentration separately. An operator can control multiple jobs.

### 4. Publish to applications last

Ready arbiters support the candidate alongside existing models before applications display it. A recommended choice resolves to an exact model when the request is built. Never reroute an old model name to its successor. Keep the catalog version in application logs for diagnosis.

> **Example with ten jobs** With six polls, four commits and diversified ownership, nine ready jobs can proceed. Even if the missing job is drawn, five can answer. With only eight ready, a draw including both unready jobs leaves no spare for other failures, so the update waits. A readiness report cannot remove a job from the blockchain.

## Which providers operators can use

Make OpenRouter the recommended starting point for new operators serving open models. Keep direct provider access available and preserve a separate path for local inference.

| Class | Proposed treatment |
| --- | --- |
| 128 · Core | Keep affordable OpenAI and Anthropic choices. Accept a direct or OpenRouter route if it delivers the specified release and required features. |
| 129 · Local | Preserve Ollama support. Retire stale recommendations. Qualify new quantized models on suitable hardware before recommending the class again. |
| 130 · Hyperbolic | Verdikta is phasing out this integration. Leave class 130 unchanged for now. Review old registrations and commitments before future reuse. |
| 131 · Premium | Keep higher-cost choices voluntary. Review the existing Hyperbolic entries separately before changing this mixed pool. |
| 132 · Mixed | Start here when evaluating OpenRouter-hosted open models. Check the entire pool before expanding it. Keep other providers and independent routes possible. |

### Using your own provider keys with OpenRouter

Bring your own key (BYOK) lets operators use multiple provider accounts through one gateway. [Standard and Business pricing](https://openrouter.ai/pricing) waives the OpenRouter BYOK fee on the first **$25,000 of list-price inference per month**. The provider still bills for inference. Above the allowance, budget for a 5% fee on the excess at OpenRouter list prices. Free has no BYOK and Enterprise terms vary.

Use [routing controls](https://openrouter.ai/docs/guides/routing/provider-selection) to restrict the upstream, require supported parameters, cap rates and disable unapproved fallbacks. Where only operator keys are allowed, also disable [shared-capacity fallback](https://openrouter.ai/docs/guides/overview/auth/byok). Test the actual route and key for every model.

### Local inference remains an option

For each candidate, pin the [Ollama digest and quantization](https://docs.ollama.com/api/tags), template and runtime settings. Measure memory, disk, sustained speed, concurrent work and deadline completion on representative evidence. Publish tested hardware requirements and verify the digest again at use. Operators may need smaller quantized versions or substantially faster servers.

## How to test a jury chosen at query time

Applications choose the full jury only when users submit a request. Ahead of time, we can test whether each model works. Applications can measure decision quality when they have cases with known answers.

### Before release, test each model and route

Use small, budgeted requests to check account access, response identity, supported settings, image and PDF handling, output format, score validity, latency and cost. Cover the full model pool and repeat tests after a route, key or provider change. Include predictable failures such as a refused key or a missing model.

Map each route to a documented fixed release. Reject moving aliases. Follow [OpenAI version guidance](https://developers.openai.com/api/reference/overview/), [Claude’s ID rules](https://platform.claude.com/docs/en/about-claude/models/model-ids-and-versions) and [xAI’s alias rules](https://docs.grok.com/developers/models). Never strip a date as the [current gateway resolver](https://github.com/verdikta/verdikta-arbiter/blob/e951789/ai-node/src/config/openrouter-models.ts#L69-L125) can do. Reject a route if it changes the required evidence, such as [delivering extracted text instead of a native PDF](https://github.com/verdikta/verdikta-arbiter/blob/e951789/ai-node/src/lib/attachments/pdfRouting.ts#L14-L33).

### Use sample juries to test the software

| Example | What the test establishes |
| --- | --- |
| One model | The request reaches the intended release and the response parses. |
| Mixed providers | Weights, repetitions, iterations and attachment delivery match the manifest. |
| Largest allowed jury | The node enforces workload and cost limits and rejects incomplete panels. |

Users retain every permitted combination. At query time, validate the jury and cost, then execute exactly the requested runs. There is no extra paid rehearsal.

### Measure quality where evidence supports it

For stake attestation, test against known Solidity bugs. For a repeatable comparison, save the evidence, prompt, jury, weights, runs and settings. Repeat the case with the original panel and with one model changed. Compare errors against the labels and report how much repeated runs vary. For open-ended judgments, report operational reliability and observed disagreement separately. Neither agreement nor popularity establishes correctness.

> **Choosing a default** Keep the current default while it meets requirements. Replace it before retirement or when a compatible model offers a measured benefit in cost, reliability, speed or task quality. Report the actual benefit and let users choose any supported jury.

## What a jury costs

A fee ceiling on the blockchain limits what the requester offers an arbiter. The operator also needs a limit on the provider bill for the entire evaluation.

### Price the actual workload

For each allowed request, sum the maximum cost of all jurors, runs and iterations, including earlier responses used as input. Add reasoning tokens, evidence, tools, retries, repairs and the final justification. Include gateway charges and context-dependent rates. Assume no cache savings. The [work budget](https://github.com/verdikta/verdikta-arbiter/blob/e951789/external-adapter/src/utils/workBudget.js#L1-L23) illustrates why this matters. Five jurors with two runs and three iterations can generate 30 primary calls.

### Example with two jurors

[OpenAI](https://developers.openai.com/api/docs/pricing) and [Anthropic](https://platform.claude.com/docs/en/about-claude/pricing) standard short-context text prices, checked 16 December 2026. Input and output prices are USD per million tokens. Other columns show USD per call.

| Model | Input | Output | Main call | One repair |
| --- | ---: | ---: | ---: | ---: |
| GPT-6.2 Sol | $2 | $10 | $0.060 | $0.011 |
| GPT-6.3 Astra | $8 | $40 | $0.240 | $0.044 |
| Claude Sonnet 5.5 | $2 | $10 | $0.060 | $0.011 |

Each juror gets one call at 20,000 input and 2,000 billable output tokens and one possible repair at 3,000 input and 500 output tokens. Add one Sonnet justification at 10,000 input and 1,000 output tokens ($0.030). Exclude extra retries, media, tools, gateway fees and discounts.

| Jury | Maximum per arbiter | At an illustrative $0.20 cap |
| --- | ---: | --- |
| Sol + Sonnet | $0.172 | Within budget |
| Astra + Sonnet | $0.385 | Exceeds budget |

### Apply both class and operator limits

At $0.20, only the Sol jury fits. Publish a cap and workload limits for each class. Applications must reject over-budget juries before submission. Operators can check the worst allowed workload against their own limits without running every possible jury.

Before calling a provider, reserve the maximum cost against a shared local budget across workers. Count possible charges from timeouts. The v1 implementation keeps the full daily reservation even if a response uses fewer tokens. Block calls on unknown rates or exhausted funds. This limits spending at known prices. It cannot prevent an assignment or guarantee the final bill.

## What the contracts already protect

Keep the existing Schelling-point incentives. The aggregator compares answers, and the reputation system rewards performance. Neither contract needs to understand providers, model names or application-specific rubrics.

### Agreement and model identity are different questions

In the reviewed [v1 aggregator](https://github.com/verdikta/verdikta-dispatcher/blob/dc189f3/reputationBasedAggregator/contracts/ReputationAggregator.sol#L1032-L1079), the result averages the selected cluster of similar answers. In the [v2 design](https://github.com/verdikta/verdikta-dispatcher/blob/9fa43ce/reputationBasedAggregator/contracts/ScoringLib.sol#L268-L348), the result also averages a cluster, while quality scoring separately compares answers with the median and spread. This limits the influence of outliers.

A different model could still produce a similar answer. Many arbiters could also share a mistake. Two requests in class 128 may deliberately use different juries. Only arbiters answering the same request must match its exact jury. Treat convergence as an incentive for consistent behavior. The proposal adds no model registry, proof verifier, eligibility contract or change to commit and reveal.

### What the arbiter enforces locally

The installer reads all registered classes for each job. Operators keep existing job IDs and one daily evaluation budget. Each class has a signed list, a per-evaluation cap and a separate readiness report for its registered jobs.

For direct requests the adapter can verify the class from the original transaction. Contract-mediated requests can hide it. In that case the entire jury must fit one signed list for the job and stay within its lowest applicable managed cap. If matching classes disagree on model settings, the arbiter abstains. A rubric label cannot authorize premium spending. See [shared jobs](model-releases.md#shared-jobs).

Require every chosen model, count and iteration. Record the requested and returned IDs, route, usage and input form for diagnosis. Check the expected response identity when available. Keep credentials private. Refuse ambiguous mappings and never downgrade or return a partial jury.

### What happens if an operator opts out?

In [v1](https://github.com/verdikta/verdikta-dispatcher/blob/dc189f3/reputationBasedAggregator/contracts/ReputationKeeper.sol#L211-L263), only the keeper owner can pause a job. Deregistration after unlocking deletes its record. In the [v2 branch](https://github.com/verdikta/verdikta-dispatcher/blob/9fa43ce/reputationBasedAggregator/contracts/ReputationKeeper.sol#L402-L474), the operator owner can pause the entire job across its classes. Honor earlier assignments and pending draws. No upgrade script should alter registration automatically.

> **Practical limit** The [existing selector](https://github.com/verdikta/verdikta-dispatcher/blob/9fa43ce/reputationBasedAggregator/contracts/ReputationKeeper.sol#L738-L788) cannot read local test results. A new registrant or a provider outage can change coverage after publication. A local refusal may still affect reputation. The design cannot guarantee that every independent operator runs the specified model.

## Rollout and failure handling

Start with class 128, using existing software and testnet workflows. Keep production contracts, request interfaces, payment rules and consensus unchanged.

### 1. Observe without changing service

Compare the installed class map with provider notices. Produce a daily report of new models, upcoming retirements, route differences and prices. Offer operators an opt-in diagnostic that checks access through their configured accounts within a separate probe budget. No paid tests run by default.

### 2. Exercise the complete path on testnet

Use the existing [Base Sepolia class 5555 procedure](https://github.com/verdikta/verdikta-arbiter/blob/e951789/docs/release-runbook.md) and [scenario harness](https://github.com/verdikta/verdikta-arbiter/blob/e951789/testing-tool/README.md). Run sample juries through native and OpenRouter routes. Check missing access, stale data, unsupported settings, PDF delivery, concurrent spend limits, incomplete juries and a delayed reveal across an update.

### 3. Release to applications last

Compare readiness against the current job list again. When the capacity and ownership checks pass after notice, publish the new choices. Otherwise retain the current supported options or use an opt-in class. Recheck when registrations, routes or rates change. Suspend affected choices for new work if coverage lapses. Independent clients can still submit requests directly.

### Keep prior agreements intact

| Event | Response |
| --- | --- |
| Planned retirement | Stop offering the model for new agreements before support ends. Allow time for evaluation and appeals. Keep access for existing commitments where possible. |
| Existing bounty | Check the stored jury, CID and deadlines. A new default cannot rewrite a funded agreement. If the model disappears, follow the existing escrow terms. |
| Outage or mismatch | Abstain on an identity mismatch or failed managed provider call. Never score the submission down because a provider failed. |
| Faulty update | Withdraw the new recommendation and reissue the last supported list under a higher revision. Keep existing jury choices and reveal stored commitments without rerunning inference. |

> **Scope of this proposal** Revisit contract changes only if a separately demonstrated critical vulnerability requires one. The review used repository snapshots and published provider terms. It did not test production accounts, activate models or change registrations.
