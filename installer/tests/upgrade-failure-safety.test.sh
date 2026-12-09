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

echo "upgrade-failure-safety: $pass passed, $fail failed"
[ "$fail" = 0 ]
