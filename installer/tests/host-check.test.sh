#!/bin/bash
# installer/util/host-check.sh: the verdict a host gets from what was measured on it, and
# `code-review-check.js timings`: how the canary's run time of the last self-test is judged.
# The REAL scripts; the measurements come from files (VERDIKTA_HOST_CHECK_MEASURED), so this
# runs anywhere with bash and python3. Two of the files are the two hosts that were measured
# on 2026-12-23: the one that judges claims in time and the one that timed out. What a real
# gVisor and a real pair of vCPUs give is not measured here.
# Run: bash installer/tests/host-check.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOL="$ROOT/util/host-check.sh"
CHECK="$ROOT/util/code-review-check.js"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if printf '%s\n' "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }
is()    { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT

# A host that meets every requirement; a case changes the lines it is about.
measured() { # measured FILE [KEY=VALUE ...]: later values win
    cat > "$1" <<'E'
arch=x86_64
kernel=5.4.0-105-generic
vcpus=8
mem_total_mb=24000
mem_available_mb=23100
os=ubuntu 20.04
cpu_model=Test CPU
virt=kvm
systemd=1
steal_pct=0.00
disk_path=/var/lib
disk_free_gb=320
sandbox_image=0
root=1
docker=0
missing_tools=
handover_cpus=1,2
handover_us=42.5,43.0,42.6,43.3,42.9
quick_source=installed
quick_runsc=/opt/gvisor/20260921.0/runsc
quick_gvisor=release-20260921.0
quick_s=0.48,0.50,0.47,0.49,0.50
E
    local f="$1" kv key; shift
    for kv in "$@"; do
        key="${kv%%=*}"
        grep -v "^$key=" "$f" > "$f.new"; mv "$f.new" "$f"
        [ "${kv#*=}" = "__unset__" ] || echo "$kv" >> "$f"
    done
}
run() { # run FILE [args]: sets OUT and RC
    RC=0
    OUT=$(VERDIKTA_HOST_CHECK_MEASURED="$1" bash "$TOOL" "${@:2}" 2>&1) || RC=$?
}
field() { printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); v=d
for k in sys.argv[1].split("."): v=v[k]
print(v)' "$1"; }
result_of() { printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); print([c["result"] for c in d["checks"] if c["id"]==sys.argv[1]][0])' "$1"; }

# 1. The host that works: PASS, exit 0, in text and in JSON.
measured "$T/good"
run "$T/good"
is "good host exit" "$RC" "0"
has "good host verdict" "$OUT" "^VERDICT: PASS$"
run "$T/good" --json
is "good host json exit" "$RC" "0"
is "good host json verdict" "$(field verdict)" "pass"
is "good host hand-over median" "$(field speed.handover.medianUs)" "42.9"
is "good host quick median" "$(field speed.quickCheck.medianS)" "0.49"
is "json is one line" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "1"

# 2. The host that timed out on real claims (its figures of 2026-12-23): FAIL on both speed checks,
#    though its cores, memory and disk pass. That is the case the conformance self-test missed.
measured "$T/slow" vcpus=6 mem_total_mb=11956 mem_available_mb=10669 disk_free_gb=67 sandbox_image=1 \
    handover_us=125.1,154.7,187.5,129.2,141.0 quick_s=1.0,2.0,1.4,1.2,1.9
run "$T/slow" --json
is "slow host exit" "$RC" "1"
is "slow host verdict" "$(field verdict)" "fail"
is "slow host hand-over" "$(result_of handover)" "fail"
is "slow host quick check" "$(result_of quick_check)" "fail"
is "slow host memory passes" "$(result_of memory)" "pass"
is "slow host vcpus pass" "$(result_of vcpus)" "pass"
is "slow host disk passes with the image there" "$(result_of disk)" "pass"
has "slow host says why" "$(field reasons)" "host that timed out"

# 3. Between the two hosts nobody has measured: UNPROVEN, exit 2, for either check alone.
measured "$T/mid1" handover_us=80,82,79,85,81
run "$T/mid1" --json
is "hand-over between the bars: exit" "$RC" "2"
is "hand-over between the bars: verdict" "$(field verdict)" "unproven"
measured "$T/mid2" quick_s=0.70,0.72,0.69,0.71,0.74
run "$T/mid2" --json
is "quick check between the bars" "$(field verdict)" "unproven"
# The bars themselves: at the pass figure it passes, at the fail figure it fails.
measured "$T/edge1" handover_us=60,60,60,60,60 quick_s=0.5,0.5,0.5,0.5,0.5
run "$T/edge1" --json; is "at the pass bars" "$(field verdict)" "pass"
measured "$T/edge1b" handover_us=61,61,61,61,61
run "$T/edge1b" --json; is "just above the hand-over pass bar" "$(field verdict)" "unproven"
# Hosts measured on 2026-12-28 that are not short of speed: each passes.
for us in 12.2 38 43 51 54; do
    measured "$T/ok" "handover_us=$us,$us,$us,$us,$us"
    run "$T/ok" --json; is "hand-over $us us" "$(result_of handover)" "pass"
done
measured "$T/edge2" handover_us=125,125,125,125,125
run "$T/edge2" --json; is "at the hand-over fail bar" "$(field verdict)" "fail"
measured "$T/edge3" quick_s=1.0,1.0,1.0,1.0,1.0
run "$T/edge3" --json; is "at the quick-check fail bar" "$(field verdict)" "fail"

# 4. Fast on the median and swinging widely: a shared CPU. Not a pass.
measured "$T/swing" quick_s=0.20,0.21,0.45,0.20,0.50
run "$T/swing" --json
is "swinging repeats" "$(result_of quick_check)" "unproven"
has "swinging repeats say so" "$OUT" "shared CPU"

# 5. A check that did not run can never be a PASS, and says why.
measured "$T/noroot" root=0 quick_s=__unset__ "quick_skip=it needs root or passwordless sudo"
run "$T/noroot" --json
is "no root: verdict" "$(field verdict)" "unproven"
has "no root: why" "$OUT" "needs root or passwordless sudo"
measured "$T/nohand" handover_us=__unset__ "handover_skip=python3 is not installed"
run "$T/nohand" --json
is "no hand-over: verdict" "$(field verdict)" "unproven"

# 6. Memory. With the arbiter running 9,472 MiB must be available: two sandboxes of 4,096 and the
#    1,280 reserve (code-runner/src/admission.js). An 8 GB host fails; a 12 GB host passes.
measured "$T/mem8" mem_total_mb=7950 mem_available_mb=7600
run "$T/mem8" --json
is "8 GB: memory" "$(result_of memory)" "fail"
is "8 GB: verdict" "$(field verdict)" "fail"
has "8 GB: a fix-patch claim abstains" "$OUT" "claim with a fix patch would abstain"
measured "$T/mem12" mem_total_mb=11956 mem_available_mb=11700
run "$T/mem12" --json
is "12 GB before an install: memory" "$(result_of memory)" "pass"
has "12 GB: what to order" "$OUT" "16 GB is what to order"
measured "$T/mem4" mem_total_mb=3900 mem_available_mb=3600
run "$T/mem4" --json
has "4 GB: every claim abstains" "$OUT" "every claim would abstain"
# A host with memory in all and little of it available (something else lives there) fails on what is available.
measured "$T/memused" mem_total_mb=32000 mem_available_mb=6000
run "$T/memused" --json
is "memory taken by something else" "$(result_of memory)" "fail"

# 7. The other requirements, each alone.
measured "$T/arm" arch=aarch64
run "$T/arm" --json; is "arm64" "$(result_of arch)" "fail"; is "arm64 verdict" "$(field verdict)" "fail"
measured "$T/cpu2" vcpus=2
run "$T/cpu2" --json; is "2 vCPUs" "$(result_of vcpus)" "fail"
measured "$T/disk" disk_free_gb=45
run "$T/disk" --json; is "45 GB free and no image yet" "$(result_of disk)" "fail"
measured "$T/disk2" disk_free_gb=45 sandbox_image=1
run "$T/disk2" --json; is "45 GB free with the image there" "$(result_of disk)" "pass"
measured "$T/os" "os=fedora 41"
run "$T/os" --json; is "an OS without apt" "$(result_of os)" "fail"
# Only Ubuntu is proven, and anything else says so plainly and is not a pass. Debian with Docker
# already installed is UNPROVEN; an Ubuntu before 20.04 too.
measured "$T/deb" "os=debian 13" "docker=1"
run "$T/deb" --json; is "Debian 13: os" "$(result_of os)" "unproven"; is "Debian 13: verdict" "$(field verdict)" "unproven"
has "Debian 13 with Docker: only Ubuntu is proven" "$OUT" "only Ubuntu is proven"
has "Debian 13 with Docker: what is known to break" "$OUT" "Docker step, which is known to fail on Debian, is skipped here because Docker is installed"
has "Debian 13 with Docker: what to do" "$OUT" "Reinstall the server as Ubuntu 22.04 or 24.04"
# A Debian host with no Docker: the installer is known to stop at its Docker step. FAIL, in those words.
measured "$T/deb0" "os=debian 13" "docker=0"
run "$T/deb0"
is "Debian 13 without Docker: exit" "$RC" "1"
has "Debian 13 without Docker: verdict" "$OUT" "^VERDICT: FAIL$"
has "Debian 13 without Docker: why" "$OUT" "on Debian the installer is known to stop at its Docker step: it adds Docker's Ubuntu package repository"
run "$T/deb0" --json; is "Debian 13 without Docker: json" "$(result_of os)" "fail"
measured "$T/deb12" "os=debian 12" "docker=0"; run "$T/deb12" --json; is "Debian 12 without Docker" "$(result_of os)" "fail"
has "Debian without Docker: says what to do" "$OUT" "Reinstall the server as Ubuntu 22.04 or 24.04"
measured "$T/u18" "os=ubuntu 18.04"
run "$T/u18" --json; is "Ubuntu 18.04" "$(result_of os)" "unproven"
has "Ubuntu 18.04: says it" "$OUT" "older than the Ubuntu the installer lists"
for v in 20.04 22.04 24.04; do measured "$T/u" "os=ubuntu $v"; run "$T/u" --json; is "Ubuntu $v" "$(result_of os)" "pass"; done
measured "$T/nosystemd" systemd=0
run "$T/nosystemd" --json; is "no systemd" "$(result_of systemd)" "fail"

# 8. Misuse, and the text it prints.
RC=0; OUT=$(bash "$TOOL" --frobnicate 2>&1) || RC=$?
is "unknown argument" "$RC" "64"
RC=0; OUT=$(bash "$TOOL" --runs 99 2>&1) || RC=$?
is "--runs out of range" "$RC" "64"
RC=0; OUT=$(bash "$TOOL" --help 2>&1) || RC=$?
is "--help exits 0" "$RC" "0"
has "--help names the verdicts" "$OUT" "UNPROVEN"
hasnt "--help prints no shell" "$OUT" "^set -u"

# 9. It pins the gVisor release the sandbox installs, by the same hash.
for name in GVISOR_VERSION GVISOR_SHA512; do
    a=$(grep -m1 "^$name=" "$TOOL"); b=$(grep -m1 "^$name=" "$ROOT/util/code-review-sandbox.sh")
    is "$name is code-review-sandbox.sh's" "$a" "$b"
    [ -n "$a" ] && ok || bad "$name is not set in host-check.sh"
done
# The memory figures are the runner's: one sandbox, and its default reserves.
CFG="$ROOT/../code-runner/src/config.js"
reserve=$(node -e '
  const s = require("fs").readFileSync(process.argv[1], "utf8");
  const n = (k) => Number(new RegExp(k + "\\x27, (\\d+)").exec(s)[1]);
  console.log(n("CODE_RUNNER_RESERVE_CHAINLINK_MB") + n("CODE_RUNNER_RESERVE_POSTGRES_MB") + n("CODE_RUNNER_RESERVE_AI_NODE_MB"));' "$CFG" 2>/dev/null)
is "the runner's default reserve" "$reserve" "1280"
is "host-check's figure for a fix-patch claim" "$(grep -m1 '^NEED_AVAILABLE_MB=' "$TOOL")" "NEED_AVAILABLE_MB=$((2 * 4096 + 1280))"
is "host-check's figure for a claim without one" "$(grep -m1 '^NEED_AVAILABLE_NO_FIX_MB=' "$TOOL")" "NEED_AVAILABLE_NO_FIX_MB=$((4096 + 1280))"
# Both installers copy it into the install directory, beside the sandbox tool.
has "install.sh copies it" "$(grep -c 'host-check.sh' "$ROOT/bin/install.sh")" "^[1-9]"
has "upgrade-arbiter.sh copies it" "$(grep -c 'host-check.sh' "$ROOT/bin/upgrade-arbiter.sh")" "^[1-9]"
# And the class listing a tool reads on an installed node.
for f in class-listing.js class-listing.json; do
    [ -f "$ROOT/util/$f" ] && ok || bad "$f is not in installer/util"
    has "install.sh copies $f" "$(grep -c "$f" "$ROOT/bin/install.sh")" "^[1-9]"
    has "upgrade-arbiter.sh copies $f" "$(grep -c "$f" "$ROOT/bin/upgrade-arbiter.sh")" "^[1-9]"
done

# 10. `code-review-check.js timings`: the canary's run time of the last self-test, against half the
#     class's floor. The floor is common's, read from the runner's own copy.
I="$T/install"
mkdir -p "$I/code-runner/node_modules/@verdikta/common" "$I/code-runner-state"
echo '{ "name": "@verdikta/common", "version": "9.9.9-test", "main": "index.js" }' > "$I/code-runner/node_modules/@verdikta/common/package.json"
echo 'module.exports = { codeReview: { CLASS_TIME_FLOORS: { runSeconds: 180 } } };' > "$I/code-runner/node_modules/@verdikta/common/index.js"
timings() { node "$CHECK" timings --install-dir "$I" "$@" 2>&1; }
tj() { timings | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]))' "$1"; }
is "no self-test yet" "$(tj recorded)" "False"
is "no self-test yet, in text: nothing" "$(timings --format text)" ""
echo '{ "canonical": true, "reportSha256": "x" }' > "$I/code-runner-state/conformance-last.json"
is "a self-test from before the time was kept" "$(tj recorded)" "False"
echo '{ "canonical": true, "timings": { "at": "2026-12-28T20:00:00.000Z", "runSeconds": [66.4], "listing": null } }' > "$I/code-runner-state/conformance-last.json"
is "66 s: recorded" "$(tj recorded)" "True"
is "66 s: verdict" "$(tj verdict)" "pass"
is "the bar is half the floor" "$(tj barSeconds)" "90"
has "66 s in text" "$(timings --format text)" "took 66.4 s"
hasnt "66 s in text is not slow" "$(timings --format text)" "SLOW"
echo '{ "canonical": true, "timings": { "at": "2026-12-28T20:00:00.000Z", "runSeconds": [140.2, 151], "listing": null } }' > "$I/code-runner-state/conformance-last.json"
is "the slowest run counts" "$(tj slowestRunSeconds)" "151"
is "151 s: verdict" "$(tj verdict)" "slow"
has "151 s in text" "$(timings --format text)" "^SLOW: that is above 90 s"
# A common with another floor moves the bar with it.
echo 'module.exports = { codeReview: { CLASS_TIME_FLOORS: { runSeconds: 360 } } };' > "$I/code-runner/node_modules/@verdikta/common/index.js"
is "another floor, another bar" "$(tj verdict)" "pass"

