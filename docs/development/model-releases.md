# Operating automatic model releases

This opt-in path is for ordinary evaluation jobs on the v1 dispatcher. It does
not change registration, contracts, a funded agreement, the code-review path or
the archive format. The matching client is [Common PR 49](https://github.com/verdikta/verdikta-common/pull/49).
Existing installations keep their current behavior until configured.

## What changes at release time

1. A scheduled catalog check identifies newly listed, missing and repriced
   models. A maintainer approves a priced list of exact releases. The first
   release for a job must include every still-supported jury needed by existing
   agreements. Include their appeal windows in the support deadline.
2. Operators configure limits once. The scheduled sync tests their own keys,
   requires each approved route to answer correctly and stages the signed list
   **before** reporting ready. A failed probe leaves the working cache in place.
   A staged node can already serve the literal jury. The publication date
   controls when applications offer it. Permissionless callers can send their
   own archives at any time.
3. After 14 days the publisher checks the current registry, fresh signatures,
   commit capacity and concentration. Applications can pick up the new signed
   list over HTTPS. A missing signature costs capacity but confers no vote.
4. Every responding managed node runs the exact models selected at query time
   or abstains. Consensus still handles outlying scores. A signature records
   a test result and the published output records what a node reports. Neither
   proves that an arbitrary operator executed the model.

## Publisher

Use Node 20 and install the normal AI Node and External Adapter dependencies.
Run commands from the repository or install root. Store state in a private
directory outside the directories replaced during upgrades. Keep the signing
key out of the serving directory. Replace the example paths below.

```sh
ctl=external-adapter/scripts/model-releases
umask 077
mkdir -p "$HOME/releases/public"
node "$ctl" keygen "$HOME/releases/publisher.pem" > "$HOME/releases/publisher.pub"
node "$ctl" discover "$HOME/releases/inventory.json"
```

Run discovery daily. The first run establishes a baseline. It uses the public
OpenRouter listing and configured OpenAI, Anthropic and xAI accounts. Compare
the reported changes with provider retirement notices. A missing or incomplete
listing merits investigation. Neither the catalog nor benchmark popularity
authorizes a substitution. Keep local Ollama jobs on their existing path.
Class 130 stays unchanged during Hyperbolic retirement. Prefer an explicitly
priced OpenRouter route for open models. Constrain BYOK fallback in the account.

Make a release file like the following. It illustrates the shape, with dummy IDs
and rates. Set the three timestamps in Unix milliseconds, the announcement to
the current time, activation at least 14 days later and expiry to the supported
service deadline. Increment the revision for each change. Class 5555 on Base
Sepolia alone permits immediate activation and a single owner for testing.

```json
{
  "schema": 1, "classId": 128, "chainId": 84532, "revision": 1,
  "announcedAt": 1800000000000, "activateAt": 1801209600000, "expiresAt": 1810000000000,
  "capMicros": 500000, "maxJurors": 5, "maxRuns": 2, "maxIterations": 3,
  "models": [
    {"provider":"openai","model":"example-2026-12-01",
     "inputTokens":20000,"outputTokens":2000,"inputRate":2000000,"outputRate":10000000,
     "routes":[{"backend":"native","id":"example-2026-12-01","returns":"example-2026-12-01"}]},
    {"provider":"anthropic","model":"example-fixed",
     "inputTokens":20000,"outputTokens":2000,"inputRate":2000000,"outputRate":10000000,
     "routes":[{"backend":"native","id":"example-fixed","returns":"example-fixed"},
       {"backend":"openrouter","id":"anthropic/example-fixed","returns":"anthropic/example-fixed","upstream":"anthropic"}]}
  ],
  "justifier":{"provider":"openai","model":"example-2026-12-01",
    "inputTokens":30000,"outputTokens":2000,"inputRate":2000000,"outputRate":10000000,
    "routes":[{"backend":"native","id":"example-2026-12-01","returns":"example-2026-12-01"}]}
}
```

Prices are integer micro-USD per million tokens, plus optional fixedMicros
per call. Use conservative upper rates across all authorized routes, including
gateway fees, context tiers and any fixed charges. Check every fixed ID and
expected response against provider documentation. The publisher is trusted
for identity equivalence, capabilities and price ceilings. The program rejects
known moving aliases and dropped snapshot dates. It cannot detect every alias
or a supplier changing its price. Set provider account limits too.

For text, the request must fit the priced input allowance using serialized UTF-8
bytes plus 512 for framing. For binary media, set fullContext to true **only**
when inputTokens covers the entire provider context at the highest applicable
price. Managed requests refuse unpriced media, PDF degradation and calls that
need web tools. Preserve a separate job for workloads requiring those features.
Test representative archives with real routes before release. A short access
probe cannot establish decision quality, latency on large inputs or media support.

```sh
node "$ctl" announce spec.json "$HOME/releases/publisher.pem" "$HOME/releases/public/candidate.json"
node "$ctl" publish publisher.json "$HOME/releases/public/candidate.json" "$HOME/releases/public/active.json"
```

Set MODEL_RPC_URL privately for publish. In publisher.json set chainId,
classId, aggregator (v1 address), privateKey (file path), reports (list of
HTTPS URLs or local files), and delegates. Each delegates key is a lowercase
operator contract address. Each value contains its lowercase owner address
and publicKey (PEM text of the dedicated probe key). Verify delegation with
the owner independently before enrollment. Never collect provider keys or
wallet secrets. The publisher checks the live contract owner at the roster
block. An unreadable owner or missing report leaves those jobs eligible but
unready. HTTPS reports are limited to 1 MiB each. Run publish periodically
under a single writer. Exit 2 means a hold.
Serve only signed public artifacts. Keep a separate feed for each network and class.

Continue refreshing coverage for the active release during notice for its
successor. Keep both candidates and their reports at distinct paths. Once an
operator stages a newer revision, use the renew command with the same arguments
as sync on the older feed. It probes only an already staged list and signs a
fresh report without modifying its position in the cache. Never overwrite the current state with
an older revision. A signed active file expires after 24 hours or at the
release deadline, whichever is earlier. A client must stop offering expired
work. A rollback uses a higher revision with the last supported list.

## Assisted operator setup

Run the existing installer or upgrader. This feature defaults off for new
installations. Automatic setup requires cron, a trusted publisher profile
and registered v1 jobs. Keep existing job IDs even when a job serves several
classes. The installer reads each job's classes from the keeper at one block.
It shows which classes the profile covers and which remain outside automatic
updates. It never changes a registration, fee or contract.

1. Opt in to automatic model updates. Use a profile bundled in
   `installer/config/model-release.json` or supply the trusted local file
   when prompted. A missing profile never authorizes a provider call.
2. Review each signed class cap. The suggested per-evaluation ceiling is
   the largest cap. Each class keeps its own lower limit where applicable.
   The suggested daily access-check budget covers eight rounds across all
   enabled classes at current rates, allowing for two lists four times a day.
   Set a daily evaluation budget covering at least the per-evaluation ceiling.
   Both daily limits span the installation. The two amounts add up.
   Confirm before any paid probe. Use decimal USD with up to six places.
3. Setup checks the installed registration, creates a private Ed25519 key and
   tests every current model and the justifier. On success it stages the list,
   installs a six-hour cron entry and sets the same policy path for both
   services. A deferred service start defers reporting too.
4. Startup compares both live health responses with the policy fingerprint.
   Only then does it post the signed result and public key. If enrollment is
   pending, confirm the displayed SHA-256 fingerprint with the publisher
   through an independent channel. The next scheduled check retries. For an
   immediate retry after approval, run the following from the install root.

```sh
node external-adapter/scripts/model-releases/operator.js finish
```

A successful report means the publisher received it. Publication still
depends on the class-wide checks. A failed first probe leaves both services
unchanged. A failed requested setup or first verification returns exit 3
after the normal install or upgrade. An enrollment acknowledgment (HTTP 202)
leaves `model-policy/awaiting-approval` until a report is accepted. A delivery
failure leaves `verify-pending` for retry. A stopped node skips scheduled
checks. Direct cron output to monitored mail to catch later failures.

Keep the private `model-policy/` directory across upgrades. It holds the
trusted profile, key, budgets, cache and ledgers. A normal upgrade preserves
them and repairs the cron entry. Omit the setup answers on subsequent upgrades.
Changing the network, operator, jobs or class registrations requires reviewing
the saved policy. A mismatch stops renewal until resolved.
To pause paid background checks remove only the corresponding
`# verdikta-models-...` line using `crontab -e`. To leave automated management
permanently, also move the profile out of the state directory and remove the
model settings in both service environment files during a maintenance stop.
Keep the ledgers, private key and any outstanding obligations intact.

Unattended first setup requires these explicit answers. The numbers below
illustrate separate budgets. Choose values appropriate to the signed list.

```sh
VA_MODEL_UPDATES=y
VA_MODEL_PROFILE=/absolute/path/model-release.json
VA_MODEL_CAP_USD=0.50
VA_MODEL_DAILY_USD=10
VA_MODEL_PROBE_USD=2
```

### Shared jobs

For example, ten jobs can each serve 128, 131 and 132. Setup tests each
class once and sends three signed reports, each listing those same ten jobs.
If only six jobs serve 132, only those six appear in its report. One signing
key, one schedule and two daily ledgers cover the installation. Each class
keeps its own signed releases and revision history in `ready-<classId>.json`.
A feed failure during refresh leaves that cache intact and other classes can
still renew within the remaining budget.

The installer gives the adapter the installed network RPC in
`VERDIKTA_MODEL_RPC` for shared jobs. On a commit it checks the configured
aggregator's request event and direct transaction input against the aggregation
ID and exact CID payload, including the addendum. A verified class uses its
own list and limits. A verified class outside the profile or a job with no
managed class keeps ordinary processing and retries. These ordinary calls
are outside the managed budgets.

When a contract submits the request or the RPC cannot verify it, the adapter
cannot rely on a class label in the archive. For a job with managed classes,
the entire jury must fit one signed release from a managed class on that job.
All applicable classes need unexpired coverage. Matching classes must agree on
the exact execution settings, including the justifier. The lowest applicable
managed cap applies. The arbiter abstains if these checks fail, so some
premium or legacy requests can go unanswered. Check ongoing agreements
against the lists before opting in. Managed requests reserve once and skip
automatic retries after an uncertain failure.

### Publisher prerequisites for assisted setup

Distribute a trusted profile through the release process. This example uses
placeholder URLs and a placeholder PEM. No public service is assumed. Pin
the actual public key and aggregator for the intended deployment.

```json
{
  "chainId": 84532, "classId": 128,
  "aggregator": "0xe8a385E473EA710c5a88Cc72681a16a26fe380e4",
  "publisher": "-----BEGIN PUBLIC KEY-----\n...\n-----END PUBLIC KEY-----\n",
  "currentUrl": "https://example.org/128/current-candidate.json",
  "candidateUrl": "https://example.org/128/next-candidate.json",
  "reportUrl": "https://example.org/reports"
}
```

For several classes, keep the network, aggregator, publisher and report URL
at the top level. Replace the top-level class ID and feed URLs with a
`classes` array as in this example.

```json
{
  "chainId": 8453,
  "aggregator": "0xd8F38bCBEE43bE3bd31655a563f20c9B3e67142a",
  "publisher": "-----BEGIN PUBLIC KEY-----\n...\n-----END PUBLIC KEY-----\n",
  "reportUrl": "https://example.org/reports",
  "classes": [
    {"classId": 128, "currentUrl": "https://example.org/128/current.json", "candidateUrl": "https://example.org/128/next.json"},
    {"classId": 131, "currentUrl": "https://example.org/131/current.json", "candidateUrl": "https://example.org/131/next.json"}
  ]
}
```

Setup skips feeds with no matching registered jobs. The single-class profile
also works for shared jobs. Keep the Base Sepolia 5555 exercise in a separate
single-class profile so only verified canary requests take that path.

Both feed URLs serve signed candidate envelopes. Keep the current URL on the
list needed today and the optional second URL on the incoming proposal.
Point both to the same signed candidate between upgrades. While they differ
the scheduled job renews the current list first. Applications continue to
use the signed **active** envelope only.

The publisher can receive signed reports using an existing HTTPS inbox or run
`node external-adapter/scripts/model-releases/inbox.js /path/to/inbox.json`
on a separate publisher host behind a rate-limited HTTPS reverse proxy. The
receiver binds only to 127.0.0.1 port 8383 and accepts POST /reports. Do not
put publisher private keys on the receiver. Set these fields in inbox.json.

- `reportDirectory` is an existing private absolute directory. Configure the
  same directory in publisher.json to include the received reports.
- `hashes` lists allowed lowercase release digests from the publisher's signed
  candidates. Print one with
  `node -e "console.log(require('./ai-node/src/lib/model-updates/catalog').digest(require('./candidate.json').data))"`.
- `delegates` has one entry for each pre-listed lowercase operator address.
  For a new key start with an empty object as that address's value. The inbox
  stores a pending public key and returns 202. Confirm the fingerprint of
  the exact PEM bytes against the owner over a trusted channel. Only then set
  the verified publicKey and owner in both delegate maps. A conflicting key
  returns 409 and requires manual investigation. Unknown operators cannot
  enroll. A signed report never authorizes its own signing key.

The receiver accepts signed reports for approved keys and hashes, rejects
older replacements, and stores each operator and release separately. The
publisher still checks ownership and job coverage at a single chain block.

## Manual operator setup

Use a separate state directory for each managed installation. The example
below covers jobs registered to one class. Prefer assisted setup for shared
jobs so the installer can verify the full set of registrations. Class 5555 on Base Sepolia uses an additional direct-request
check against the existing testnet aggregator to keep shared 128 and 133 traffic
out of the exercise.

```sh
ctl=external-adapter/scripts/model-releases
umask 077
state="$HOME/model-policy"
mkdir -p "$state"
node "$ctl" keygen "$state/probe.pem" > "$state/probe.pub"
node "$ctl" sync "$state/policy.json" https://example.org/candidate.json "$state/report.json"
```

Set policy.json to an object with chainId, classId, publisher (pinned PEM
text), operator (lowercase operator address), jobs (lowercase 0x-prefixed
bytes32 IDs from the keeper), capMicros (maximum acceptable class cap),
dailyMicros and probeDailyMicros. Budgets are positive integers in micro-USD.
Use the keeper's bytes32 encoding of the 32 ASCII job digits, not the raw UUID.
The probe key stays local. Only share the signed report and public key.

For manual shared setup include `aggregator`, `classIds` (managed IDs, first
equal to `classId`) and `registrations` (map each job ID to all its registered
class IDs). Supply the network's HTTP RPC via `VERDIKTA_MODEL_RPC` in the
adapter. Run sync for each class with separate report filenames.

Set VERDIKTA_MODEL_POLICY to the same absolute policy.json path in both
external-adapter/.env and ai-node/.env.local. For a shared 5555 canary only,
set VERDIKTA_MODEL_TESTNET_RPC in the adapter to a Base Sepolia HTTP endpoint.
Restart both services after the first successful sync. Verify config and a real
request before providing a report to the publisher. No rebuild is needed to
refresh data. The CLI loads the AI Node environment and uses the same managed
transport as actual requests. Honor the deployment's runtime environment when
scheduling it. Schedule sync and report distribution every six hours, alert on
nonzero status and keep the state directory private. Authorizing sync permits
a paid probe for each model and the justifier on each run. No probes run by default.

Charges are reserved conservatively for all counts and iterations, one possible
repair for each call and a final explanation. A failed or timed-out request
keeps its reservation. No automatic refunds. The UTC daily ledger is shared
by processes on one filesystem. Review the provider bill against recorded
usage. A stale lock after a crash requires verifying that no writer remains
before removing that specific lock. The class cap constrains a single evaluation.
Daily exhaustion and unavailable keys can still cause missed assignments.

## Readiness and acceptance

Read the jobs, active state, fees and quorum at one block. Reject a pool or
shortlist smaller than K because seats could repeat. Require K ready jobs, 95%
coverage (one missing job allowed in smaller pools), and no more missing jobs
than K minus M minus one where the deployment allows a spare. This is a worst
case across selection weights. For six polls and four commits, a single absent
job leaves five possible commits even if selected. Two missing jobs consume
the reserve. Outside the isolated canary, require two owners and at least M
ready jobs outside the largest owner. This is a diversity check, not proof of
independence or a guarantee against outages. Recheck when fees or ownership
change. A valid fee ceiling must cover the Kth cheapest ready job. The roster
can change after publication.

If the pool stays too concentrated, use an unused successor class and repeat
the readiness check there. Verify registrations and outstanding agreements
first. Class 133 is already used for stake attestation. No script changes stake,
registrations or contracts.

Run the following checks from the repository root.

```sh
node --test external-adapter/scripts/model-releases/*.test.cjs
(cd ai-node && npm test -- --runInBand rank-and-justify.releases)
(cd e2e && npm test -- --runInBand)
```

For the release gate use the [canary runbook](../release-runbook.md).
The manual model-release L4 scenario requires class 5555, Base Sepolia, the
expected arbiter commit and Common version. Stage the exact jury in
e2e/archives/contract-vuln/manifest.json and a priced explanation model. Require a
matching release hash and both returned juror IDs on every report. Run the
incomplete-jury negative control as well. Do not enable this policy on mainnet
as part of the test.

## Manual scheduling example

Use a scheduler with the same Node version and AI environment as the services.
These examples assume an HTTPS mirror for public JSON and a private state
directory mounted on the same machine as the publishing process. The operator
makes only its signed report accessible to the publisher. Point the publisher's
reports list to the relevant HTTPS mirrors or files. Replace the example paths.

```cron
# Operator. The report changes atomically even when a provider fails a probe.
13 */6 * * * cd "$HOME/verdikta-arbiter-node" && node external-adapter/scripts/model-releases sync "$HOME/model-policy/policy.json" https://example.org/candidate.json "$HOME/reports/128.json"

# Publisher, with MODEL_RPC_URL supplied by the service environment.
0 6 * * * cd "$HOME/verdikta-arbiter" && node external-adapter/scripts/model-releases discover "$HOME/releases/inventory.json"
43 * * * * cd "$HOME/verdikta-arbiter" && node external-adapter/scripts/model-releases publish "$HOME/releases/publisher.json" "$HOME/releases/public/candidate.json" "$HOME/releases/public/active.json"
```

During notice, renew the outgoing release on a separate schedule and keep
publishing it until the incoming release first passes. Do not run two publishers
simultaneously against the same output. Set up delivery of scheduler errors and
report changes to the operator. The publisher must independently review prices
and provider sunset notices. Discovery never authorizes arbitrary paid models.
