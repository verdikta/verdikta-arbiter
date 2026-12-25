#!/bin/bash
# Node A6a: the values a code-review evaluation needs from Chainlink (design §11).
# The job's maxTaskDuration and bridge timeout are 840 s, and [JobPipeline]
# MaxRunDuration is at least 15 m: Chainlink 2.23.0's default of 10 m
# (core/config/docs/core.toml at tag v2.23.0) would end the run at 600 s, whatever
# the job says. installer/tests/job-timeouts.integration.sh measures that on the
# real binary; this test reads the files, on every machine.
# Run: bash installer/tests/job-timeouts-values.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$ROOT")"
JOB="$REPO/chainlink-node/basicJobSpec"
CFG="$REPO/chainlink-node/config_template.toml"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }

# ── The job ──────────────────────────────────────────────────────────────────
grep -qE '^maxTaskDuration = "840s"$' "$JOB" && ok || bad "basicJobSpec: maxTaskDuration is not 840s"
# The one bridge task, and the only timeout in the job.
[ "$(grep -c 'timeout=' "$JOB")" = "1" ] && ok || bad "basicJobSpec: expected exactly one task timeout"
python3 - "$JOB" <<'PY' && ok || bad "basicJobSpec: the verdikta-ai bridge's timeout is not 840s"
import re, sys
text = open(sys.argv[1]).read()
sys.exit(0 if re.search(r'type="bridge"\s+name="verdikta-ai"(?:\s+headers="[^\n]*")?\s+timeout="840s"\s*\n', text) else 1)
PY
grep -q '300s' "$JOB" && bad "basicJobSpec still names 300s" || ok
# The transaction gas limit: the template and the tool that raises live jobs agree.
grep -qE '^\s+gasLimit="9000000"$' "$JOB" && ok || bad "basicJobSpec: the transaction gasLimit is not 9000000"
grep -qE '^TX_GAS = 9000000 ' "$ROOT/util/apply-job-timeouts.sh" && ok || bad "apply-job-timeouts.sh: TX_GAS is not the template's 9000000"
# The operator refuses a fulfilment whose callback would start with less than its minimum (a
# reveal that runs out of gas inside the callback is consumed and lost). The job must send enough
# for that minimum plus the operator's own work, with room to spare.
python3 - "$JOB" "$REPO/arbiter-operator/contracts/ArbiterOperator.sol" <<'PY' && ok || bad "the job's gasLimit does not clear ArbiterOperator's minimum callback gas (4,000,000) by 2x"
import re, sys
job = int(re.search(r'gasLimit="(\d+)"', open(sys.argv[1]).read()).group(1))
minimum = int(re.search(r'MY_MINIMUM_CONSUMER_GAS_LIMIT = ([0-9_]+);', open(sys.argv[2]).read()).group(1).replace('_', ''))
sys.exit(0 if minimum == 4_000_000 and job >= 2 * minimum else 1)
PY

# ── Text mode: the template changed in those two values and nothing else ─────
# The reviewed hardened template includes authentication and both admission
# gates. They are measured on the real Chainlink binary by job-timeouts.integration.sh
# (arbiter-operator/test/admission.test.js runs a model of the job, which passed the
# template hashed here before, 46d6d7d1…: its gates read $(authorize_result.allowed) from
# abi="(bool allowed)", whose key on Chainlink is "allowed)", so no run reached the bridge).
# The hash has the two timeout values and the transaction's gas limit blanked: apply-job-timeouts.sh
# sets those three on a live job in place, keeping its id (the gas limit went from 6M to 9M for the v2
# aggregator's finalizing reveal, 2026-11-20). A
# later template change needs its own review of what it does to text-mode jobs,
# its own run on the binary, and a new hash here.
# 2026-12-01: the bridge task became async="true" (a commit is answered "pending" and the run resumed,
# so the job is not deaf during an evaluation; 914c3681… before). Run on the binary by
# job-timeouts.integration.sh's async section: both forms of answer land on chain.
# 2026-12-24: the bridge request also carries the request's CBOR parameters whole, as data.request,
# beside the cid and aggId it names (37c805cc… before). The v2 aggregator sends the round's deadline
# as a parameter, and a job cannot name one that an older aggregator does not send. The adapter
# reads data.request.deadline and nothing else of it; a parameter named healthKey stays inside
# data.request and does not make the commit a health call. Run on the binary by
# job-timeouts.integration.sh's deadline section, with and without the deadline.
NORMALIZED_HARDENED_TEMPLATE=8db2a302ffbd64b6e02e8d64178a25637ed599dbc4123c7e9de79e09713c359b
got=$(python3 - "$JOB" <<'PY'
import hashlib, re, sys
s = open(sys.argv[1]).read()
s = re.sub(r'^maxTaskDuration = "[^"]*"', 'maxTaskDuration = "N"', s, flags=re.M)
s = re.sub(r'timeout="[^"]*"(?: #[^\n]*)?', 'timeout="N"', s)
s = re.sub(r'gasLimit="[^"]*"', 'gasLimit="N"', s)
print(hashlib.sha256(s.encode()).hexdigest())
PY
)
[ "$got" = "$NORMALIZED_HARDENED_TEMPLATE" ] && ok || bad "basicJobSpec changed beyond the two timeouts (normalized sha256 $got)"