# 11. Without python3 nothing can be timed or judged: UNPROVEN, exit 2, before any measuring, and
#     --json is still one JSON object (a tool reads it). A PATH with bash's own tools and no python3.
NOPY="$T/nopy"; mkdir -p "$NOPY"
for tool in bash sed mktemp rm cat cp grep awk uname id tr head tail wc ls df sleep; do
    src=$(command -v "$tool" 2>/dev/null) && ln -sf "$src" "$NOPY/$tool"
done
RC=0; OUT=$(PATH="$NOPY" bash "$TOOL" --json 2>/dev/null) || RC=$?
is "no python3: exit" "$RC" "2"
is "no python3: still JSON, unproven" "$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])')" "unproven"
has "no python3: says why" "$OUT" "python3 is not installed"
RC=0; OUT=$(PATH="$NOPY" bash "$TOOL" 2>/dev/null) || RC=$?
has "no python3: text" "$OUT" "^VERDICT: UNPROVEN$"

# 12. The quick check counts a time only when all 3,000 files were written: its sandbox command,
#     run here in a plain shell, prints a time for a loop that worked and nothing for one that did not.
QUICK=$(sed -n "/^quick_once() {/,/^}/p" "$TOOL" | grep -o "'d=\$(mktemp -d).*fi'" | sed "s/^'//; s/'\$//")
[ -n "$QUICK" ] && ok || bad "could not read the quick check's sandbox command"
got=$(bash -c "$QUICK" 2>/dev/null)
if printf '%s' "$got" | grep -qE '^[0-9]+\.[0-9]+$'; then ok; else bad "the quick check's loop printed [$got], not a time"; fi
# The same command with a directory nothing can be written to: no time.
BROKEN=$(printf '%s' "$QUICK" | sed 's#d=$(mktemp -d) || exit 9#d=/nonexistent-verdikta-host-check#')
got=$(bash -c "$BROKEN" 2>/dev/null)
is "failed writes give no time" "$got" ""

