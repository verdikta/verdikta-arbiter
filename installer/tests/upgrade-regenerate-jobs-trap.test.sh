#!/bin/bash
# The ERR trap has a blind spot (node A6a). Without errtrace it does not fire
# inside a function, but errexit still does: a failing plain command in a function
# ends the upgrade with no trap at all, so no "Upgrade failed!" and no restart of an
# arbiter the upgrade stopped (measured on bash 5.2 and 3.2). regenerate_job_specs
# read `$?` after such commands, so a failed unregister-oracle.sh or configure-node.sh
# never reached its own handling. check_chainlink_config had the same hole.
#
# This test runs the script's REAL functions, called as the script calls them, under
# `set -e` and a real ERR trap, with each step failing in turn. It also pins that a
# template diff of the two job timeouts alone no longer offers the costly path.
# Run: bash installer/tests/upgrade-regenerate-jobs-trap.test.sh
# UPGRADE_ARBITER_SH=<path> runs it against another copy of the script.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$ROOT")"
S="${UPGRADE_ARBITER_SH:-$ROOT/bin/upgrade-arbiter.sh}"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if echo "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if echo "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }

fn_of() { awk -v name="$1" '$0 == name "() {" {p=1} p{print} p&&/^}$/{exit}' "$S"; }
regen=$(fn_of regenerate_job_specs)
check_template=$(fn_of check_job_spec_template)
without_timeouts=$(fn_of job_template_without_timeouts)
preflight=$(fn_of job_template_preflight)
check_config=$(fn_of check_chainlink_config)
capture=$(fn_of run_echo_capture)
call_template=$(grep -nE '^[[:space:]]*(JOB_TEMPLATE_RC=0|check_job_spec_template)' "$S" | head -3)
[ -n "$regen" ] && ok || bad "could not extract regenerate_job_specs"
[ -n "$check_template" ] && ok || bad "could not extract check_job_spec_template"
[ -n "$without_timeouts" ] && ok || bad "could not extract job_template_without_timeouts"
[ -n "$preflight" ] && ok || bad "could not extract job_template_preflight"
[ -n "$check_config" ] && ok || bad "could not extract check_chainlink_config"
[ -n "$capture" ] && ok || bad "could not extract run_echo_capture"

# The two calls read the exit code; a bare call would die in silence.
grep -qE '^check_job_spec_template \|\| JOB_TEMPLATE_RC=\$\?$' "$S" && ok || bad "check_job_spec_template is not called with || rc=\$?: $call_template"
grep -qE '^check_chainlink_config \|\| CHAINLINK_CONFIG_RC=\$\?$' "$S" && ok || bad "check_chainlink_config is not called with || rc=\$?"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
I="$T/install"; SRC="$T/src"; REPO_NODE="$T/repo-node"; TARGET_NODE="$I/chainlink-node"; BIN="$T/bin"
mkdir -p "$I/installer" "$SRC/bin" "$REPO_NODE" "$TARGET_NODE" "$BIN" "$T/util"
for tool in unregister-oracle.sh register-oracle.sh start-arbiter.sh stop-arbiter.sh; do
    cat > "$I/$tool" <<STUB
#!/bin/bash
echo "STUB-$tool"
exit "\${${tool%%[-.]*}_RC:-0}"
STUB
    chmod +x "$I/$tool"
done
cat > "$SRC/bin/configure-node.sh" <<'STUB'
#!/bin/bash
echo "STUB-CONFIGURE"
exit "${CONF_RC:-0}"
STUB
cat > "$BIN/docker" <<'STUB'
#!/bin/bash
case "$1" in
  ps) if [ "${2:-}" = "-a" ] || [ "${DOCKER_RUNNING:-1}" = 1 ]; then echo "abc chainlink"; fi ;;
  start) echo "STUB-DOCKER-START"; exit "${DOCKER_START_RC:-0}" ;;
esac
STUB
chmod +x "$BIN/docker"
cat > "$BIN/curl" <<'STUB'
#!/bin/bash
exit "${CURL_RC:-0}"
STUB
chmod +x "$BIN/curl"
cat > "$BIN/cp" <<'STUB'
#!/bin/bash
case "${2:-}" in
  *installer/.contracts) [ -n "${CP_CONTRACTS_FAILS:-}" ] && { echo "cp: cannot write $2" >&2; exit 1; } ;;
