#!/bin/bash
# Review 2026-12-09, M24 and M25: what upgrade-arbiter.sh does around a stop and after a failure.
#
#  M24  cleanup_on_error restarted a node that was running whatever the upgrade had done by then.
#       A failure between the copy of the new code and the end of `npm install` started new
#       source on the old node_modules, and that node's answers go on chain. In that window the
#       node now stays down; before the copy and after the installs it is restarted as before.
#  M25  the upgrade stopped the node without looking at external-adapter/scripts/
#       pending-reveals.js, and its restore text (rm -rf, cp -r the backup) replaced commit-store/
#       with the copy made before the upgrade.
#
# The REAL functions are extracted from the script and run under its trap semantics (errexit on,
# an ERR trap armed) against stubs. Run: bash installer/tests/upgrade-failure-safety.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/bin/upgrade-arbiter.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if echo "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if echo "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }

fn() { awk -v name="$1" '$0 == name "() {" {p=1} p{print} p && /^}$/ {exit}' "$S"; }
CLEANUP="$(fn cleanup_on_error)"; RESTORE="$(fn print_restore_steps)"; WAIT="$(fn wait_for_pending_reveals)"
KEEP="$(grep -E '^ROLLBACK_KEEP_DIRS=' "$S")"
for part in CLEANUP RESTORE WAIT KEEP; do [ -n "${!part}" ] && ok || bad "could not extract $part from $S"; done

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/install/external-adapter/scripts" "$T/backup" "$T/bin"
cat > "$T/install/start-arbiter.sh" <<'STUB'
#!/bin/bash
echo "STUB-START-CALLED"
STUB
chmod +x "$T/install/start-arbiter.sh"

# ── M24: cleanup_on_error ──
# cleanup WAS_RUNNING CODE_COPY_STARTED DEPENDENCIES_INSTALLED [BACKUP]
cleanup() {
    bash -c '
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$1"; eval "$2"; eval "$3"
        UPGRADE_IN_PROGRESS=1 TARGET_DIR="$4" ARBITER_WAS_RUNNING="$5" CODE_COPY_STARTED="$6" DEPENDENCIES_INSTALLED="$7" BACKUP_DIR="$8"
        cleanup_on_error
    ' _ "$KEEP" "$RESTORE" "$CLEANUP" "$T/install" "$1" "$2" "$3" "${4:-}" 2>&1
    echo "rc=$?"
}
out=$(cleanup 1 1 0)
hasnt "code copied, no deps: not restarted" "$out" "STUB-START-CALLED"
has   "code copied, no deps: says so"       "$out" "NOT restarted"
has   "code copied, no deps: how to finish" "$out" "npm install"
has   "code copied, no deps: exits 1"       "$out" "rc=1"
out=$(cleanup 1 0 0)
has   "failure before the copy: restarted (the old code is whole)" "$out" "STUB-START-CALLED"
out=$(cleanup 1 1 1)
has   "failure after the installs: restarted" "$out" "STUB-START-CALLED"
out=$(cleanup 0 1 0)
hasnt "a node that was down stays down" "$out" "STUB-START-CALLED"
hasnt "a node that was down: no restart text" "$out" "NOT restarted"

# The two markers are set where they mean it: before the first upgrade_component, after both installs.
first_copy=$(grep -nE '^upgrade_component ' "$S" | head -1 | cut -d: -f1)
mark_copy=$(grep -nE '^CODE_COPY_STARTED=1$' "$S" | cut -d: -f1)
mark_deps=$(grep -nE '^DEPENDENCIES_INSTALLED=1$' "$S" | cut -d: -f1)
last_install=$(grep -nE '^    cd "\$TARGET_(AI_NODE|EXTERNAL_ADAPTER)" && npm install$' "$S" | tail -1 | cut -d: -f1)
[ -n "$mark_copy" ] && [ "$mark_copy" -lt "$first_copy" ] && ok || bad "CODE_COPY_STARTED=1 (line ${mark_copy:-none}) is not before the first upgrade_component (line $first_copy)"
[ "$(grep -cE '^    cd "\$TARGET_(AI_NODE|EXTERNAL_ADAPTER)" && npm install$' "$S")" = 2 ] && ok || bad "expected the two npm install lines"
[ -n "$mark_deps" ] && [ "$mark_deps" -gt "$last_install" ] && ok || bad "DEPENDENCIES_INSTALLED=1 (line ${mark_deps:-none}) is not after the last npm install (line $last_install)"
[ "$(grep -cE '^(CODE_COPY_STARTED|DEPENDENCIES_INSTALLED)=0$' "$S")" = 2 ] && ok || bad "the two markers do not start at 0"