# 13. The tools the sandbox's set-up needs and installs no package for. A minimal Ubuntu image has no
#     bzip2 (the first v2 host, 2026-12-28). On a fresh host the installer adds it with Docker, so
#     that is a PASS that names it; once Docker runs nothing installs a package, so it is UNPROVEN
#     and says what to run. A release that could not read the tools is never a PASS.
measured "$T/nobz" "missing_tools=bzip2" "docker=0"
run "$T/nobz"
is "bzip2 missing on a fresh host: exit" "$RC" "0"
has "bzip2 missing on a fresh host: named" "$OUT" "missing: bzip2"
has "bzip2 missing on a fresh host: who adds it" "$OUT" "the installer adds bzip2 on a fresh host, with Docker"
has "bzip2 missing on a fresh host: the command" "$OUT" "sudo apt-get install -y bzip2"
run "$T/nobz" --json
is "bzip2 missing on a fresh host: json verdict" "$(field verdict)" "pass"
is "bzip2 missing: missingTools" "$(field facts.missingTools)" "['bzip2']"
is "bzip2 missing: missingPackages" "$(field facts.missingPackages)" "['bzip2']"
measured "$T/nobz1" "missing_tools=bzip2" "docker=1"
run "$T/nobz1"
is "bzip2 missing beside a running Docker: exit" "$RC" "2"
has "bzip2 missing beside a running Docker: why" "$OUT" "nothing installs a package once Docker runs"
measured "$T/more" "missing_tools=ip mkfs.ext4 findmnt mountpoint made-up-tool" "docker=0"
run "$T/more" --json
is "several tools: their packages, once each, and nothing that is not a tool of the list" "$(field facts.missingPackages)" "['e2fsprogs', 'iproute2', 'util-linux']"
# A tool whose package the installer does not add is never a pass, fresh host or not.
is "a package the installer does not add: not a pass" "$(result_of tools)" "unproven"
has "a package the installer does not add: named" "$OUT" "the installer does not add e2fsprogs, iproute2, util-linux. Install first: sudo apt-get install -y e2fsprogs iproute2 util-linux"
measured "$T/mix" "missing_tools=bzip2 ip" "docker=0"
run "$T/mix" --json
is "one it adds and one it does not: not a pass" "$(result_of tools)" "unproven"
has "one it adds and one it does not: only the other is named as not added" "$OUT" "the installer does not add iproute2. Install first: sudo apt-get install -y bzip2 iproute2"
measured "$T/unread" "missing_tools=__unset__"
run "$T/unread" --json
is "tools not read: never a pass" "$(result_of tools)" "unproven"
measured "$T/all"; run "$T/all" --json
is "all tools there" "$(result_of tools)" "pass"
is "all tools there: nothing missing" "$(field facts.missingPackages)" "[]"
# The list is the sandbox script's own, less what the installer brings itself (Docker and Node).
SANDBOX_NEEDS=$(sed -n 's/^    for tool in \(dockerd .*\); do$/\1/p' "$ROOT/util/code-review-sandbox.sh" | tr ' ' '\n' | grep -vE '^(dockerd|containerd|docker|node|npm)$' | tr '\n' ' ' | sed 's/ $//')
[ -n "$SANDBOX_NEEDS" ] && ok || bad "could not read code-review-sandbox.sh's tool list"
is "the same tools as code-review-sandbox.sh needs" "$(sed -n 's/^SANDBOX_TOOLS="\(.*\)"$/\1/p' "$TOOL")" "$SANDBOX_NEEDS"
# And the installer's Docker step, the one place a fresh host gets packages, installs what the
# check says it adds (INSTALLER_ADDS): no more and no less of the sandbox's packages.
DOCKER_STEP=$(sed -n '/^install_docker() {/,/^}/p' "$ROOT/bin/setup-environment.sh")
ADDS=$(sed -n 's/^INSTALLER_ADDS="\(.*\)"$/\1/p' "$TOOL")
[ -n "$ADDS" ] && ok || bad "INSTALLER_ADDS not found in host-check.sh"
for pkg in $ADDS; do has "setup-environment.sh installs $pkg with Docker's prerequisites" "$DOCKER_STEP" "^ *$pkg\( \\\\\)\{0,1\}\$"; done
for pkg in iproute2 tar coreutils util-linux e2fsprogs mount; do
    case " $ADDS " in *" $pkg "*) has "setup-environment.sh installs $pkg" "$DOCKER_STEP" "^ *$pkg " ;; *) hasnt "host-check does not claim $pkg" "$ADDS" "$pkg" ;; esac