esac
exec /bin/cp "$@"
STUB
chmod +x "$BIN/cp"

# An unregistered node (v2: a registered one cannot regenerate, see registered_contracts below).
contracts() { printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="128"\nAGGREGATOR_REGISTRATION_ACTIVE="false"\n' > "$I/installer/.contracts"; }
# Registered: an aggregator recorded and the flag not false (an install from before the flag has none).
registered_contracts() { printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="128"\n' > "$I/installer/.contracts"; }

# regen_run — calls check_job_spec_template exactly as the script does, with the prompt answered.
regen_run() {
    ( cd "$T" && PATH="$BIN:$PATH" TARGET_DIR="$I" SCRIPT_DIR="$SRC/bin" INSTALLER_DIR="$SRC" \
      REPO_CHAINLINK_NODE="$REPO_NODE" TARGET_CHAINLINK_NODE="$TARGET_NODE" JOBS_ALREADY_REGENERATED=0 \
      VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS="${ANSWER:-y}" \
      REGEN="$regen" TEMPLATE="$check_template" WITHOUT="$without_timeouts" CAPTURE="$capture" ROOT="$ROOT" \
      bash -c '
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        source "$ROOT/lib/prompts.sh"
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$CAPTURE"
        eval "$WITHOUT"
        eval "$REGEN"
        eval "$TEMPLATE"
        cleanup_on_error() { echo "STUB-CLEANUP-RESTART"; exit 1; }
        JOB_TEMPLATE_RC=0
        check_job_spec_template || JOB_TEMPLATE_RC=$?
        echo "REACHED-END rc=$JOB_TEMPLATE_RC regenerated=$JOBS_ALREADY_REGENERATED failed=[${JOB_REGEN_FAILED:-}]"
      ' 2>&1 )
    echo "rc=$?"
}

# ── A template diff of the timeouts alone: no costly path ────────────────────
cp "$REPO/chainlink-node/basicJobSpec" "$REPO_NODE/basicJobSpec"
python3 - "$REPO_NODE/basicJobSpec" "$TARGET_NODE/basicJobSpec" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
s = re.sub(r'^maxTaskDuration = "[^"]*"', 'maxTaskDuration = "300s"', s, flags=re.M)
s = re.sub(r'timeout="[^"]*"', 'timeout="300s" # increase timeout to 300s', s)
open(sys.argv[2], 'w').write(s)
PY
contracts
out=$(regen_run)
hasnt "timeouts only: no deregistration"  "$out" "STUB-unregister"
hasnt "timeouts only: no configure-node"  "$out" "STUB-CONFIGURE"
hasnt "timeouts only: no re-registration" "$out" "STUB-register"
hasnt "timeouts only: no question"        "$out" "VA_UPGRADE_REGENERATE_JOBS"
has   "timeouts only: says what happens"  "$out" "apply-job-timeouts"
has   "timeouts only: end"                "$out" "REACHED-END rc=0 regenerated=0"
hasnt "timeouts only: trap"               "$out" "TRAP-FIRED"

# ── The transaction gas limit alone (v1's 6M against 9M): no costly path either ─
cp "$REPO/chainlink-node/basicJobSpec" "$TARGET_NODE/basicJobSpec"
sed -i 's/gasLimit="9000000"/gasLimit="6000000"/' "$TARGET_NODE/basicJobSpec"
contracts
out=$(regen_run)
hasnt "gas only: no deregistration"  "$out" "STUB-unregister"
hasnt "gas only: no configure-node"  "$out" "STUB-CONFIGURE"
has   "gas only: says what happens"  "$out" "apply-job-timeouts"
has   "gas only: end"                "$out" "REACHED-END rc=0 regenerated=0"
python3 - "$REPO_NODE/basicJobSpec" "$TARGET_NODE/basicJobSpec" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
s = re.sub(r'^maxTaskDuration = "[^"]*"', 'maxTaskDuration = "300s"', s, flags=re.M)
s = re.sub(r'timeout="[^"]*"', 'timeout="300s" # increase timeout to 300s', s)
open(sys.argv[2], 'w').write(s)
PY

# ── Any other template change still offers the path, and the rule holds in it ─
printf '# another change\n' >> "$REPO_NODE/basicJobSpec"
# A node registered in parts: this path would register every new job on one class. Refused untouched.
printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="134"\nREGISTRATION_SPLIT="true"\n' > "$I/installer/.contracts"
out=$(ANSWER=y regen_run)
hasnt "split: no deregistration"  "$out" "STUB-unregister"
hasnt "split: no configure-node"  "$out" "STUB-CONFIGURE"
hasnt "split: no re-registration" "$out" "STUB-register"
has   "split: reported"           "$out" "failed=\[.*separate classes"
hasnt "split: trap"               "$out" "TRAP-FIRED"
contracts
out=$(ANSWER=n regen_run)
# Declined, which is also the default: the job ids stay, and the live jobs are replaced under
# them after the restart (job-template.cjs). Until 2026-11 a decline ended the upgrade here.
has   "other change, declined: asked"  "$out" "VA_UPGRADE_REGENERATE_JOBS"
hasnt "other change, declined: nothing runs" "$out" "STUB-unregister"
hasnt "other change, declined: no configure-node" "$out" "STUB-CONFIGURE"
hasnt "other change, declined: no re-registration" "$out" "STUB-register"
has   "other change, declined: says what happens instead" "$out" "updated in place after the restart"
has   "other change, declined: the upgrade goes on" "$out" "REACHED-END rc=0 regenerated=0"
hasnt "other change, declined: the arbiter is not restarted for it" "$out" "STUB-CLEANUP-RESTART"
hasnt "other change, declined: trap" "$out" "TRAP-FIRED"
# No answer at all is the same decline: the question's default is no, attended or not.
out=$( cd "$T" && grep -c '"n" VA_UPGRADE_REGENERATE_JOBS n' "$S" )
[ "$out" = "1" ] && ok || bad "the regeneration question should default to no, attended and unattended: $out"

# ── The same question before the stop: job_template_preflight ────────────────
# It is called, with its exit code read, before the first stop-arbiter.sh.
pre_line=$(grep -nE '^job_template_preflight \|\| JOB_PREFLIGHT_RC=\$\?$' "$S" | head -1 | cut -d: -f1)
stop_line=$(grep -nE '^[[:space:]]*"\$TARGET_DIR/stop-arbiter\.sh"$' "$S" | head -1 | cut -d: -f1)
[ -n "$pre_line" ] && [ -n "$stop_line" ] && [ "$pre_line" -lt "$stop_line" ] && ok || bad "job_template_preflight is not called before the stop (call at ${pre_line:-none}, stop at ${stop_line:-none})"
# No exit in check_job_spec_template: it runs with the arbiter stopped.
echo "$check_template" | grep -qE '^[[:space:]]*exit\b' && bad "check_job_spec_template exits with the arbiter stopped" || ok

pre_run() {
    ( cd "$T" && TARGET_DIR="$I" REPO_CHAINLINK_NODE="$REPO_NODE" TARGET_CHAINLINK_NODE="$TARGET_NODE" \
      PRE="$preflight" WITHOUT="$without_timeouts" ROOT="$ROOT" \
      bash -c '
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        source "$ROOT/lib/prompts.sh"
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$WITHOUT"
        eval "$PRE"
        JOB_PREFLIGHT_RC=0
        job_template_preflight || JOB_PREFLIGHT_RC=$?
        echo "PREFLIGHT rc=$JOB_PREFLIGHT_RC"
      ' 2>&1 )
}
contracts
out=$(VERDIKTA_UNATTENDED=1 pre_run)
# A changed template is no reason to refuse any more: the jobs are updated in place.
has   "preflight, unattended, no answer: goes on" "$out" "PREFLIGHT rc=0"
hasnt "preflight, unattended, no answer: trap" "$out" "TRAP-FIRED"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=n pre_run)
has   "preflight, unattended, n: goes on" "$out" "PREFLIGHT rc=0"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, unattended, y: goes on" "$out" "PREFLIGHT rc=0"
out=$(pre_run)
has   "preflight, interactive: the question comes later" "$out" "PREFLIGHT rc=0"
# A node registered in parts is refused only when regeneration was asked for.
printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="134"\nREGISTRATION_SPLIT="true"\n' > "$I/installer/.contracts"
out=$(VERDIKTA_UNATTENDED=1 pre_run)
has   "preflight, split registration, no answer: goes on" "$out" "PREFLIGHT rc=0"
printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="134"\nREGISTRATION_SPLIT="true"\n' > "$I/installer/.contracts"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, split registration: refused before the stop" "$out" "PREFLIGHT rc=1"
has   "preflight, split registration: says why" "$out" "separate classes"
# v2: a registered node cannot regenerate (new ids are new keys: exit, a second stake, fresh scores)
printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="128"\nAGGREGATOR_REGISTRATION_ACTIVE="true"\n' > "$I/installer/.contracts"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, registered (v2): refused before the stop" "$out" "PREFLIGHT rc=1"
has   "preflight, registered (v2): says why" "$out" "second stake"
out=$(VERDIKTA_UNATTENDED=1 pre_run)
has   "preflight, registered (v2), no answer: goes on (the jobs are updated under their own ids)" "$out" "PREFLIGHT rc=0"
out=$(pre_run)
has   "preflight, registered (v2), interactive: the question comes later (regenerate_job_specs refuses a yes)" "$out" "PREFLIGHT rc=0"
printf 'AGGREGATOR_ADDRESS="0xAGG"\nCLASSES_ID="128"\nAGGREGATOR_REGISTRATION_ACTIVE="false"\n' > "$I/installer/.contracts"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, unregistered: goes on" "$out" "PREFLIGHT rc=0"
registered_contracts
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, registered before the flag existed: refused" "$out" "PREFLIGHT rc=1"
contracts
mv "$TARGET_NODE/basicJobSpec" "$TARGET_NODE/basicJobSpec.away"
out=$(VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_JOBS=y pre_run)
has   "preflight, no installed template: refused" "$out" "PREFLIGHT rc=1"
mv "$TARGET_NODE/basicJobSpec.away" "$TARGET_NODE/basicJobSpec"
cp "$REPO_NODE/basicJobSpec" "$TARGET_NODE/basicJobSpec.same"; cp "$TARGET_NODE/basicJobSpec" "$TARGET_NODE/basicJobSpec.changed"
cp "$TARGET_NODE/basicJobSpec.same" "$TARGET_NODE/basicJobSpec"
out=$(VERDIKTA_UNATTENDED=1 pre_run)
has   "preflight, same template: nothing to ask" "$out" "PREFLIGHT rc=0"
cp "$TARGET_NODE/basicJobSpec.changed" "$TARGET_NODE/basicJobSpec"; rm -f "$TARGET_NODE/basicJobSpec.same" "$TARGET_NODE/basicJobSpec.changed"

contracts
out=$(regen_run)
# The file says the node is not registered, with an aggregator recorded: the exit check runs first
# (the keeper decides; upgrade-regenerate-jobs-registry.test.sh covers what it asks for).
has   "regen: exit check first" "$out" "STUB-unregister"
has   "regen: configures"   "$out" "STUB-CONFIGURE"
hasnt "regen: no registration (the operator registers the new ids)" "$out" "STUB-register"
has   "regen: says to register" "$out" "register-oracle.sh when you are ready"
has   "regen: end"          "$out" "REACHED-END rc=0 regenerated=1 failed=\[\]"
hasnt "regen: trap"         "$out" "TRAP-FIRED"

# v2: a registered node is refused before anything changes (new ids are new keys).
registered_contracts
out=$(regen_run)
hasnt "registered: no deregistration" "$out" "STUB-unregister"
hasnt "registered: no configure"      "$out" "STUB-CONFIGURE"
has   "registered: end"               "$out" "REACHED-END rc=0 regenerated=0"
has   "registered: reported"          "$out" "failed=\[this node is registered"
hasnt "registered: no trap"           "$out" "TRAP-FIRED"

# configure-node fails: reported, the arbiter stopped for the rest of the upgrade.
contracts
out=$(CONF_RC=1 regen_run)
has   "configure fails: end"      "$out" "REACHED-END rc=0 regenerated=0"
has   "configure fails: reported" "$out" "failed=\[.*configure-node"
# configure-node.sh deletes the old jobs first: registering from the old .contracts would lock stake on jobs that are gone.
has   "configure fails: no promise about the old jobs" "$out" "the old jobs may already be deleted"
has   "configure fails: warns off the old file" "$out" "Do not register from it"
hasnt "configure fails: no advice to re-register the old ids" "$out" "re-register them"
hasnt "configure fails: no re-registration" "$out" "STUB-register"
has   "configure fails: stops the arbiter" "$out" "STUB-stop-arbiter"
hasnt "configure fails: no trap"  "$out" "TRAP-FIRED"

# The new job ids cannot be copied into the install: registering from the old file would lock stake on jobs that no longer exist.
contracts
printf 'JOB_ID_1="new-job"\n' > "$SRC/.contracts"
out=$(CP_CONTRACTS_FAILS=1 regen_run)
rm -f "$SRC/.contracts"
has   "contracts copy fails: end"      "$out" "REACHED-END rc=0 regenerated=0"
has   "contracts copy fails: reported" "$out" "failed=\[.*\.contracts"
hasnt "contracts copy fails: no re-registration" "$out" "STUB-register"
has   "contracts copy fails: stops the arbiter" "$out" "STUB-stop-arbiter"
hasnt "contracts copy fails: no trap"  "$out" "TRAP-FIRED"

# stop-arbiter fails at the end: not fatal, and the upgrade goes on.
contracts
out=$(stop_RC=1 regen_run)
has   "stop fails: end"     "$out" "REACHED-END"
hasnt "stop fails: no trap" "$out" "TRAP-FIRED"

# Chainlink cannot be started for the regeneration.
contracts
out=$(DOCKER_RUNNING=0 DOCKER_START_RC=1 regen_run)
has   "chainlink down: end"        "$out" "REACHED-END"
has   "chainlink down: reported"   "$out" "failed=\[.*"
hasnt "chainlink down: no configure" "$out" "STUB-CONFIGURE"
hasnt "chainlink down: no trap"    "$out" "TRAP-FIRED"

# ── check_chainlink_config ───────────────────────────────────────────────────
# The template is applied by regenerate-chainlink-config.sh (a stub here; its own tests
# and upgrade-regenerate-chainlink-config-trap.test.sh cover it). Called as the script
# calls it, errexit is off inside, so each step's exit code is read there.
cat > "$T/util/regenerate-chainlink-config.sh" <<'STUB'
#!/bin/bash
case "$1" in
  --check) echo "STUB-CHECK"; exit "${CHECK_RC:-1}" ;;
  --apply) echo "STUB-APPLY"; exit "${APPLY_RC:-0}" ;;
esac
exit 99
STUB
config_run() {
    ( cd "$T" && UTIL_DIR="$T/util" TARGET_DIR="$I" \
      VERDIKTA_UNATTENDED=1 VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG="${CONFIG_ANSWER:-y}" \
      FN="$check_config" ROOT="$ROOT" \
      bash -c '
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        source "$ROOT/lib/prompts.sh"
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$FN"
        CHAINLINK_CONFIG_RC=0
        check_chainlink_config || CHAINLINK_CONFIG_RC=$?
        echo "REACHED-END rc=$CHAINLINK_CONFIG_RC"
      ' 2>&1 )
    echo "rc=$?"
}
out=$(config_run)
has   "regenerate: applied"  "$out" "STUB-APPLY"
has   "regenerate: end"      "$out" "REACHED-END rc=0"
hasnt "regenerate: trap"     "$out" "TRAP-FIRED"

# The apply is refused or rolled back: the config keeps its settings, and the upgrade goes on.
out=$(APPLY_RC=1 config_run)
has   "apply fails: said"    "$out" "keeps its previous settings (exit 1)"
has   "apply fails: end"     "$out" "REACHED-END rc=0"
hasnt "apply fails: no trap" "$out" "TRAP-FIRED"

# The comparison cannot run: nothing is applied, and the upgrade goes on.
out=$(CHECK_RC=2 config_run)
hasnt "check fails: no apply" "$out" "STUB-APPLY"
has   "check fails: end"      "$out" "REACHED-END rc=0"
hasnt "check fails: no trap"  "$out" "TRAP-FIRED"

echo "pass=$pass fail=$fail"; [ "$fail" = "0" ]