# ── M25: the restore keeps the live state ──
out=$(cleanup 1 1 0 "$T/backup")
hasnt "restore text: no rm -rf of the installation" "$out" "rm -rf $T/install &&"
hasnt "restore text: no plain copy over it"         "$out" "cp -r $T/backup $T/install"
for d in commit-store health-chains code-runner-state; do has "restore text keeps $d" "$out" "$d"; done
has "restore text: moves the failed tree aside" "$out" "mv $T/install $T/install.failed"
# and the printed steps do what they say: run them on a fixture.
mkdir -p "$T/r/install/commit-store" "$T/r/install/health-chains" "$T/r/install/ai-node" "$T/r/backup/commit-store" "$T/r/backup/ai-node" "$T/r/backup/code-runner-state"
echo new-commit > "$T/r/install/commit-store/0xnew.json"; echo old-commit > "$T/r/backup/commit-store/0xold.json"
echo registrations > "$T/r/install/health-chains/registrations.json"
echo new-code > "$T/r/install/ai-node/code"; echo old-code > "$T/r/backup/ai-node/code"; echo old-state > "$T/r/backup/code-runner-state/s"
printf '#!/bin/bash\nexit 0\n' > "$T/r/install/stop-arbiter.sh"; cp "$T/r/install/stop-arbiter.sh" "$T/r/backup/start-arbiter.sh"; chmod +x "$T/r/install/stop-arbiter.sh" "$T/r/backup/start-arbiter.sh"
steps=$(bash -c 'GREEN= YELLOW= RED= BLUE= NC=; eval "$1"; eval "$2"; print_restore_steps "$3" "$4"' _ "$KEEP" "$RESTORE" "$T/r/backup" "$T/r/install" | sed 1d | sed 's/ *#.*$//')
( set -e; eval "$steps" ) >/dev/null 2>&1 && ok || bad "the printed restore steps do not run: $steps"
[ "$(cat "$T/r/install/ai-node/code" 2>/dev/null)" = old-code ] && ok || bad "restore: the code is not the backup's"
[ -f "$T/r/install/commit-store/0xnew.json" ] && ok || bad "restore: the commit made after the backup is gone"
[ ! -e "$T/r/install/commit-store/0xold.json" ] && ok || bad "restore: the backup's commit store was merged in"
[ -f "$T/r/install/health-chains/registrations.json" ] && ok || bad "restore: health-chains was lost"
[ "$(cat "$T/r/install/code-runner-state/s" 2>/dev/null)" = old-state ] && ok || bad "restore: a state directory the failed tree does not have should come from the backup"
grep -q 'commit-store' "$ROOT/docs/maintenance/upgrading.md" && ! grep -qE '^rm -rf <install-dir>$' "$ROOT/docs/maintenance/upgrading.md" && ok || bad "upgrading.md still restores with rm -rf <install-dir>"