done
# On this machine, with the real fact gathering: every tool it reports missing is one of the list.
REAL_MISSING=$(bash -c "$(sed -n '/^SANDBOX_TOOLS=/,/^}/p' "$TOOL"); missing_tools")
for t in $REAL_MISSING; do
    case " $SANDBOX_NEEDS " in *" $t "*) ok ;; *) bad "missing_tools named [$t], which is not a tool of the list" ;; esac
done

# 14. gVisor is unpacked without bzip2 when the host has none: python3 reads the archive. The real
#     function, on an archive made here, with bzip2 on the PATH and with a PATH that has none.
UNPACK=$(sed -n '/^unpack_bz2() {/,/^}/p' "$TOOL")
[ -n "$UNPACK" ] && ok || bad "unpack_bz2 not found in host-check.sh"
mkdir -p "$T/src" && printf '#!/bin/sh\necho runsc version release-test\n' > "$T/src/runsc" && chmod 755 "$T/src/runsc"
python3 - "$T/src" "$T/g.tar.bz2" <<'PYEOF'
import sys, tarfile
with tarfile.open(sys.argv[2], "w:bz2") as t:
    t.add(sys.argv[1] + "/runsc", arcname="runsc")
PYEOF
# A PATH with everything of this one but bzip2.
mkdir -p "$T/nobzip2"
IFS=: read -r -a DIRS <<< "$PATH"
for d in "${DIRS[@]}"; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        b=$(basename "$f")
        [ "$b" = "bzip2" ] || [ -e "$T/nobzip2/$b" ] || ln -s "$f" "$T/nobzip2/$b" 2>/dev/null
    done
