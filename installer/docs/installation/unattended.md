# Unattended Installation and Upgrade

The installer and the upgrade script can run with no keyboard at all. Every
question they would ask is answered from a small **answers file** (or from
`VA_*` environment variables), which is what lets a deployment tool, a CI job,
or a [Verdikta agent](https://github.com/verdikta/verdikta-agents) install and
maintain arbiters over SSH.

Interactive runs are unchanged: without `--answers` / `--unattended` the
scripts prompt exactly as before.

## Quick start

```bash
git clone https://github.com/verdikta/verdikta-arbiter.git
cd verdikta-arbiter/installer

cp config/unattended.env.example ~/arbiter-answers.env
chmod 600 ~/arbiter-answers.env
$EDITOR ~/arbiter-answers.env          # at minimum: VA_PRIVATE_KEY + RPC endpoints

./bin/install.sh --answers ~/arbiter-answers.env
```

The answers are validated **before** anything is installed
(`installer/bin/validate-answers.sh`); a missing or malformed value stops the
run with the key name to fix. Delete the answers file when the run finishes —
it holds your private key and API keys.

Upgrades work the same way, and unset keys take the safe defaults (no job
regeneration, no funding):

```bash
cd verdikta-arbiter && git pull
./installer/bin/upgrade-arbiter.sh --answers ~/arbiter-answers.env
# or, with no file at all:
./installer/bin/upgrade-arbiter.sh --unattended --target-dir ~/verdikta-arbiter-node
```

## How it works

* `installer/lib/prompts.sh` provides `ask_yes_no`, `prompt_value` and
  `prompt_secret`. Interactively they behave like the `read` loops they
  replaced. When `VERDIKTA_UNATTENDED=1` is exported they never touch stdin:
  each question is answered from its `VA_*` key, else from the default the
  call site declares, else the run **fails fast** (exit code 65) naming the
  missing key. Nothing ever blocks waiting for a terminal.
* `--answers FILE` sources the file with every variable exported, so the
  answers reach all sub-scripts (`setup-environment.sh`, `configure-node.sh`,
  `register-oracle-dispatcher.sh`, …).
* `--unattended` does the same without a file: put the `VA_*` variables in
  the environment instead.
* A value the installer rejects (for example a private key that is not 64
  hex characters) does not loop forever — the second attempt to read the same
  key aborts the run with "rejected by validation".
* Piping answers into an interactive run (`printf 'y\n' | ./bin/install.sh`)
  still works, and exhausting stdin now aborts with a clear message instead of
  spinning on a yes/no loop.
* The log of an unattended run holds no address. Each question is written to
  it with its answer, a secret as `(provided, N chars)`. An answer that is an
  address (the RPC lists, a webhook) is written the same way, because a
  provider's key is part of an RPC address, and the addresses in a question's
  own text (the upgrade shows the node's current lists as defaults) are
  written as `(address hidden)`. An endpoint that fails the connectivity check
  is named by its host.
* Node.js is installed in step 2, through nvm, and is on `PATH` for every later
  step: `install.sh` loads it once (`installer/lib/node-env.sh`). A server that
  has never had nvm needs nothing prepared.

## Answer keys

The complete, commented list is
[`installer/config/unattended.env.example`](https://github.com/verdikta/verdikta-arbiter/blob/main/installer/config/unattended.env.example).
The keys that matter most:

| Key | Meaning | Default |
|---|---|---|
| `VA_PRIVATE_KEY` | Deployment wallet private key (64 hex, `0x` tolerated). **Required.** | — |
| `VA_RPC_HTTP_URLS` + `VA_RPC_WS_URLS` | Semicolon-separated RPC lists (paired). **One of these or `VA_INFURA_API_KEY` is required.** | — |
| `VA_INFURA_API_KEY` | Infura key; endpoints are generated for the network | — |
| `VA_NETWORK` | `base_sepolia` or `base_mainnet` | `base_sepolia` |
| `VA_INSTALL_DIR` | Installation directory | `~/verdikta-arbiter-node` |
| `VA_OPENAI_API_KEY`, `VA_ANTHROPIC_API_KEY`, `VA_HYPERBOLIC_API_KEY`, `VA_XAI_API_KEY`, `VA_OPENROUTER_API_KEY` | Provider keys (blank = skip) | blank |
| `VA_PINATA_JWT` | Pinata JWT for IPFS uploads | blank |
| `VA_JUSTIFICATION_MODEL` | `Provider:model` (for example `OpenAI:gpt-6-luna`), or a choice number of this release's list. **Write the name**: a number is a position in this release's list, and the list changes between releases (in December 2026 the numbers 1 to 5, 7 and 8 came to mean other models; an Ollama model a number now stands for is not pulled on a host prepared for the old one). The answer check prints what a number stands for. The list is `installer/util/justifier-models.json`: `python3 installer/util/justifier-models.py menu` prints it. A model the list knows as retired by its provider is refused before anything is installed, with the model to name in its place | the first listed model one of your keys serves |
| `VA_UPGRADE_UPDATE_JUSTIFIER`, `VA_JUSTIFIER_MODEL` | (upgrade) `y` and `Provider:model`: the upgrade changes the node's justifier through `update-justifier-model.sh`, which writes every copy of the choice, before anything is stopped; the upgrade's restart applies it. A model that cannot be set (no key serves it, Ollama is not running) ends the run there with `JUSTIFIER UPDATE FAILED`, exit 1, nothing changed. A retired model named here is refused by the answer check (exit 65) with the model to name in its place. Every upgrade, whatever its answers, says `JUSTIFIER MODEL RETIRED` when the node's model is one its provider retired, and repeats it on its last lines | `n` |
| `VA_ARBITER_COUNT` | Jobs to create (1-10) | `1` |
| `VA_REGISTER_ORACLE` / `VA_AGGREGATOR_ADDRESS` / `VA_CLASS_IDS` | Dispatcher registration (v2: `registerArbiter`, stakes `stakeRequirement()` wVDKA per job; 1 to 5 classes) | `n` / — / `128` |
| `VA_ORACLE_FEE_ETH` | The fee each job posts, in ETH; at most the aggregator's `maxOracleFee()` (0.0004 by default) | `0.00002` |
| `VA_INSTALL_CRON`, `VA_STATUS_PAGE_REPORTING` | Watchdog cron + status-page reporting | `y` / `y` |
| `VA_INSTALL_BOOT_SERVICE` | Start at boot (systemd unit + container restart policies; needs passwordless sudo) | `y` |
| `VA_INSTALL_FIREWALL` | Close ports 5432/6688/3000/8080 on the public interface (iptables rules + systemd unit; needs passwordless sudo) | `y` |
| `VA_FUND_KEYS` / `VA_FUND_AMOUNT` | Fund the Chainlink keys at the end | `n` / recommended |
| `VA_START_SERVICES` | Start the arbiter when done | `y` |
| `VA_UPGRADE_BACKUP` | (upgrade) copy the install aside first | `y` |
| `VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS` | (upgrade) the upgrade waits up to `VERDIKTA_UPGRADE_REVEAL_WAIT` seconds (default 300) for this node's commits to be revealed before it stops the node; `y` goes on when some still wait after that, `n` stops with nothing changed | `y` |
| `VA_UPGRADE_BACKUP_KEEP` | (upgrade) install backups to keep once the new one succeeded — older `<install>_backup_YYYYMMDD-HHMMSS` directories are removed; `0` keeps them all (also `--keep-backups N`) | `3` |
| `VA_UPGRADE_REGENERATE_JOBS` | (upgrade) new jobs with new job ids + re-registration on chain, in place of the in-place update a changed job template gets by default. Leave `n`: a changed template needs no new ids. Refused on a node registered with the v2 dispatcher, where a job id is an arbiter key: exit first | `n` |
| `VA_MIGRATE_OPERATOR` | (`migrate-operator.sh`) move the node to a new operator contract with request authorization: deregisters, deploys, re-registers the same job ids. Required to be `y` for an unattended migration. For the v1 keeper only: on the v2 keeper it stops at its plan (see [request authorization](../../../docs/development/request-authorization.md)) | `n` |
| `VA_MIGRATE_DRAIN_SECONDS` | (`migrate-operator.sh`) seconds to wait after the deregistration for rounds in flight | the aggregator's `responseTimeoutSeconds` + 60 |
| `VA_UPGRADE_JOB_TIMEOUTS` | (upgrade) the 840 s job limits: `MaxRunDuration` in `config.toml`, stale jobs replaced under the same job ids, no on-chain action (`apply-job-timeouts.sh`). `n` keeps the jobs' old limits (a yes to the template regeneration below still sets the template's `MaxRunDuration`); the next upgrade asks again | `y` |
| `VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG` | (upgrade) apply `chainlink-node/config_template.toml`'s settings to the node's `config.toml`, keeping its RPC endpoints, ChainID, gas caps and any setting the template does not mention; validated by Chainlink first, backup kept. Asked only when something would change; preview with `regenerate-chainlink-config.sh --check` | `y` |
| `VA_UPGRADE_CHAINLINK_FINALITY` | (upgrade) add `NoNewFinalizedHeadsThreshold='0s'` and `EnforceRepeatableRead=false` to a Chainlink `config.toml` that lacks them (July 2026 0-live-RPC fix; backup kept, nothing else changes). Asked only when one is missing | `y` |
| `VA_UPGRADE_HARDEN_PORTS` | (upgrade) close 5432/6688/3000/8080 on the public interface (`arbiter-firewall.sh enable`; needs passwordless sudo). **Unattended default is `n`**: an unattended upgrade never changes networking by itself | `n` |
| `VA_UPGRADE_CODE_REVIEW_SANDBOX` | (upgrade) install the [code-review sandbox](../maintenance/code-review-sandbox.md); needs passwordless sudo. **Unattended default is `n`** | `n` |
| `VA_INSTALL_CODE_REVIEW_SANDBOX` | (install) the same, at install time | `n` |
| `VA_CODE_REVIEW_DISK_GB` | the fixed size of the sandbox's disk image, at least 12; a first enable only | `40` |
| `VA_CODE_RUNNER_SLOTS` | claims judged at once, each up to 2 vCPU and 4 GB of RAM | `1` |
| `VA_REGISTER_JOB_IDS` | register these jobs only (default: all of them). Each code class needs jobs of its own: a job on both 133 and 134 is refused | |
| `VA_UPGRADE_BIND_CHAINLINK_LOCAL` | (upgrade) recreate the chainlink container with 6688 on `127.0.0.1` only (Chainlink restarts for about a minute) | `n` |

Yes/no keys accept `y`/`n`, `yes`/`no`, `true`/`false`, `1`/`0`.

## Standalone tools

The operator tools copied into the install root accept the same flags:

```bash
~/verdikta-arbiter-node/register-oracle.sh --answers ~/arbiter-answers.env   # VA_AGGREGATOR_ADDRESS, VA_CLASS_IDS
~/verdikta-arbiter-node/unregister-oracle.sh --answers ~/arbiter-answers.env # VA_DEREGISTER_ORACLE: requestExit, then completeExit on a run after unbonding
~/verdikta-arbiter-node/update-rpc-endpoints.sh --unattended                 # VA_RPC_HTTP_URLS, VA_RPC_WS_URLS
~/verdikta-arbiter-node/arbiter-doctor.sh --fix --yes                        # already non-interactive
```

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | A step failed (see the log) |
| `3` | `upgrade-arbiter.sh` only: the upgrade itself completed (services restarted, previous job specs preserved) but the job reconfiguration you asked for was cancelled or failed — the last line starts with `RECONFIGURE FAILED:` and says what happened and what to do (usually: run the same count change again). Also when the longer job limits did not land or could not be measured (`JOB TIMEOUTS FAILED:`), or a job regeneration stopped part way (`JOB REGENERATION FAILED:`) |
| `65` | An unattended answer is missing or was rejected; nothing further was run |

## The justifier model

The justifier writes the final justification of every request, and a
code-review claim has no result without it. The models a release offers are in
`installer/util/justifier-models.json`, with the ones known to be retired by
their provider; the install, the upgrade, `update-justifier-model.sh` and the
doctor's `ai.justifier_model` all read that file. None of them calls a
provider. To ask the provider about the model the node is configured with, once
the services run:

```bash
~/verdikta-arbiter-node/justifier-check.sh          # JUSTIFIER PASS | FAIL | UNKNOWN, exit 0 | 1 | 2
```

It sends one short question through the running AI Node (a few tokens of your
provider credit) and says in its own words why a call failed; the provider's
message stays in the AI Node's log. Run it before you register a node, and
after a change of the model or of a provider key. It judges the node it is
installed in (or the install at `~/verdikta-arbiter-node`), never a checkout's
own `ai-node/.env.local`; `--install-dir` names another.

To change the model of a node that runs:

```bash
~/verdikta-arbiter-node/update-justifier-model.sh --model "OpenAI:gpt-6-luna"
```

The tool refuses a retired model and a name that is not a model name, writes
the four places the installer keeps the choice in (each through a temporary
file and a rename, so a full disk cannot leave one of them empty), and
restarts the AI Node. An upgrade says so when the node's model is a retired
one and changes it only on your answer (`VA_UPGRADE_UPDATE_JUSTIFIER`, above).

## If an install stops part way

A second `install.sh` run starts again from step 1. It removes
`installer/.contracts` and step 7 deploys a new operator contract; the first
one stays on chain with nothing registered on it and nothing owed, so what is
lost is its deployment gas. With containers left by the first run the second
needs `VA_DOCKER_REMOVE_EXISTING="y"`, or it stops at step 5.

There is no option that resumes at the step that failed. `--resume-registration`
skips steps 1 to 8: it needs `installer/.env` and `installer/.contracts`, runs
step 9 and the post-installation steps, and leaves out the two that only a full
run offers, the funding of the Chainlink keys and the code-review sandbox. So an
install that failed at step 8 (jobs and bridges), with the cause fixed, can be
finished on the contract step 7 deployed:

```bash
cd ~/verdikta-arbiter                                    # the checkout the install ran from
set -a; . ~/arbiter-answers.env; set +a                  # the same answers
VERDIKTA_UNATTENDED=1 bash installer/bin/configure-node.sh            # step 8
installer/bin/install.sh --answers ~/arbiter-answers.env --resume-registration
~/verdikta-arbiter-node/fund-chainlink-keys.sh           # what the full run would have offered
~/verdikta-arbiter-node/code-review-sandbox.sh enable    # only for a node that judges stake claims
```

If the cause was in the release itself, bring the checkout to a release that has the fix first
(`git fetch` and `git checkout`: `installer/.env`, `installer/.contracts` and
`installer/.api_keys` are not tracked and stay). A failure before step 7 has deployed nothing:
run the install again.

These steps were run once, in a container (2026-12-29): an install that had ended at step 8 with
`node: command not found` was finished this way on its first operator contract.

They are for an install that never finished. On a node that already runs, `--resume-registration`
keeps the node's own `ai-node/.env.local` and `external-adapter/.env` (its live settings; the
checkout's are what they were on the day of the install), and `configure-node.sh` run by hand from
the checkout makes jobs that send the CHECKOUT's adapter token. Where the node's token is another
one (a node whose tokens an upgrade created has it in the install only), the adapter refuses those
jobs. The resume says so when the two differ; `node ~/verdikta-arbiter-node/job-template.cjs check
--install-dir ~/verdikta-arbiter-node`, and `apply` where it reports a stale job, gives the live
jobs the adapter's own token under their own ids.

## Running over SSH

The scripts install Node.js and Docker with `sudo` on Ubuntu/Debian, so the SSH
user must be `root` or have passwordless sudo. Long-running installs should be
detached so an SSH drop does not kill them:

```bash
nohup ./bin/install.sh --answers ~/arbiter-answers.env > ~/arbiter-install.log 2>&1 &
tail -f ~/arbiter-install.log
```