# ── M25: the wait before the stop ──
# The stub reads its exit code from a file, one per call, the last one repeating.
cat > "$T/install/external-adapter/scripts/pending-reveals.js" <<'STUB'
const fs = require('fs');
const file = process.env.REVEAL_RCS;
const codes = fs.readFileSync(file, 'utf8').trim().split(/\s+/);
const code = Number(codes.length > 1 ? codes.shift() : codes[0]);
fs.writeFileSync(file, codes.join(' '));
fs.appendFileSync(process.env.REVEAL_CALLS, 'x');
console.log(code === 0 ? 'No reveal pending.' : code === 1 ? '1 commit(s) wait for their reveal:' : 'Cannot read the commit store: EACCES');
process.exit(code);
STUB
printf '#!/bin/bash\necho "SLEEP $1" >> "$SLEEP_LOG"\n' > "$T/bin/sleep"; chmod +x "$T/bin/sleep"
# wait_run "RCS" [answer] [unattended=1] [limit] — then the lines the script has after the function
wait_run() {
    echo "$1" > "$T/rcs"; : > "$T/calls"; : > "$T/sleep.log"
    PATH="$T/bin:$PATH" REVEAL_RCS="$T/rcs" REVEAL_CALLS="$T/calls" SLEEP_LOG="$T/sleep.log" \
    VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS="${2:-}" VERDIKTA_UNATTENDED="${3:-1}" VERDIKTA_UPGRADE_REVEAL_WAIT="${4:-60}" \
    TARGET_EXTERNAL_ADAPTER="${5:-$T/install/external-adapter}" \
    bash -c '
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        source "$1/lib/prompts.sh"
        GREEN= YELLOW= RED= BLUE= NC=
        [ -n "$VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS" ] || unset VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS
        eval "$2"
        REVEAL_WAIT_RC=0
        wait_for_pending_reveals || REVEAL_WAIT_RC=$?
        echo "WAIT-RC=$REVEAL_WAIT_RC"
    ' _ "$ROOT" "$WAIT" 2>&1
    echo "calls=$(wc -c < "$T/calls" | tr -d ' ') sleeps=$(wc -l < "$T/sleep.log" | tr -d ' ')"
}
out=$(wait_run "0")
has   "none pending: goes on"        "$out" "WAIT-RC=0"
has   "none pending: one look"       "$out" "calls=1 sleeps=0"
hasnt "none pending: trap"           "$out" "TRAP-FIRED"
out=$(wait_run "1 1 0")
has   "pending, then revealed: goes on" "$out" "WAIT-RC=0"
has   "pending, then revealed: waited"  "$out" "calls=3 sleeps=2"
hasnt "exit 1 of the check is read, not trapped" "$out" "TRAP-FIRED"
out=$(wait_run "1" "" 1 60)
has   "still pending after the bound, unattended default: goes on, and says what it risks" "$out" "WAIT-RC=0"
has   "still pending: warns"         "$out" "can lose those reveals"
has   "the wait is bounded (60 s at 15 s a look)" "$out" "calls=5 sleeps=4"
out=$(wait_run "1" n 1 30)
has   "still pending, answer n: the upgrade stops" "$out" "WAIT-RC=1"
hasnt "answer n: trap"               "$out" "TRAP-FIRED"
out=$(wait_run "1" y 1 0)
has   "a wait of 0: one look, then the answer" "$out" "calls=1 sleeps=0"
out=$(wait_run "2" n)
has   "an unreadable store is not waited on, and is asked about" "$out" "WAIT-RC=1"
has   "an unreadable store: one look" "$out" "calls=1 sleeps=0"
out=$(wait_run "1" n 1 60 "$T/no-such-adapter")
has   "an installation without the script: goes on" "$out" "WAIT-RC=0"
has   "an installation without the script: never ran it" "$out" "calls=0"

# The script calls it before it stops the node, only for a running node, and stops with nothing changed on a no.
call=$(grep -nE '^    wait_for_pending_reveals \|\| REVEAL_WAIT_RC=\$\?$' "$S" | cut -d: -f1)
stop=$(grep -nE '^    "\$TARGET_DIR/stop-arbiter.sh"$' "$S" | head -1 | cut -d: -f1)
progress=$(grep -nE '^UPGRADE_IN_PROGRESS=1$' "$S" | cut -d: -f1)
[ -n "$call" ] && [ -n "$stop" ] && [ "$call" -lt "$stop" ] && ok || bad "wait_for_pending_reveals (line ${call:-none}) is not called before the stop (line ${stop:-none})"
[ -n "$call" ] && [ "$call" -lt "$progress" ] && ok || bad "the wait is after UPGRADE_IN_PROGRESS=1: a refusal would run the failure path"
grep -qE '^[[:space:]]*set \+e' "$S" && bad "upgrade-arbiter.sh has a set +e guard" || ok

