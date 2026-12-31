# Upgrading

Upgrade your existing Verdikta Arbiter Node using the automated upgrade script:

```bash
cd verdikta-arbiter/installer
./bin/upgrade-arbiter.sh
```

Flags: `--target-dir DIR` skips the directory prompt; `--answers FILE` or
`--unattended` run without any prompts (see
[Unattended Install](../installation/unattended.md) — unset answers take the
safe defaults: backup yes, job regeneration no, funding no).

This guide follows the real behavior of `installer/bin/upgrade-arbiter.sh` so you can safely upgrade code, configuration, and runtime components without reinstalling from scratch.

## What the upgrade script does

The upgrade process updates:

- AI Node code and dependencies
- External Adapter code and dependencies
- Chainlink node configuration files
- Operator contract project files
- Arbiter management scripts (`start-arbiter.sh`, `stop-arbiter.sh`, `arbiter-status.sh`)
- Registration helper scripts (`register-oracle.sh`, `unregister-oracle.sh`) when available

It also supports:

- Optional API key review/update (OpenAI, Anthropic, Hyperbolic, xAI, optional Infura fallback, Pinata JWT)
- Optional RPC endpoint list updates (HTTP + WS, semicolon-separated)
- Preflight RPC connectivity checks
- Optional backup creation before making changes
- Optional job spec regeneration if template changes are detected
- Optional Chainlink job/key reconfiguration
- Optional Chainlink config regeneration from template
- Optional Chainlink key funding/top-off

## Before you upgrade

Make sure:

- Your node was installed with the standard Verdikta scripts (the upgrade validates expected files in the target directory).
- You have enough free disk space (especially if creating a full backup).
- Docker is running (required for Chainlink container operations).
- Node.js is available (or loadable through NVM), since npm installs run during upgrade.

Recommended:

- Run during a maintenance window if you are serving live traffic.
- Keep a copy of critical files:
  - `~/verdikta-arbiter-node/installer/.env`
  - `~/verdikta-arbiter-node/installer/.api_keys`
  - `~/verdikta-arbiter-node/installer/.contracts`

!!! warning "Moving from the v1 dispatcher to v2: exit v1 first"
    This release commits only in the v2 format: `keccak256(abi.encode(aggId, operator, scores,
    salt))`, a 32-hex salt and a 64-hex reveal. The v1 aggregator checks the first 16 bytes of
    `sha256(abi.encode(operator, scores, salt))` with a 20-hex salt, so every commit an upgraded node
    makes for a v1 request is accepted and can never be revealed, and the v1 keeper scores each one
    as a failed reveal. Before upgrading a node that is still registered with the v1 dispatcher,
    deregister its jobs there (`unregister-oracle.sh` from the release you are running) and let its
    last requests finish; then upgrade and register with v2.

## Run the upgrade

From the repository root:

```bash
cd installer
./bin/upgrade-arbiter.sh
```

The script will ask for a target install directory:

```bash
Enter the target installation directory [~/verdikta-arbiter-node]:
```

If valid, the script inspects current service state and then walks through interactive upgrade options.

## Interactive flow (prompt-by-prompt)

### 1) Optional API key review

Prompt:

```bash
Would you like to review and update your API keys? (y/N):
```

If you choose `y`, the script shows current key status and lets you update/add:

- OpenAI
- Anthropic
- Hyperbolic
- xAI
- OpenRouter (optional gateway for providers without a native key)
- Infura (optional fallback only)
- Pinata JWT

Keys are saved to both:

- `<install-dir>/installer/.api_keys`
- `installer/.api_keys` (in the source repo installer folder)

Provider keys belong in `<install-dir>/installer/.api_keys`. Whether or not you
review them, every upgrade writes the provider keys (OpenAI, Anthropic,
Hyperbolic, xAI, OpenRouter) from that file into `ai-node/.env.local`:

- A key with a value in `.api_keys` replaces the one in `.env.local`. The value
  is written as it is, `/`, `&` and `\` included.
- A key that `.api_keys` leaves empty leaves `.env.local` as it is. If
  `.env.local` has a value for it, the key is kept, and the upgrade warns
  `<KEY> is set in ai-node/.env.local but not in installer/.api_keys. Kept.`
  without printing the value. Add the key to `.api_keys`, or, to remove it,
  delete its line from `.env.local`. Releases before this change cleared such a key.
- A key you remove in the review (blank at "blank to remove") is removed from
  `.env.local` too.

`.env.local` is read as the AI Node reads it (dotenv's rules: quotes, a
trailing `# comment`, `export`), with `python3`. If it cannot be read, it is
left as it is, and the upgrade says so.

If `.env.local` cannot be written, the upgrade carries on, the AI Node keeps
the keys it had, key validation and provider routing are skipped (they rewrite
`.env.local` too), and the upgrade ends with `API KEYS FAILED:` and exit 3.