done
if PATH="$T/nobzip2" command -v bzip2 >/dev/null 2>&1; then bad "the test's PATH still has bzip2"; else ok; fi
mkdir -p "$T/out-py"
if PATH="$T/nobzip2" bash -c "$UNPACK"'; unpack_bz2 "$1" "$2"' _ "$T/g.tar.bz2" "$T/out-py"; then ok; else bad "unpack without bzip2 failed"; fi
is "unpacked without bzip2: runsc runs" "$("$T/out-py/runsc" 2>/dev/null)" "runsc version release-test"
if command -v bzip2 >/dev/null 2>&1; then
    mkdir -p "$T/out-tar"
    if bash -c "$UNPACK"'; unpack_bz2 "$1" "$2"' _ "$T/g.tar.bz2" "$T/out-tar"; then ok; else bad "unpack with bzip2 failed"; fi
    is "unpacked with bzip2: runsc runs" "$("$T/out-tar/runsc" 2>/dev/null)" "runsc version release-test"
fi
# A file that is not an archive is a failure, not an empty directory taken for gVisor.
echo "not an archive" > "$T/bad.tar.bz2"; mkdir -p "$T/out-bad"
if PATH="$T/nobzip2" bash -c "$UNPACK"'; unpack_bz2 "$1" "$2"' _ "$T/bad.tar.bz2" "$T/out-bad" 2>/dev/null; then bad "a broken archive unpacked"; else ok; fi
# The download step asks for no bzip2 any more.
hasnt "the download step does not require bzip2" "$(sed -n '/^find_runsc() {/,/^}/p' "$TOOL")" "for tool in curl tar bzip2"

echo "host-check: $pass passed, $fail failed"
[ "$fail" = "0" ]