# The wait says why it can time out: the adapter has no switch that refuses new commits while it
# serves reveals, so on a busy node the list never empties (second review 2026-12-09, item 5).
out=$(wait_run "1" y 1 30)
has "still pending: says a busy node keeps committing" "$out" "kept taking new requests during the wait"
has "still pending: a longer wait does not help"       "$out" "A longer wait (VERDIKTA_UPGRADE_REVEAL_WAIT) does not help"
has "at the start: the list may not empty"             "$out" "on a busy node the list may not empty"
out=$(wait_run "0")
hasnt "none pending: no explanation needed" "$out" "busy node"

# ── Second review 2026-12-09, item 4b: a failure inside a function ──
# Without errtrace the ERR trap does not fire there; errexit ends the script, and it ended with the
# node stopped and no message. The script's one EXIT trap now takes every way out. Run with the
# REAL cleanup_on_error, upgrade_exit_trap and trap lines.
EXITFN="$(fn upgrade_exit_trap)"
TRAPS="$(grep -E "^trap (cleanup_on_error ERR|upgrade_exit_trap EXIT|'exit [0-9]+' (INT|TERM|HUP))\$" "$S")"
[ -n "$EXITFN" ] && ok || bad "could not extract upgrade_exit_trap from $S"
[ "$(printf '%s\n' "$TRAPS" | wc -l | tr -d ' ')" = 5 ] && ok || bad "expected the ERR, EXIT, INT, TERM and HUP traps, got: $TRAPS"
[ "$(grep -cE '^trap .* EXIT$' "$S")" = 1 ] && ok || bad "more than one EXIT trap: the later one replaces upgrade_exit_trap"
grep -qE '^set -[a-zA-Z]*E|^set -o errtrace' "$S" && bad "upgrade-arbiter.sh turned errtrace on: cleanup_on_error would run inside every command substitution" || ok
# exit_run IN_PROGRESS WAS_RUNNING COPY DEPS BODY [LOCK_HELD]
exit_run() {
    bash -c '
        set -e
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$1"; eval "$2"; eval "$3"; eval "$4"
        release_code_runner_lock() { echo "LOCK-RELEASED"; }
        UPGRADE_IN_PROGRESS="$6" TARGET_DIR="$5" ARBITER_WAS_RUNNING="$7" CODE_COPY_STARTED="$8" DEPENDENCIES_INSTALLED="$9" BACKUP_DIR="" CODE_RUNNER_LOCK_HELD="${11:-0}"
        eval "$TRAPS_TEXT"
        eval "${10}"
        echo "REACHED-END"
    ' _ "$KEEP" "$RESTORE" "$CLEANUP" "$EXITFN" "$T/install" "$1" "$2" "$3" "$4" "$5" "${6:-0}" 2>&1
    echo "rc=$?"
}
export TRAPS_TEXT="$TRAPS"
IN_FN='step() { echo "in step"; false; echo "AFTER-FALSE"; }; step'
out=$(exit_run 1 1 0 0 "$IN_FN")
has   "failure in a function: reported"           "$out" "Upgrade failed"
has   "failure in a function: says where it stopped" "$out" "stopped before it finished (exit 1)"
has   "failure in a function, old code whole: node restarted" "$out" "STUB-START-CALLED"
has   "failure in a function: the script's status is kept" "$out" "rc=1"
hasnt "failure in a function: nothing after it ran" "$out" "AFTER-FALSE\|REACHED-END"
[ "$(grep -c 'Upgrade failed' <<<"$out")" = 1 ] && ok || bad "failure in a function: reported $(grep -c 'Upgrade failed' <<<"$out") times"
out=$(exit_run 1 1 1 0 "$IN_FN")
hasnt "failure in a function between copy and installs: not restarted" "$out" "STUB-START-CALLED"
has   "failure in a function between copy and installs: says so"       "$out" "NOT restarted"
out=$(exit_run 1 1 0 0 "false")
has   "failure at the top level: reported once" "$(grep -c 'Upgrade failed' <<<"$out")" "^1$"
has   "failure at the top level: restarted once" "$(grep -c 'STUB-START-CALLED' <<<"$out")" "^1$"
hasnt "failure at the top level: the exit trap adds nothing" "$out" "stopped before it finished"
out=$(exit_run 0 1 0 0 "$IN_FN")
hasnt "a failure before the upgrade began: no failure report" "$out" "Upgrade failed"
hasnt "a failure before the upgrade began: nothing started"   "$out" "STUB-START-CALLED"
out=$(exit_run 1 1 0 0 "exit 3")
has   "an explicit failing exit while in progress: reported, status kept" "$out" "rc=3"
has   "an explicit failing exit while in progress: reported" "$out" "Upgrade failed"
out=$(exit_run 1 1 0 0 "UPGRADE_IN_PROGRESS=0; exit 3")
hasnt "the follow-up exit 3 after a finished upgrade: no failure report" "$out" "Upgrade failed"
has   "the follow-up exit 3: status kept" "$out" "rc=3"
out=$(exit_run 1 1 0 0 "true")
has   "a clean end: nothing reported" "$out" "REACHED-END"
hasnt "a clean end: no report"        "$out" "Upgrade failed\|STUB-START-CALLED"
has   "a clean end: exit 0"           "$out" "rc=0"
# The code runner's lock is let go on every way out, after the report.
for body in "true" "false" "$IN_FN" 'kill -TERM $$; sleep 5'; do
    out=$(exit_run 1 1 0 0 "$body" 1)
    has "lock let go ($body)" "$out" "LOCK-RELEASED"