# ── The node ─────────────────────────────────────────────────────────────────
python3 - "$CFG" <<'PY' && ok || bad "config_template.toml: [JobPipeline] MaxRunDuration is missing or below 15m"
import re, sys
lines = open(sys.argv[1]).read().splitlines()
start = lines.index('[JobPipeline]')
body = []
for line in lines[start + 1:]:
    if line.startswith('['):
        break
    body.append(line)
values = [re.match(r'MaxRunDuration\s*=\s*"(\d+)m"$', l) for l in body if l.startswith('MaxRunDuration')]
sys.exit(0 if len(values) == 1 and values[0] and int(values[0].group(1)) >= 15 else 1)
PY
# The table comes before its sub-table, in one place.
[ "$(grep -c '^\[JobPipeline\]$' "$CFG")" = "1" ] && ok || bad "config_template.toml: [JobPipeline] appears other than once"
grep -n '^\[JobPipeline' "$CFG" | head -1 | grep -q '\[JobPipeline\]$' && ok || bad "config_template.toml: [JobPipeline] is not before [JobPipeline.HTTPRequest]"
# The default this rule was read from is 2.23.0's: a new image needs it read again.
for f in "$ROOT/bin/setup-chainlink.sh" "$ROOT/bin/setup-docker.sh"; do
    images=$(grep -oE 'smartcontract/chainlink:[0-9.]+' "$f" | sort -u)
    [ "$images" = "smartcontract/chainlink:2.23.0" ] && ok || bad "$(basename "$f") runs $images: read that release's MaxRunDuration default and timeout semantics again, then change this pin"
done

# ── The rest of the 840 s: the EA agrees with the job ────────────────────────
grep -qE 'DEFAULT_SERVER_TIMEOUT_MS = 840000;' "$REPO/external-adapter/src/utils/serverTimeout.js" && ok || bad "the EA's SERVER_TIMEOUT default is not the job's 840 s"
grep -qE 'DEFAULT_DEADLINE_MS = 780000;' "$REPO/external-adapter/src/codeReview/time.js" && ok || bad "the EA's deadline is not the job's 840 s less the commit reserve"
grep -qE 'COMMIT_RESERVE_MS = 60000;' "$REPO/external-adapter/src/codeReview/time.js" && ok || bad "the commit reserve is not 60 s"

# ── A fresh install and an upgrade take these files and this tool ────────────
grep -q 'chainlink-node/config_template.toml' "$ROOT/bin/setup-chainlink.sh" && ok || bad "setup-chainlink.sh does not render config_template.toml"
grep -q 'JOB_SPEC_FILE="$LOCAL_CHAINLINK_NODE_DIR/basicJobSpec"' "$ROOT/bin/configure-node.sh" && ok || bad "configure-node.sh does not render basicJobSpec"
[ -x "$ROOT/util/apply-job-timeouts.sh" ] && ok || bad "installer/util/apply-job-timeouts.sh is missing or not executable"
grep -qE '^[[:space:]]+apply-job-timeouts\.sh( \\|; do)$' "$ROOT/bin/upgrade-arbiter.sh" && ok || bad "apply-job-timeouts.sh is not in the upgrade's _util copy loop"
grep -q 'apply-job-timeouts.sh' "$ROOT/bin/install.sh" && ok || bad "install.sh does not deploy apply-job-timeouts.sh"
grep -q 'VA_UPGRADE_JOB_TIMEOUTS' "$ROOT/bin/validate-answers.sh" && ok || bad "validate-answers.sh does not check VA_UPGRADE_JOB_TIMEOUTS"
grep -q 'VA_UPGRADE_JOB_TIMEOUTS' "$ROOT/config/unattended.env.example" && ok || bad "unattended.env.example does not name VA_UPGRADE_JOB_TIMEOUTS"
grep -q 'VA_UPGRADE_JOB_TIMEOUTS' "$ROOT/docs/installation/unattended.md" && ok || bad "unattended.md does not name VA_UPGRADE_JOB_TIMEOUTS"

echo "pass=$pass fail=$fail"; [ "$fail" = "0" ]