A node that serves code-review claims needs `OPENROUTER_API_KEY`: the
code-standard panel has an OpenRouter juror. See
[The code-review sandbox](code-review-sandbox.md#provider-keys).

### 2) Optional RPC endpoint updates

Prompt:

```bash
Would you like to update your RPC endpoint lists? (y/N):
```

If you choose `y`, the script requests:

- HTTP RPC URLs (semicolon-separated)
- WS RPC URLs (semicolon-separated)

For example:

```bash
Enter HTTP RPC URLs (semicolon-separated): https://rpc-a...;https://rpc-b...
Enter WS RPC URLs (semicolon-separated): wss://rpc-a...;wss://rpc-b...
```

Then it asks you to choose the default HTTP RPC from your list for Hardhat use.

### 3) Preflight RPC connectivity check

The script validates each configured HTTP/WS endpoint.

- If all pass: upgrade continues.
- If some fail: you can still continue by confirming:

```bash
Continue upgrade anyway? (y/N):
```

### 4) Upgrade confirmation and service stop

You will see the components to be upgraded and confirm:

```bash
Do you want to proceed with the upgrade? (Y/n):
```

If arbiter services are running, they are stopped automatically before file replacement.

### 5) Backup decision

Prompt:

```bash
Would you like to create a backup before upgrading? (Recommended for production) (Y/n):
```

If accepted, a full directory backup is created with timestamp suffix:

`<install-dir>_backup_YYYYMMDD-HHMMSS`

## Job template and Chainlink behavior

### Job template change detection

A running Chainlink job keeps the tasks it was created with, so a changed
`chainlink-node/basicJobSpec` reaches no node by itself. After the restart the upgrade
measures each live job against the job this release wants and replaces a stale one **under
its own job id** (`job-template.cjs`: `PUT /v2/jobs/:id`, the old spec saved 0600 under
`chainlink-node/jobs/replaced/` and put back if the node does not show the new one).
Nothing happens on chain: registration, stake and reputation stay. It is not asked, because
the adapter answers only a job that sends its service credential.

Until late November 2026 a changed template meant new jobs with new ids: a deregistration,
a re-registration and each job's reputation, and an unattended upgrade was refused without
`VA_UPGRADE_REGENERATE_JOBS=y`. That path is still there for whoever asks (the question
defaults to no, attended and unattended); a node whose jobs are registered on separate
classes (`REGISTRATION_SPLIT`) cannot take it and is told so before anything is stopped. If
you do ask for it and an aggregator registration exists, it unregisters, regenerates the
jobs (`configure-node.sh`) and re-registers; a failure there ends the upgrade on exit 3
with `JOB REGENERATION FAILED:` naming the step, the services restarted.

If the in-place update does not land, the upgrade finishes and exits 3 with
`JOB UPDATE FAILED:` on the last line. A job that was not replaced answers nothing, so act
on it:

```bash
node ~/verdikta-arbiter-node/job-template.cjs check   # 0 this release's, 1 stale (each named), 2 could not measure
node ~/verdikta-arbiter-node/job-template.cjs apply   # replace stale jobs under their own ids
```

The upgrade synchronizes separate EA/AI credentials. See
[service authentication](../../../docs/development/service-authentication.md)
for credential rotation (a rotated credential makes every job stale: `apply` again),
network restrictions and the class-5555 deployment checks.

With the v2 dispatcher a job id is an arbiter key, which is why the in-place update matters
more there: regenerating would exit the registered keys (their stake locked for the 2-day
unbonding period), need a second stake for the new ids and reset their scores. A registered
v2 node that asks for regeneration is refused before anything is stopped. To regenerate
anyway, exit first (`unregister-oracle.sh`, then again after the unbonding period to complete
the exit), then upgrade, then register the new ids with `register-oracle.sh`. Pending commits
survive the restart: the adapter keeps them on disk, in `<install-dir>/commit-store/`. The
health jobs are separate cron jobs and are created or updated by `apply-health-jobs.sh`
after the restart; the in-place update does not touch them.

### Job timeouts (840 s)

A code-review (stake attestation) evaluation runs up to 780 s behind the bridge, so three
limits must allow it: each job's `maxTaskDuration` and bridge `timeout`, and the node's
`[JobPipeline] MaxRunDuration` (Chainlink 2.23.0's default of 10 minutes ends a run at 600 s).
A running job keeps the values it was created with, and the node reads `config.toml` when it
starts, so a new template reaches neither by itself. The upgrade therefore:

1. Sets `MaxRunDuration` in `~/.chainlink-<network>/config.toml`, that one key, before it
   restarts the arbiter. The old file is kept as `config.toml.backup.<time>`. This comes
   before the [Chainlink config regeneration](#chainlink-config-regeneration): the template
   sets the same `MaxRunDuration = "15m"`, so a yes there keeps it and a no leaves it as set.
2. After the restart, measures each live job and the node's effective config, on every
   upgrade: one you declined is asked about again next time.
3. Replaces each stale job with `PUT /v2/jobs/:id`, **keeping its job id**: nothing happens
   on-chain and no stake moves. Only the two timeouts change. The old specs are saved under
   `<install-dir>/chainlink-node/jobs/before-840s/`. A job that does not come back as it was
   sent is put back. The job's run history in the Chainlink UI goes with the old job; the
   logs are untouched.

The question is `VA_UPGRADE_JOB_TIMEOUTS`, default yes, unattended too. If the change cannot
be applied, or cannot be measured, the upgrade still finishes and exits 3 with
`JOB TIMEOUTS FAILED:`. A no keeps the jobs' old limits; the regeneration still brings the
template's `MaxRunDuration` unless you decline that too.

To check or do it by hand:

```bash
<install-dir>/apply-job-timeouts.sh --check     # 0 fine, 1 stale, 2 could not measure
<install-dir>/apply-job-timeouts.sh --config ~/.chainlink-<network>/config.toml   # then restart the arbiter
<install-dir>/apply-job-timeouts.sh --apply
```

A replaced job answers again a request it answered just before: Chainlink's record of the
log it consumed goes with the old job, and its log broadcaster still holds the log, up to the
chain's finality depth back. That costs one evaluation and a commit that reverts, and nothing
changes on-chain. Right after the upgrade's restart that window is short. If you run
`--apply` by hand on a busy node, pick a quiet moment.

**What it changes for a text-mode request:** only the ceiling. The EA's and AI Node's own
limits are the same (`AI_TIMEOUT`, `REQUEST_TIMEOUT_MS`, and the EA's retries). The one thing
that moves is that an evaluation the bridge used to abandon at 300 s may now answer, up to
840 s. A commit after its round closed reverts with `AggregationComplete`, which costs that
oracle's key the gas; one inside a round nobody has finalized is accepted.

### Optional job/key reconfiguration

If jobs were not already regenerated due to template changes, the script can still optionally re-run full job/key configuration.

Use this when you want to change arbiter count or refresh job/key setup. It replaces every job id,
so on a node registered with the v2 dispatcher it is refused (as above): exit the jobs and complete
the exit first.

### Health jobs (v2 dispatcher)

The v2 keeper sends health calls that each registered job must answer within 60 s, or it is frozen
(not selectable) until it answers. One Chainlink cron job per registered job answers them
(`chainlink-node/healthJobSpec`). After its restart the upgrade runs
`apply-health-jobs.sh --apply`, which creates the missing ones and replaces stale ones. No question
is asked: a health job has no on-chain identity. A failure ends the upgrade with exit 3 and
`HEALTH JOBS FAILED:`. Each job's hash chain is in `<install-dir>/health-chains/`: back it up with
the node's keys.

### Commit store

Between a commit and its reveal the External Adapter holds the commit's salt and result. They are
kept on disk, one 0600 file per commit in `<install-dir>/commit-store/` (directory 0700), written
and fsynced before the commit is answered and loaded when the adapter starts, so a restart or an
upgrade between a commit and its reveal no longer loses the reveal (with the v2 dispatcher, a
failed reveal costs 500 points and a 24-hour block, and repeats a ban), **provided the adapter is
back before the reveal request reaches it**. The upgrade stops the Chainlink node too and starts it
after the adapter, so the node picks up the requests it missed once the adapter answers. Restarting
the adapter alone while the Chainlink node runs (`external-adapter/stop.sh && start.sh`, or a crash) is
different: the reveal request comes as soon as the round is promoted, seconds after the commits on
Base, and one that reaches a stopped adapter fails its Chainlink run. The job does not retry it, and
the reveal is lost all the same. So restart the adapter alone only when no reveal is pending:

```bash
cd <install-dir>/external-adapter && node scripts/pending-reveals.js   # exit 0: none pending
```

It lists the commits of the last 15 minutes that have no reveal yet (`--within-minutes 60` for
rounds with an hour's timeout). The upgrade runs the same check before it stops the node and waits
up to 5 minutes (`VERDIKTA_UPGRADE_REVEAL_WAIT`, seconds; `0` does not wait) for the list to empty.
If commits still wait after that it asks whether to go on (interactive default: no, nothing is
changed and the node keeps running; unattended: `VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS`, default
`y`, because a node with steady traffic always has a commit younger than the window). An
installation from before this check has no script to run, and its first upgrade does not wait.
The node keeps taking new requests during the wait: the adapter has no mode that refuses new
commits while it still serves reveals, so on a busy node the list does not empty however long the
wait is, and the upgrade says so when the wait ends. Pick a quiet hour instead of a longer wait.
A commit that was not promoted is never revealed and stays on the
list until the window passes; the list holds no salt or result. Records expire 3 days after
their commit and are removed every 15 minutes. The upgrade does not touch the directory. Set
`COMMIT_STORE_DIR` in `external-adapter/.env` to keep it elsewhere (move the files with it while
the adapter is stopped). Before this release the store was in memory only (`USE_FILE = false`).

### Stake and replaced jobs

Both paths above give every job a new ID, and with the v2 dispatcher each registered job ID is an
arbiter key with its own stake. A node that `installer/.contracts` records as registered is
refused, as above. A node whose file records an aggregator but says it is not registered is
checked first: the upgrade asks the dispatcher for **every job ID it holds for your operator
contract** (from its `ArbiterRegistered` events), not only the ones written in
`installer/.contracts`, requests the exit of any that is still registered, and then checks that
none is left selectable. If that fails, or a job ID is still selectable afterwards, the jobs are
**not** replaced: the node keeps its jobs, the upgrade finishes, and one of its last lines starts
with `RECONFIGURE FAILED:` (the count change) or `JOB REGENERATION FAILED:` (the template path),
exit code 3. Run the same upgrade again once the cause is fixed. An exit requested this way
returns its stake only after the unbonding period (2 days by default): run
`unregister-oracle.sh --all-registered` again then to complete it.

On the v1 dispatcher (November 2026) only the job IDs in `installer/.contracts` were deregistered,
and "not registered" for all of them counted as success: a node whose file no longer named its
registered job was reconfigured anyway, and the old job ID stayed on the dispatcher with its stake
and no node behind it. On v2 such a job ID would also still be drawn into juries. To find and exit
every job ID of the operator contract:

```bash
~/verdikta-arbiter-node/unregister-oracle.sh --all-registered
```

That exits every job ID of the operator contract, including the ones the node runs; register the
node's jobs again afterwards with `register-oracle.sh`. To exit one job ID and leave the rest
registered, call the script behind it with that ID only (aggregator address: `docs/deployments.md`):

```bash
cd ~/verdikta-arbiter-node/arbiter-operator
HARDHAT_NETWORK=base_mainnet node scripts/unregister-oracle-cl.js \
  --aggregator <aggregator> --oracle <your operator contract> --jobids "<the 32-character job id>"
```

Run without `--all-registered`, both name any other job ID the dispatcher holds for the operator
contract and leave it alone. When the RPC limits the block range of a log query, add
`--from-block <the keeper's deployment block>` to the second command.

## Chainlink config regeneration

Every setting checked in to `chainlink-node/config_template.toml` is meant to
reach every node, so the upgrade applies the template to your `config.toml` by
default (**yes**, unattended too: `VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG`).
Until November 2026 the default was no, and nodes kept whatever their install
wrote: one whose config dated from May was still missing the July 2026 finality fix
below and stopped sending transactions.

What changes is only what the template changed. The new file is the template
filled with **your node's own values**:

- your RPC endpoints (`[[EVM.Nodes]]`) stay as they are, unless you changed the
  RPCs earlier in the same upgrade, in which case `installer/.env`'s lists go in;
- `ChainID`, `TipCapDefault` and `FeeCapDefault` stay as they are;
- a setting the template does not mention is yours and stays where it is. The
  only exceptions would be settings the template dropped on purpose (none
  today).

Before anything is written, the upgrade lists the changes setting by setting
(URLs cut to their host) and asks:

```text
  [[EVM]] NoNewFinalizedHeadsThreshold: added "0s"
  [EVM.NodePool] NewHeadsPollInterval: "30s" -> "8s"
  [[EVM]] FinalityDepth: 5 -> 10
  [EVM.NodePool] SyncThreshold: 10 -> 100
  [EVM.NodePool] FinalizedBlockPollInterval: added "60s"
```

The last three template changes are the November 2026 RPC cost settings. Base
has produced a block every 200 ms since 2026-11-05, and a Chainlink node's RPC
use, which does not depend on how many arbiters or requests it serves, went
from about 136,000 to about 525,000 calls a day to its first provider.
`FinalityDepth = 10` brings that to about 215,000 with no change in how fast
jobs start. `SyncThreshold = 100` stops your second provider being marked out
of sync several hundred times a day, and `FinalizedBlockPollInterval = "60s"`
removes a poll nothing uses. To see your own node's rate, run this twice an
hour apart and subtract:

```bash
curl -s http://127.0.0.1:6688/metrics | grep '^evm_pool_rpc_node_calls_total'
```

Chainlink's own `node validate` then checks the new file (a throwaway container
from your node's image, no network, your config directory mounted read-only),
and a rejected file is never written. A timestamped backup is kept next to
`config.toml`. Chainlink is stopped at that point of the upgrade, so it starts
on the new file when the arbiter is restarted.

Outside an upgrade, the same tool (installed in the install root):

```bash
~/verdikta-arbiter-node/regenerate-chainlink-config.sh --check   # 0 matches, 1 lists what would change
~/verdikta-arbiter-node/regenerate-chainlink-config.sh --apply   # validates, backs up, restarts a running Chainlink
```

`--apply` restarts a running Chainlink (about a minute) and, if it does not stay
up on the new file, puts the backup back and starts it again. The doctor reports
`cfg.chainlink_template` when template settings are not yet on the node.

### The template the installed tools compare with

The installed tool, the doctor's `cfg.chainlink_template` (it runs that tool) and
the installed `update-rpc-endpoints.sh` (it writes `config.toml` from a template)
all read the install's own copy,
`<install-dir>/chainlink-node/config_template.toml`. Every upgrade replaces that
copy with the checked-in one.

Upgrades before late November 2026 did not: they put the install's old copy
back, so a node last upgraded before then still compares with the template of
its first installation. There the installed `--check` and the doctor can be wrong
both ways. They can list a change that would undo a newer setting (on the testnet
canaries: `[EVM.NodePool] SyncThreshold: 100 -> 10`, with `FinalityDepth` shown as
"this node's own"), or report that nothing is missing when settings are. To tell
which copy a node has:

```bash
cmp <checkout>/chainlink-node/config_template.toml ~/verdikta-arbiter-node/chainlink-node/config_template.toml
```

If they differ, until the node's next upgrade:

- do not run the installed `regenerate-chainlink-config.sh --apply`, and do not
  act on the doctor's `cfg.chainlink_template` line;
- do not run the installed `update-rpc-endpoints.sh`: it would write `config.toml`
  from the old template and drop every setting added since. (With a template from
  before February 2026 it stops with "config_template.toml not found" instead.)
  Change the RPCs through the upgrade, which asks;
- read the node with the checkout's script, which uses the checked-in template:
  `installer/util/regenerate-chainlink-config.sh --check --target-dir ~/verdikta-arbiter-node`.

The next upgrade repairs the copy; nothing else is needed.

**Verdikta agents** show the owner this list before they upgrade a node: they
run `installer/util/regenerate-chainlink-config.sh --check --target-dir <install>`
from the checkout they upgrade from, and answer
`VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG` with the owner's decision.

### Finality settings (asked even when you keep your config)

Configs written before July 2026 lack two settings the template has carried
since then:

```toml
[[EVM]]
NoNewFinalizedHeadsThreshold = '0s'

[EVM.NodePool]
EnforceRepeatableRead = false
```

Without them, a stalled or regressing Base `finalized` tag marks every RPC out
of sync at once: Chainlink logs "No live RPC nodes available", the doctor
reports `txm.no_live_rpc_nodes` CRIT, and commit/reveal transactions cannot be
sent although the RPC provider itself is healthy.

The regeneration above adds them with the rest of the template. If you decline
it (or it cannot run), the upgrade still checks for both and adds just those
lines to your existing `config.toml` (`apply-chainlink-finality-tolerance.sh`;
validated the same way, backup kept, nothing else in the file changes).
Default **yes**, unattended too (`VA_UPGRADE_CHAINLINK_FINALITY`). Outside an
upgrade:

```bash
~/verdikta-arbiter-node/apply-chainlink-finality-tolerance.sh --check   # 0 in place, 1 missing
~/verdikta-arbiter-node/apply-chainlink-finality-tolerance.sh --apply   # adds them, restarts a running Chainlink
```

## Dependency updates and model synchronization

During upgrade, the script:

- runs `npm install` in AI Node and External Adapter
- updates `@verdikta/common` (with version handling via `VERDIKTA_COMMON_VERSION`);
  a component whose `package.json` pins one exact release (the stake-attestation
  prerelease, for example) keeps it whatever `VERDIKTA_COMMON_VERSION` says
  (`installer/util/common-pin.js`)
- checks that the AI Node, the External Adapter and the Code Runner pin, and have installed, one
  `@verdikta/common` release (`common-pin.js --agree <install-dir>`). A mismatch is a **failed
  upgrade and the node is not started**: fix it in place (`npm install` in the component named,
  `npm ci --omit=dev` for the Code Runner) and run the upgrade again, or restore the backup with
  the steps printed. `VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1` lets the upgrade go on with a
  warning, for an emergency only
- makes the Chainlink credential files (`~/.chainlink-<net>/secrets.toml`, `.api`) private to you
  and the Chainlink container (0600 plus an ACL entry for uid 14933), as a fresh install does.
  Where that is not possible (no `setfacl`: install the `acl` package; a file system without ACLs;
  a rootless or user-namespaced Docker) they stay 0644, readable by every user of the host, and
  the summary and the doctor (`sec.credential_files`) say so. Do not `chmod 600` these files
  afterwards: that clears the ACL mask and the container cannot read them at its next start
  (repair: `bash <install-dir>/installer/lib/private-files.sh apply ~/.chainlink-<net>`)
- can auto-integrate ClassID model pool updates into AI Node config
- can check/download missing Ollama models (optional)

## A request with a failed juror gets no answer

Since 2026-11 the AI Node answers a request only when every model of its jury
answered. If one juror times out, gives a reply that cannot be read, or fails at
its provider (a rejected API key, an account at its usage limit, a model the
provider no longer has), the request fails, the External Adapter commits
nothing, and the Chainlink run is errored with
`Insufficient successful models: 1/2 (minimum required: 2)`. Before, the node
committed the scores of the jurors that did answer as the jury's: on a two-model
jury, one model's verdict.

For an operator:

- **Since 2026-12-31 one juror is enough by default** (owner decision): what
  follows describes a node set to `MIN_SUCCESSFUL_MODELS_PERCENT=1`, the default
  from 2026-11 until then.
- **A provider key that is rejected or exhausted now costs every request whose
  jury names that provider**, where it used to be answered by half a jury. Not
  committing is not neutral: a round that times out applies the aggregator's
  timeliness penalty to every polled oracle that did not commit
  (`docs/development/stake-attestation-design.md`, section 12). Fix the key: the
  doctor's `ai.provider_auth` and the watchdog's alert name the provider.
- **An errored run with that message is not a fault of the node** when the
  cause is the request (its jury names a model that no longer exists) or a
  single slow answer.
- **`MIN_SUCCESSFUL_MODELS_PERCENT`** in `ai-node/.env.local` is the setting:
  unset, one juror is enough; `1` requires every juror; `0.5` is the rule before
  2026-11 (no rebuild; restart the AI Node). An answer from part of a jury can differ from the answers of arbiters
  that ran all of it. No installer step sets it. Reference:
  `ai-node/API_RESPONSE_SPECIFICATION.md`, "Configuration".

## AI Node production build

The AI Node runs as a production Next.js build (`next build` once, then
`next start`) rather than under `next dev`. It starts in seconds instead of
compiling on the first request, and uses about 100 MB of RAM instead of the
600 MB or more `next dev` holds.

- **Install and upgrade build it** after the last change to the AI Node's code
  and dependencies (`npm install`, the `@verdikta/common` update, the ClassID
  `models.ts` sync), while the node is stopped. The output is in `ai-node/.next`.
- **`ai-node/start.sh` rebuilds only when needed.** The build is stamped with a
  fingerprint of the sources, dependencies and Node version; if any changed
  since (for example after `update-classid-data.sh` or a hand edit), the next
  start rebuilds first. `start-arbiter.sh` waits for that build.
- **Runtime settings need only a restart.** `.env.local` (API keys,
  `JUSTIFIER_MODEL`, `LOG_LEVEL`, `AI_GATEWAY`) is read when the server starts,
  not compiled in, so `update-justifier-model.sh` and key changes do not rebuild.
- **If a build fails**, `start.sh` falls back to `next dev` so the arbiter keeps
  answering. `arbiter-status.sh` shows the mode, and `arbiter-doctor.sh` warns
  with `svc.ai_node_mode` until a build succeeds; the build output is in the
  newest `ai-node/logs/ai-node_*.log`. Every start retries the build. To retry by
  hand:

  ```bash
  ~/verdikta-arbiter-node/ai-node/stop.sh
  ~/verdikta-arbiter-node/ai-node/build.sh && ~/verdikta-arbiter-node/ai-node/start.sh
  ```

- **To run `next dev` on purpose**, create `ai-node/.use-next-dev` (kept across
  upgrades) or start with `AI_NODE_MODE=dev`, and restart the AI Node. Delete the
  file to go back; the next start rebuilds.

**Build time and memory.** `next build` peaks at about 1.2 GB of RAM and takes
roughly 20–40 s on fast cores, so expect a few minutes on a small shared-vCPU
VPS. With less than ~1.5 GB of free memory plus swap the kernel kills it (at
1 GB without swap it always fails); the doctor then reports `dev-fallback`.
Add swap before upgrading such a machine:

```bash
sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

During an upgrade the AI Node is down for the build on top of the usual
dependency installs; schedule upgrades of a mainnet node accordingly.

## Optional Chainlink key funding

At the end of upgrade, you can top off Chainlink keys:

```bash
Would you like to fund or top off your Chainlink keys now? (y/N):
```

Funding supports:

- recommended amount per key
- custom amount
- skip

## Restart behavior

After successful upgrade:

- If services were running before: script asks to restart them.
- If services were not running before: script asks whether to start now.

It waits for startup and performs basic port checks:

- AI Node: `3000`
- External Adapter: `8080`
- Chainlink UI/API: `6688`

## Start at boot

Installs made before October 2026 do not survive a host reboot: the
`chainlink` and `cl-postgres` containers have Docker's default restart policy
(`no`) and the AI Node and External Adapter are plain background processes, so
a provider reboot leaves the node down until someone runs `start-arbiter.sh`
(the 2026-10-18 Contabo reboots cost one mainnet node 15 hours). The upgrade
checks this and offers to fix it in place (`VA_INSTALL_BOOT_SERVICE`, default
`y`; needs sudo, passwordless when unattended): `docker update --restart
unless-stopped` on both containers plus the systemd unit
`verdikta-arbiter.service`, which runs the install's `start-arbiter.sh` after
Docker and the network are up. Nothing else changes: `stop-arbiter.sh` still
stops the node and nothing restarts it until the next `start-arbiter.sh` or
boot. Turn it off with `<install-dir>/arbiter-boot-service.sh disable`, check
it with `arbiter-boot-service.sh status` or the `svc.boot_start` line of
`arbiter-doctor.sh`. See [Service Management](../management/index.md#start-at-boot).

While an upgrade has the node stopped, the watchdog reports `arbiter STOPPED
by operator (stop-arbiter.sh)` and does not self-heal; `start-arbiter.sh`
clears that state.

## Closing the exposed ports

A read-only port review on 2026-10-21 found the Chainlink database (5432), the
Chainlink UI/API (6688), the AI Node (3000) and the External Adapter (8080)
reachable from the internet on the hosts it checked: the installer published them
on every interface, no firewall was active, the database was under constant
password guessing, and the AI Node and adapter have no authentication in front of
the operator's LLM keys. Installs made before this change are affected; new
installs publish nothing but the adapter (see below).

The upgrade checks this and offers the fix in place. **It is your choice and it
is opt-in when unattended**: interactive upgrades default to yes,
unattended upgrades (`--unattended`, `--answers`) default to **no** unless you
set `VA_UPGRADE_HARDEN_PORTS=y`, so an unattended upgrade never changes a node's
networking by itself.

```bash
# interactive: answer the prompt "Close these ports to the internet (needs sudo)?"
installer/bin/upgrade-arbiter.sh

# unattended, opting in (passwordless sudo needed):
VA_UPGRADE_HARDEN_PORTS=y installer/bin/upgrade-arbiter.sh --unattended
# ... or put VA_UPGRADE_HARDEN_PORTS="y" in the --answers file
```

What it does (`<install-dir>/arbiter-firewall.sh enable`):

- adds iptables rules, IPv4 and IPv6, that **drop** 5432, 6688, 3000 and 8080 on
  the **public network interface only** (found with `ip route get`, never
  hard-coded). Chainlink to the database, Chainlink to the adapter (the bridge
  URL is the host's own address) and the adapter to the AI Node arrive on
  `docker0`, `br-*` or `lo`, not on the public interface, so they keep working.
  SSH is not touched;
- keeps them across reboots with a systemd oneshot unit,
  `verdikta-arbiter-firewall.service`, ordered after Docker (and after
  `verdikta-sandbox.service` where that exists). The unit contains plain
  `iptables` lines; nothing from your install directory runs as root;
- makes the AI Node listen on `127.0.0.1` from its next start (a marker file,
  `<install-dir>/.ai-node-loopback`, that `ai-node/start.sh` reads, so reboots
  and the start-at-boot unit honour it) and points the adapter's default
  `AI_NODE_URL` at `http://127.0.0.1:3000`. The upgrade restarts the arbiter
  anyway, so no extra restart is needed. If the adapter's `AI_NODE_URL` names
  any other address, the bind is left alone (a loopback-only AI Node would no
  longer answer it) and you are told;
- first checks where Chainlink calls the adapter: the `verdikta-ai` bridge URL,
  read from Chainlink's database, must name an address of this machine (the
  usual case: the host's own public IP, which is local delivery on a Docker
  bridge). If it names something else (a load balancer, a NAT'd floating IP) the
  call would leave through the public interface and the `8080` rule would cut
  Chainlink off, so `enable` refuses (`--ignore-bridge-check` overrides). After
  the upgrade has restarted the arbiter it probes the bridge from inside the
  `chainlink` container and tells you loudly, with the undo command, if that
  fails. Run it yourself with `arbiter-firewall.sh check-bridge --probe`.

**Reaching the Chainlink UI afterwards** (it is the operator's admin plane, so it
is no longer on the internet): open an SSH tunnel from your machine and browse
`http://localhost:6688`:

```bash
ssh -L 6688:127.0.0.1:6688 <user>@<arbiter-host>
```

Check or undo it any time:

```bash
~/verdikta-arbiter-node/arbiter-firewall.sh status            # exit 0 = closed; --quiet for scripts
sudo ~/verdikta-arbiter-node/arbiter-firewall.sh disable      # remove the rules, the unit and the AI Node marker
~/verdikta-arbiter-node/arbiter-firewall.sh enable --print-rules   # show the exact iptables commands, change nothing
```

`arbiter-doctor.sh` (`svc.public_ports`) and `arbiter-status.sh` report the
state. The doctor cannot test the host's *external* reachability from inside the
host, so it checks bind addresses and the rules and tells you to confirm from
another machine: `nc -z -w5 <public-ip> 5432` (and 6688, 3000, 8080) should
time out while `nc -z -w5 <public-ip> 22` connects.

Notes:

- A host with a second, private network interface (for example a DigitalOcean
  VPC `eth1`) keeps those ports open on it; add `--interface eth0 --interface
  eth1` to `enable` to close it too. A later plain `enable` (the upgrade offers
  one whenever `status` is not clean) keeps the interfaces of the installed
  unit; to shrink the set, `disable` first.
- If Docker publishes a port on a public address but has no `DOCKER-USER` chain
  (Docker on its nftables backend, or started after the unit ran), the rules
  cannot hold it: `enable` and `status` say so and exit 1 instead of reporting
  "closed". Start Docker and re-run `enable`, or close the port in your
  provider's firewall.
- The rules do not stop a machine **on the same host** from calling the ports,
  and the adapter and AI Node still have no authentication of their own.
  A provider firewall (allow SSH only) is the best additional layer where one
  is available.
- There is a short window after a reboot between Docker starting the containers
  and the unit adding the rules (seconds).

### Publishing the Chainlink UI on loopback (optional second layer)

Docker fixes published ports when a container is created, so older installs keep
`-p 6688:6688`. The upgrade offers, as a **separate question**
(`VA_UPGRADE_BIND_CHAINLINK_LOCAL`, default **no** both interactively and
unattended because it restarts Chainlink), to recreate the `chainlink` container
with `-p 127.0.0.1:6688:6688`. It is asked **after** the arbiter has been
restarted, because the recreate only works on a running container: that is what
lets it start the replacement and see it answer before the old container is
removed. The replacement is created first from the old container's settings
(image, `/chainlink` mount, restart policy, log options, network, command), the
old container is only then stopped (30 s grace), and the old one is restored if
the new one does not start or exits. Expect about a minute of Chainlink
downtime. It refuses and changes nothing when the container is stopped or has
settings it would drop. Run it yourself with
`<install-dir>/apply-chainlink-loopback.sh --apply`; `--check` reports, and
`--revert` publishes on all interfaces again.

### What this does not change

- **The database container is never recreated by an upgrade.** `cl-postgres`
  sits on an anonymous Docker data volume; recreating it without that volume
  would start Chainlink against an empty database. On existing installs the
  firewall is therefore the control for 5432. Fresh installs create it without
  a host port and Chainlink reaches it as `cl-postgres:5432` over
  `verdikta-network`. Never publish 5432 on `127.0.0.1` only while
  `secrets.toml` says `host.docker.internal:5432`: that name is the `docker0`
  gateway, not loopback, and Chainlink would lose its database.
- **The External Adapter (8080) keeps listening on all interfaces**: the
  Chainlink container calls it through the host's own address. An optional
  `HOST` variable in `external-adapter/.env` can bind one specific address; the
  wildcard values (`0.0.0.0`, `::`, empty or unset, which is what the installer
  has always written) keep today's behaviour exactly. The firewall is what
  protects 8080. There is no adapter authentication yet.
- A Postgres password that may already have been guessed is not rotated. Check
  `docker exec cl-postgres psql -U postgres -c '\du'` and
  `select client_addr, usename, state from pg_stat_activity`.

### New installs

`install.sh` creates `cl-postgres` without a host port, points `secrets.toml` at
`cl-postgres:5432`, publishes the Chainlink UI on `127.0.0.1`, binds the AI Node
to loopback (including the throwaway AI Node that install phases 3 and 4 start for
their tests) and offers `arbiter-firewall.sh enable` for the one port that must
stay reachable through the host's address, the adapter (`VA_INSTALL_FIREWALL`,
default `y`).

## Rollback and failure recovery

If upgrade fails after the process starts, the script prints guidance and references any created backup directory.

A node that was running is started again after a failure, with one exception: when the failure
falls between the copy of the new code and the end of `npm install` in the AI Node and the
adapter, the node is left **stopped**. New source on the old `node_modules` is a combination nobody
released, and its answers would go on chain under your stake. Run the upgrade again, or finish by
hand (`npm install` in `ai-node` and `external-adapter`, then `start-arbiter.sh`), or restore.

To restore from backup manually, keep three directories from the failed installation, not from the
backup: they hold state the node wrote after the backup was made.

- `commit-store/`: the salts of commits that wait for their reveal. An older copy loses them, and
  each lost reveal is a penalty and a 24-hour block.
- `health-chains/`: which health jobs are registered on chain.
- `code-runner-state/`: the code runner's state and maintenance lock.

```bash
<install-dir>/stop-arbiter.sh
mv <install-dir> <install-dir>.failed
cp -a <backup-dir> <install-dir>
for d in commit-store health-chains code-runner-state; do
  if [ -e <install-dir>.failed/$d ]; then rm -rf <install-dir>/$d; cp -a <install-dir>.failed/$d <install-dir>/$d; fi
done
```

Then start services again, and remove `<install-dir>.failed` once the node is healthy:

```bash
<install-dir>/start-arbiter.sh
```

## Post-upgrade verification

Run:

```bash
cd ~/verdikta-arbiter-node
./arbiter-status.sh
```

Then verify:

1. AI Node healthy on `http://localhost:3000`, with `Mode: production build (next start)`
2. External Adapter reachable on `http://localhost:8080`
3. Chainlink UI reachable on `http://localhost:6688`
4. Expected jobs and keys still present in Chainlink
5. `installer/.contracts` reflects your intended arbiter/job configuration

## Common upgrade tips

- Prefer creating a backup for production upgrades.
- Keep multiple RPC endpoints configured for resilience.
- If RPCs are changed, allow Chainlink config/job regeneration when prompted.
- A registered node cannot regenerate its jobs or change its arbiter count in an upgrade (new job ids are new keys in v2); exit first.
- If you skip optional model downloads, you can pull Ollama models later.

### An operator contract from before request authorization

An ArbiterOperator deployed before 2026-11-19 accepts a request from any address, and it
is not a proxy: the check that refuses an unapproved requester cannot be added to it.
**You do not have to replace it to upgrade.** The upgrade reads which contract the node has
before it stops anything and, on an old one, goes on: after the restart each job is
replaced under its own job id by one that asks the ReputationKeeper whether the requester
is approved before it calls the adapter. Nothing happens on chain. `arbiter-doctor.sh` then
shows `op.request_authorization` as WARN.

Replacing the contract is a separate step, yours to schedule:

```bash
cd ~/verdikta-arbiter                            # this checkout
installer/bin/migrate-operator.sh --check        # reads the chain and the node; sends nothing
installer/bin/migrate-operator.sh                # unattended: --unattended with VA_MIGRATE_OPERATOR=y
```

It deregisters the node's jobs, waits out rounds in flight, deploys the new contract,
carries the node's keys over, points the node at it, moves each job under its own id,
registers the same job ids on the same classes at the same fee, and verifies the result.
Run it again after a failure: it continues from where it stopped, and says how to go back.

- **Cost:** gas for one deployment and two transactions per job. The stake comes back and
  goes in again. The node answers nothing while it runs; the wait for rounds in flight alone
  is six minutes.
- **Reputation:** a registration is on (operator contract, job id). The job ids are kept,
  the contract is new, so each job starts with a new job's reputation. On mainnet, weigh
  that; on testnet it does not matter.
- **Class 5555** is reserved for the release canaries. Keep the classes you have.

The full account is in
[the request-authorization notes](../../../docs/development/request-authorization.md).