done
out=$(exit_run 1 1 0 0 "true" 0)
hasnt "no lock held: none let go" "$out" "LOCK-RELEASED"
# An interrupt takes the same path: bash alone would run the EXIT trap with the last status, often 0.
for sig in TERM INT HUP; do
    out=$(exit_run 1 1 0 0 "kill -$sig \$\$; sleep 5")
    has   "SIG$sig while in progress: reported"  "$out" "Upgrade failed"
    has   "SIG$sig while in progress: restarted" "$out" "STUB-START-CALLED"
    hasnt "SIG$sig: the script did not go on"    "$out" "REACHED-END"
done
out=$(exit_run 0 1 0 0 'kill -TERM $$; sleep 5')
hasnt "SIGTERM before the upgrade began: nothing reported" "$out" "Upgrade failed\|STUB-START-CALLED"
has   "SIGTERM: exit 143" "$out" "rc=143"

# ── Item 4a: components on different @verdikta/common releases are a failed upgrade ──
AGREE="$(awk '/^COMMON_AGREE_RC=0$/{p=1} /^# Synchronize ClassID model pools with models.ts/{p=0} p{print}' "$S")"
[ -n "$AGREE" ] && ok || bad "could not extract the same-version block from $S"
mkdir -p "$T/util"
printf '%s\n' 'console.error("@verdikta/common pins disagree: ai-node:1.10.0 (installed 1.9.0), external-adapter:1.10.0, code-runner:1.10.0"); process.exit(Number(process.env.AGREE_RC || 0));' > "$T/util/common-pin.js"
# agree_run AGREE_RC [OVERRIDE] [BACKUP]
agree_run() {
    AGREE_RC="$1" VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH="${2:-}" bash -c '
        set -e
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$1"; eval "$2"; eval "$3"; eval "$4"
        UPGRADE_IN_PROGRESS=1 TARGET_DIR="$5" UTIL_DIR="$6" ARBITER_WAS_RUNNING=1 CODE_COPY_STARTED=1 DEPENDENCIES_INSTALLED=1 BACKUP_DIR="$7"
        eval "$TRAPS_TEXT"
        eval "$8"
        echo "REACHED-END"
    ' _ "$KEEP" "$RESTORE" "$CLEANUP" "$EXITFN" "$T/install" "$T/util" "${3:-}" "$AGREE" 2>&1
    echo "rc=$?"
}
out=$(agree_run 0)
has   "one release: the upgrade goes on" "$out" "REACHED-END"
hasnt "one release: no failure"          "$out" "Upgrade failed"
out=$(agree_run 1 "" "$T/backup")
has   "mismatch: a failed upgrade"          "$out" "Upgrade failed"
has   "mismatch: exit 1"                    "$out" "rc=1"
hasnt "mismatch: the upgrade does not go on" "$out" "REACHED-END"
hasnt "mismatch: the node is NOT started, although its dependencies are installed" "$out" "STUB-START-CALLED"
has   "mismatch: says the node is not started and why" "$out" "The arbiter is NOT started: its components run different @verdikta/common releases"
has   "mismatch: names what disagrees (the tool's line)" "$out" "installed 1.9.0"
has   "mismatch: how to fix it in place"    "$out" "npm install in $T/install/ai-node"
has   "mismatch: how to check"              "$out" "common-pin.js --agree $T/install"
has   "mismatch: the restore steps"         "$out" "mv $T/install $T/install.failed"
has   "mismatch: names the override"        "$out" "VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1"
[ "$(grep -c 'Upgrade failed' <<<"$out")" = 1 ] && ok || bad "mismatch: reported $(grep -c 'Upgrade failed' <<<"$out") times"
out=$(agree_run 1 1)
has   "mismatch with the override: goes on" "$out" "REACHED-END"
has   "mismatch with the override: warns"   "$out" "VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1 is set"
hasnt "mismatch with the override: not a failure" "$out" "Upgrade failed"
out=$(agree_run 1 yes)
hasnt "the override is 1 and nothing else" "$out" "REACHED-END"
agree_line=$(grep -nE '^COMMON_AGREE_RC=0$' "$S" | cut -d: -f1); done_line=$(grep -nE '^UPGRADE_IN_PROGRESS=0$' "$S" | tail -1 | cut -d: -f1)
[ -n "$agree_line" ] && [ "$agree_line" -gt "$mark_deps" ] && [ "$agree_line" -lt "$done_line" ] && ok || bad "the same-version check is not between the installs and the end of the upgrade"

# ── Item 4c: upgrade_component removes nothing until the new component is whole ──
COMPONENT="$(fn upgrade_component)"
[ -n "$COMPONENT" ] && ok || bad "could not extract upgrade_component from $S"
grep -q '|| true' <<<"$(grep -E '^[[:space:]]*(cp|rm) ' <<<"$COMPONENT")" && bad "upgrade_component swallows a failed cp or rm again" || ok
grep -q 'mktemp -d)' <<<"$COMPONENT" && bad "upgrade_component keeps the preserved files in /tmp again" || ok
fixture() {
    rm -rf "$T/c"; mkdir -p "$T/c/src/sub" "$T/c/dst/node_modules/dep" "$T/c/dst/logs" "$T/c/dst/old-dir"
    echo new > "$T/c/src/app.js"; echo new > "$T/c/src/sub/x.js"; echo hidden > "$T/c/src/.nvmrc"; echo "FROM_SOURCE=1" > "$T/c/src/.env"
    mkdir -p "$T/c/src/node_modules/from-source"; echo src > "$T/c/src/node_modules/from-source/index.js"
    echo old > "$T/c/dst/app.js"; echo gone > "$T/c/dst/removed.js"; echo "SECRET=1" > "$T/c/dst/.env"; echo dep > "$T/c/dst/node_modules/dep/index.js"
    echo log > "$T/c/dst/logs/a.log"; echo 1 > "$T/c/dst/a.pid"; echo oldhidden > "$T/c/dst/.oldrc"
}
# component_run [PATH-PREFIX] -> output; the function is called as the script calls it, at the top level
component_run() {
    PATH="${1:+$1:}$PATH" bash -c '
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        GREEN= YELLOW= RED= BLUE= NC=
        eval "$1"
        upgrade_component "$2/src" "$2/dst" "AI Node" ".env.local .env logs node_modules *.pid"
        echo "REACHED-END"
    ' _ "$COMPONENT" "$T/c" 2>&1
    echo "rc=$?"
}
fixture; before="$(cd "$T/c/dst" && find . | sort | xargs -d '\n' ls -d | sort; cat "$T/c/dst/.env" "$T/c/dst/app.js")"
out=$(component_run)
has "replacement: finished" "$out" "REACHED-END"
[ "$(cat "$T/c/dst/app.js")" = new ] && [ -f "$T/c/dst/sub/x.js" ] && [ "$(cat "$T/c/dst/.nvmrc")" = hidden ] && ok || bad "replacement: the new source is not in place"
[ ! -e "$T/c/dst/removed.js" ] && [ ! -e "$T/c/dst/old-dir" ] && [ ! -e "$T/c/dst/.oldrc" ] && ok || bad "replacement: old files stayed"
[ "$(cat "$T/c/dst/.env")" = "SECRET=1" ] && ok || bad "replacement: the node's .env was not kept: $(cat "$T/c/dst/.env" 2>&1)"
[ -f "$T/c/dst/node_modules/dep/index.js" ] && [ -f "$T/c/dst/logs/a.log" ] && [ -f "$T/c/dst/a.pid" ] && ok || bad "replacement: node_modules, logs or the pid file were not kept"
[ ! -e "$T/c/dst/node_modules/from-source" ] && ok || bad "replacement: the source's node_modules was merged into the node's"
[ -z "$(find "$T/c/dst" -maxdepth 1 -name '.upgrade-stage.*')" ] && ok || bad "replacement: the staging directory was left behind"
# A full disk: the copy of the new source fails part way. Nothing may be removed, and the upgrade fails.
mkdir -p "$T/fullbin"
cat > "$T/fullbin/cp" <<'STUB'
#!/bin/bash
# writes part of the copy, then fails like a full disk
dest="${@: -1}"; mkdir -p "$dest" 2>/dev/null; echo partial > "$dest/app.js" 2>/dev/null
echo "cp: error writing '$dest/sub/x.js': No space left on device" >&2
exit 1
STUB
chmod +x "$T/fullbin/cp"
fixture
out=$(component_run "$T/fullbin")
hasnt "full disk: the upgrade does not go on" "$out" "REACHED-END"
has   "full disk: the failure reaches the ERR trap (the upgrade fails)" "$out" "TRAP-FIRED"
has   "full disk: the cause is shown"   "$out" "No space left on device"
has   "full disk: says nothing was removed" "$out" "Nothing was removed"
after="$(cd "$T/c/dst" && find . | sort | xargs -d '\n' ls -d | sort; cat "$T/c/dst/.env" "$T/c/dst/app.js")"
[ "$before" = "$after" ] && ok || bad "full disk: the old component changed: $(diff <(echo "$before") <(echo "$after") | head -5)"
[ "$(cat "$T/c/dst/removed.js" 2>/dev/null)" = gone ] && [ "$(cat "$T/c/dst/node_modules/dep/index.js" 2>/dev/null)" = dep ] && ok || bad "full disk: old files or node_modules are gone"
# A staging directory that cannot be made (disk full at the first byte): the same.
printf '#!/bin/bash\necho "mktemp: failed to create directory: No space left on device" >&2\nexit 1\n' > "$T/fullbin/mktemp"; chmod +x "$T/fullbin/mktemp"
fixture
out=$(component_run "$T/fullbin")
has   "no staging directory: the upgrade fails" "$out" "TRAP-FIRED"
has   "no staging directory: unchanged, and says so" "$out" "AI Node is unchanged"
[ "$(cat "$T/c/dst/.env")" = "SECRET=1" ] && [ "$(cat "$T/c/dst/app.js")" = old ] && ok || bad "no staging directory: the old component changed"
# A first installation of a component (no directory yet) still works, and a source file wins where nothing was kept.
rm -rf "$T/c/dst"
out=$(component_run)
has "a new component: finished" "$out" "REACHED-END"
[ "$(cat "$T/c/dst/.env")" = "FROM_SOURCE=1" ] && [ "$(cat "$T/c/dst/app.js")" = new ] && ok || bad "a new component: the source was not copied"

echo "upgrade-failure-safety: $pass passed, $fail failed"
[ "$fail" = 0 ]
