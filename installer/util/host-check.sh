#!/bin/bash
#
# Verdikta Arbiter - host acceptance for a code-review node
#
# Is this server fast enough, and large enough, to judge stake claims (code classes 133 and 134,
# or class 5555 with code review on)? Run it BEFORE anything is installed, and again whenever a
# node times out on claims. It reads the host's facts, runs two short speed checks, and ends in
# one verdict:
#
#   PASS      at or under the figures of a host that judges claims in time.
#   FAIL      a requirement is not met, or a speed check is at or beyond the figures of a host
#             that timed out on real claims. Do not install a code-review node here.
#   UNPROVEN  between the two: nobody has measured a host there. Or a check could not run.
#
# Why it exists: `code-review-sandbox.sh enable` ends in a conformance self-test, and that test
# measures a host against the class's 360 s cap, while a listing may ask for the 180 s floor
# (CLASS_TIME_FLOORS.runSeconds in @verdikta/common). A host can pass `enable` and still time out
# on every claim of a floor listing. One did (2026-12-22): it had cores and memory to spare and
# was slow at waking a process on another vCPU, which is what a gVisor sandbox does on nearly
# every system call of the code inside it.
#
# It installs nothing and changes no setting. It works in one temporary directory, which it
# removes. When no gVisor is on the host yet it downloads the pinned release there (SHA-512
# checked) for the quick check, unless --no-download. The quick check needs root or passwordless
# sudo; without it that check is "not run" and the verdict is UNPROVEN at best.
#
# Only Ubuntu is proven. On Debian the installer is known to stop at its Docker step, and the
# verdict says so. It also names any tool the sandbox's set-up needs that the host lacks, with its
# package: a minimal server image has no bzip2. (This script needs none: it unpacks gVisor with
# python3 where bzip2 is missing.)
#
# This file stands alone: it can be fetched and run with nothing else of the repository.
#
# Usage:
#   host-check.sh [--json] [--runs N] [--runsc PATH] [--no-download] [--no-gvisor]
#
#   --json         one JSON object on stdout in place of the text
#   --runs N       repeats of each speed check, 3 to 15 (default 5)
#   --runsc PATH   use this runsc for the quick check
#   --no-download  never download gVisor: without one on the host the quick check is not run
#   --no-gvisor    skip the quick check
#
# Exit codes: 0 PASS, 1 FAIL, 2 UNPROVEN, 64 misuse.
#
# Test hook: VERDIKTA_HOST_CHECK_MEASURED names a file of KEY=VALUE lines to judge in place of
# measuring this host (installer/tests/host-check.test.sh).
#

set -u
set -o pipefail

PATH="$PATH:/usr/sbin:/sbin"

# The gVisor release @verdikta/common pins and the SHA-512 of its x86_64 gvisor.tar.bz2: the
# same two values as code-review-sandbox.sh (installer/tests/host-check.test.sh holds them equal).
GVISOR_VERSION='20260921.0'
GVISOR_SHA512='7c899979bed334f0987888c41e545cede8e1f7e67a257978c8de244c3867e32bc30d08491e9af36720273c502acd01d8d86c9844ebcbe125790c43fe6bdf563e'
GVISOR_URL="https://storage.googleapis.com/gvisor/releases/release/${GVISOR_VERSION}/x86_64/gvisor.tar.bz2"

# ── What a code-review node needs ───────────────────────────────────────────────────────────
# Memory. The runner admits a run only while MemAvailable covers the run and its reserve
# (code-runner/src/admission.js): one sandbox is the class's 4,096 MiB, a claim with a fix patch
# holds two at once, and 1,280 MiB stays reserved for Chainlink (512), Postgres (256) and the
# AI Node (512). So 9,472 MiB must be available with the arbiter running, or every claim with a
# fix patch abstains; 5,376 MiB for a claim without one.
NEED_AVAILABLE_MB=9472
NEED_AVAILABLE_NO_FIX_MB=5376
# What a running arbiter takes before any claim (measured on a ten-job node: 1,287 MiB). Before
# an install the host's memory is judged as MemTotal less this.
ARBITER_OWN_MB=1300
# What to order: 12 GB is the least that passes, with about 1 GB to spare.
RECOMMENDED_TOTAL_MB=15000
# Disk. The sandbox's image is 40 GB by default and the image's filesystem keeps 10 GB free
# (code-review-sandbox.sh); the arbiter's own install, Docker images and logs take about 10 GB.
NEED_DISK_GB=60
NEED_DISK_WITH_IMAGE_GB=10
RECOMMENDED_DISK_GB=100
# vCPUs. Each sandbox may use 2 (the class's limit), a fix-patch claim holds two sandboxes.
NEED_VCPUS=4

# ── The speed bars: the hosts that have been measured ──────────────────────────────────────
# All ran the same check; two also ran the same runner, gVisor release and settings on real
# claims. On the first of those a claim's sandbox run takes 64 to 92 s; on the second 187 to
# 220 s, against the class's 180 s floor.
#                                           the host that works    the host that timed out
#   quick check (3,000 file writes, gVisor)      about 0.5 s            1.0 to 2.3 s
#   hand-over, two processes on two vCPUs        43 us                  125 to 450 us
# Hand-over on six hosts in all (2026-12-28): 11 to 16, 32 to 43, 43, 51 and 54 us on five
# that are not short of speed, and 125 us and up on the one that timed out. The PASS bar is
# above all five and less than half the lowest figure of the sixth. Provisional: no host
# between 54 and 125 us has been measured.
QUICK_PASS_S='0.5'
QUICK_FAIL_S='1.0'
HANDOVER_PASS_US='60'
HANDOVER_FAIL_US='125'
# Repeats that swing more than this (slowest over fastest) point to a shared CPU.
STEADY_RATIO='2.0'

JSON=0
RUNS=5
RUNSC_ARG=""
DOWNLOAD=1
GVISOR_CHECK=1

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --json) JSON=1; shift ;;
        --runs) shift; RUNS="${1:-}"; shift || true ;;
        --runsc) shift; RUNSC_ARG="${1:-}"; [ -z "$RUNSC_ARG" ] && { echo "--runsc needs a path" >&2; exit 64; }; shift ;;
        --no-download) DOWNLOAD=0; shift ;;
        --no-gvisor) GVISOR_CHECK=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 64 ;;
    esac
done
if ! [[ "$RUNS" =~ ^[0-9]{1,2}$ ]] || [ "$RUNS" -lt 3 ] || [ "$RUNS" -gt 15 ]; then
    echo "--runs needs a whole number from 3 to 15 (got [$RUNS])." >&2
    exit 64
fi

note() { [ "$JSON" = "1" ] || echo "$@" >&2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/verdikta-host-check.XXXXXX") || { echo "could not make a temporary directory" >&2; exit 64; }
SUDO=()
cleanup() {
    # A runsc state directory is root's when the quick check ran through sudo.
    if [ "${#SUDO[@]}" -gt 0 ]; then "${SUDO[@]}" rm -rf "$TMP" 2>/dev/null; fi
    rm -rf "$TMP" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

M="$TMP/measured"
: > "$M"
put() { printf '%s=%s\n' "$1" "$2" >> "$M"; }

have_root() {
    if [ "$(id -u)" = "0" ]; then return 0; fi
    if [ "${#SUDO[@]}" -gt 0 ]; then return 0; fi
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then SUDO=(sudo -n); return 0; fi
    return 1
}
as_root() { if [ "$(id -u)" = "0" ]; then "$@"; else "${SUDO[@]}" "$@"; fi; }

############################################
# Facts
############################################
measure_facts() {
    put arch "$(uname -m)"
    put kernel "$(uname -r)"
    put vcpus "$(nproc 2>/dev/null || echo 0)"
    put mem_total_mb "$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    put mem_available_mb "$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    local os=""
    if [ -r /etc/os-release ]; then os=$(. /etc/os-release 2>/dev/null; echo "${ID:-unknown} ${VERSION_ID:-}"); fi
    put os "${os:-unknown}"
    put cpu_model "$(awk -F': *' '/^model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null | tr -s ' ')"
    put virt "$(systemd-detect-virt 2>/dev/null || echo unknown)"
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then put systemd 1; else put systemd 0; fi
    put steal_pct "$(awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; if (t>0) printf "%.2f", 100*$9/t}' /proc/stat 2>/dev/null)"
    # The sandbox's disk image lives under /var/lib. Once it exists its 40 GB are already taken.
    local dir=/var/lib
    [ -d "$dir" ] || dir=/
    put disk_path "$dir"
    put disk_free_gb "$(df -BG --output=avail "$dir" 2>/dev/null | tail -1 | tr -dc 0-9)"
    if [ -e /var/lib/verdikta-code-runner.img ]; then put sandbox_image 1; else put sandbox_image 0; fi
    if have_root; then put root 1; else put root 0; fi
    if command -v docker >/dev/null 2>&1 || command -v dockerd >/dev/null 2>&1; then put docker 1; else put docker 0; fi
    put missing_tools "$(missing_tools)"
}

# The tools code-review-sandbox.sh needs and installs no package for (apt can restart Docker), less
# the ones the installer itself brings (Docker and Node). A minimal Ubuntu image has all of them but
# bzip2 (Ubuntu's own minimal cloud images of 22.04 and 24.04, read 2026-12-28). mkfs.ext4 is in
# sbin, which a non-root PATH can leave out. installer/tests/host-check.test.sh holds this list to
# the sandbox script's.
SANDBOX_TOOLS="ip curl tar bzip2 sha512sum fallocate mkfs.ext4 mount umount mountpoint findmnt df"
# The packages among theirs that the installer adds on a fresh host, with Docker's own prerequisites
# (installer/bin/setup-environment.sh, install_docker; the test holds the two together).
INSTALLER_ADDS="bzip2 curl"
missing_tools() {
    local tool out=""
    for tool in $SANDBOX_TOOLS; do
        PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin" command -v "$tool" >/dev/null 2>&1 || out="${out:+$out }$tool"
    done
    printf '%s' "$out"
}

############################################
# Hand-over between two processes on two vCPUs
############################################
# A byte goes back and forth over two pipes between a parent pinned to one vCPU and a child
# pinned to another; each round trip wakes a sleeping process on the other vCPU twice.
measure_handover() {
    if ! command -v python3 >/dev/null 2>&1; then put handover_skip "python3 is not installed"; return 0; fi
    local out
    out=$(python3 - "$RUNS" <<'PY' 2>"$TMP/handover.err"
import os, sys, time
runs = int(sys.argv[1])
N = 20000
cpus = sorted(os.sched_getaffinity(0))
if len(cpus) < 2:
    print("skip=this process may use only %d vCPU" % len(cpus)); sys.exit(0)
# Not the first vCPU when there is a choice: it takes most of the host's interrupts.
a, b = (cpus[1], cpus[2]) if len(cpus) >= 3 else (cpus[0], cpus[1])
def one():
    r1, w1 = os.pipe(); r2, w2 = os.pipe()
    kid = os.fork()
    if kid == 0:
        os.sched_setaffinity(0, {b})
        while True:
            x = os.read(r1, 1)
            if not x or x == b"q": os._exit(0)
            os.write(w2, x)
    os.sched_setaffinity(0, {a})
    for _ in range(2000):
        os.write(w1, b"x"); os.read(r2, 1)
    t = time.perf_counter()
    for _ in range(N):
        os.write(w1, b"x"); os.read(r2, 1)
    dt = time.perf_counter() - t
    os.write(w1, b"q"); os.waitpid(kid, 0)
    for fd in (r1, w1, r2, w2): os.close(fd)
    return dt / N * 1e6
vals = [one() for _ in range(runs)]
print("cpus=%d,%d" % (a, b))
print("runs=" + ",".join("%.1f" % v for v in vals))
PY
    ) || { put handover_skip "the check failed: $(head -c 200 "$TMP/handover.err" | tr '\n' ' ')"; return 0; }
    local skip cpus runs
    skip=$(printf '%s\n' "$out" | sed -n 's/^skip=//p')
    cpus=$(printf '%s\n' "$out" | sed -n 's/^cpus=//p')
    runs=$(printf '%s\n' "$out" | sed -n 's/^runs=//p')
    if [ -n "$skip" ] || [ -z "$runs" ]; then put handover_skip "${skip:-no result}"; return 0; fi
    put handover_cpus "$cpus"
    put handover_us "$runs"
}

############################################
# The quick check: 3,000 small file writes in a gVisor sandbox
############################################
# installer/docs/maintenance/code-review-sandbox.md, "A quick check", repeated. The sandbox's own
# start is outside the clock: bash's `time` wraps the loop alone.
find_runsc() {
    local c
    if [ -n "$RUNSC_ARG" ]; then
        [ -x "$RUNSC_ARG" ] || { put quick_skip "$RUNSC_ARG is not an executable file"; return 1; }
        RUNSC="$RUNSC_ARG"; put quick_source given; return 0
    fi
    for c in "/opt/gvisor/$GVISOR_VERSION/runsc" /opt/gvisor/*/runsc; do
        if [ -x "$c" ]; then RUNSC="$c"; put quick_source installed; return 0; fi
    done
    if [ "$DOWNLOAD" != "1" ]; then put quick_skip "no gVisor on this host, and --no-download"; return 1; fi
    local tool
    for tool in curl sha512sum; do
        command -v "$tool" >/dev/null 2>&1 || { put quick_skip "no gVisor on this host, and $tool is not installed to fetch one"; return 1; }
    done
    note "Downloading gVisor $GVISOR_VERSION into the temporary directory (removed afterwards)..."
    if ! curl -fsSL --retry 3 --max-time 300 -o "$TMP/gvisor.tar.bz2" "$GVISOR_URL"; then
        put quick_skip "could not download gVisor $GVISOR_VERSION"; return 1
    fi
    if ! (cd "$TMP" && echo "$GVISOR_SHA512  gvisor.tar.bz2" | sha512sum -c - >/dev/null 2>&1); then
        put quick_skip "the gVisor download does not match its pinned SHA-512"; return 1
    fi
    mkdir -p "$TMP/gvisor" && unpack_bz2 "$TMP/gvisor.tar.bz2" "$TMP/gvisor" || { put quick_skip "could not unpack gVisor"; return 1; }
    rm -f "$TMP/gvisor.tar.bz2"
    RUNSC="$TMP/gvisor/runsc"
    [ -x "$RUNSC" ] || { put quick_skip "the gVisor release holds no runsc"; return 1; }
    put quick_source downloaded
}

# Unpack a .tar.bz2 whose SHA-512 was just checked. A minimal server image has no bzip2, and this
# script installs nothing, so python3 (which the script needs anyway, and whose bz2 module such an
# image does have) reads the archive when bzip2 is not there.
unpack_bz2() {
    if command -v bzip2 >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
        tar -xjf "$1" -C "$2"
        return $?
    fi
    python3 -I - "$1" "$2" <<'UNPACK'
import sys, tarfile
with tarfile.open(sys.argv[1], "r:bz2") as archive:
    try:
        archive.extractall(sys.argv[2], filter="data")
    except TypeError:  # a python3 from before the filter argument
        archive.extractall(sys.argv[2])
UNPACK
}

quick_once() {
    # Prints the loop's seconds, or nothing: a time counts only when all 3,000 files are there, so a
    # sandbox whose writes fail fast can never look like a fast host. The sandbox's state goes in the
    # temporary directory.
    as_root "$RUNSC" --root "$TMP/runsc-root" --platform=systrap --network=none do /bin/bash -c \
        'd=$(mktemp -d) || exit 9; TIMEFORMAT=%R; t=$( { time (for i in $(seq 3000); do echo x > "$d/$i"; done) ; } 2>&1 | tail -n 1); n=$(ls "$d" | wc -l); rm -rf "$d"; if [ "$n" -eq 3000 ]; then echo "$t"; else echo "only $n of 3000 files were written" >&2; fi' \
        2>"$TMP/quick.err" | grep -E '^[0-9]+\.[0-9]+$' | tail -1
}

measure_quick() {
    if [ "$GVISOR_CHECK" != "1" ]; then put quick_skip "skipped (--no-gvisor)"; return 0; fi
    if [ "$(uname -m)" != "x86_64" ]; then put quick_skip "gVisor's release is x86_64, and this host is $(uname -m)"; return 0; fi
    if ! have_root; then put quick_skip "it needs root or passwordless sudo"; return 0; fi
    RUNSC=""
    find_runsc || return 0
    put quick_runsc "$RUNSC"
    put quick_gvisor "$("$RUNSC" --version 2>/dev/null | sed -n 's/^runsc version //p' | head -1)"
    local v i vals=""
    v=$(quick_once)   # one run that is not counted: the first start reads the binaries from disk
    if [ -z "$v" ]; then
        put quick_skip "the sandbox did not run: $(tail -c 300 "$TMP/quick.err" 2>/dev/null | tr '\n' ' ')"; return 0
    fi
    for i in $(seq "$RUNS"); do
        v=$(quick_once)
        [ -n "$v" ] || { put quick_skip "run $i of the sandbox gave no time: $(tail -c 300 "$TMP/quick.err" 2>/dev/null | tr '\n' ' ')"; return 0; }
        vals="${vals:+$vals,}$v"
    done
    put quick_s "$vals"
}

if ! command -v python3 >/dev/null 2>&1; then
    WHY="python3 is not installed: it times the hand-over and judges the figures, so nothing was measured"
    if [ "$JSON" = "1" ]; then
        printf '{"tool":"verdikta-host-check","version":1,"verdict":"unproven","reasons":["%s"],"facts":{},"checks":[],"speed":{}}\n' "$WHY"
    else
        echo "VERDICT: UNPROVEN"
        echo "$WHY."
    fi
    exit 2
fi

if [ -n "${VERDIKTA_HOST_CHECK_MEASURED:-}" ]; then
    cp "$VERDIKTA_HOST_CHECK_MEASURED" "$M" || exit 64
else
    note "Reading this host's facts..."
    measure_facts
    note "Timing the hand-over between two processes on two vCPUs ($RUNS runs)..."
    measure_handover
    note "Timing 3,000 file writes in a gVisor sandbox ($RUNS runs)..."
    measure_quick
fi

############################################
# The verdict
############################################
rc=0
python3 - "$M" "$JSON" <<PY || rc=$?
import json, sys
BARS = {
    "needAvailableMb": $NEED_AVAILABLE_MB, "needAvailableNoFixMb": $NEED_AVAILABLE_NO_FIX_MB, "arbiterOwnMb": $ARBITER_OWN_MB,
    "recommendedTotalMb": $RECOMMENDED_TOTAL_MB, "needDiskGb": $NEED_DISK_GB, "needDiskWithImageGb": $NEED_DISK_WITH_IMAGE_GB,
    "recommendedDiskGb": $RECOMMENDED_DISK_GB, "needVcpus": $NEED_VCPUS,
    "quickPassS": $QUICK_PASS_S, "quickFailS": $QUICK_FAIL_S, "handoverPassUs": $HANDOVER_PASS_US, "handoverFailUs": $HANDOVER_FAIL_US,
    "steadyRatio": $STEADY_RATIO,
}
INSTALLER_ADDS = "$INSTALLER_ADDS".split()
m = {}
for line in open(sys.argv[1]):
    k, sep, v = line.rstrip("\n").partition("=")
    if sep: m[k] = v
as_json = sys.argv[2] == "1"

def num(key):
    try: return float(m[key])
    except (KeyError, ValueError): return None
def floats(key):
    try: return [float(x) for x in m[key].split(",") if x != ""]
    except (KeyError, ValueError): return []
def median(xs):
    s = sorted(xs); n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0

checks = []
def check(cid, result, value, need, note=""):
    checks.append({"id": cid, "result": result, "value": value, "need": need, "note": note})

arch = m.get("arch", "")
check("arch", "pass" if arch == "x86_64" else "fail", arch or "unknown", "x86_64",
      "" if arch == "x86_64" else "the class platform is linux/amd64: its images do not run here")

os_name = m.get("os", "unknown").strip()
os_id, _, os_version = os_name.partition(" ")
try: os_major = int(os_version.split(".")[0])
except ValueError: os_major = None
# Only Ubuntu is proven: every arbiter that runs was installed on it. What is known of the others:
os_need = "Ubuntu 20.04 or newer"
has_docker = m.get("docker") == "1"
REINSTALL = "Reinstall the server as Ubuntu 22.04 or 24.04"
if os_id == "ubuntu" and os_major is not None and os_major >= 20:
    check("os", "pass", os_name, os_need)
elif os_id == "debian" and not has_docker:
    # installer/bin/setup-environment.sh, install_docker: for Debian it adds the UBUNTU package
    # repository of Docker with Debian's suite name, which that repository does not have, and the
    # package index update then fails.
    check("os", "fail", os_name, os_need,
          "only Ubuntu is proven, and on Debian the installer is known to stop at its Docker step: it adds Docker's Ubuntu package repository, which has no Debian release. %s" % REINSTALL)
elif os_id == "debian":
    check("os", "unproven", os_name, os_need,
          "only Ubuntu is proven. The installer's Docker step, which is known to fail on Debian, is skipped here because Docker is installed; nobody has run the rest of a code-review node on Debian. %s" % REINSTALL)
elif os_id == "ubuntu":
    # The installer's prerequisite check names Ubuntu 20.04 or newer, warns on anything else and goes on.
    check("os", "unproven", os_name, os_need,
          "older than the Ubuntu the installer lists: it warns and goes on, and nobody has run a code-review node on it. %s" % REINSTALL)
else:
    check("os", "fail", os_name, os_need, "only Ubuntu is proven, and the installer installs its packages with apt: it does not run here")

# The tools the sandbox's own script needs and installs no package for.
PACKAGE_OF = {"ip": "iproute2", "curl": "curl", "tar": "tar", "bzip2": "bzip2", "sha512sum": "coreutils", "fallocate": "util-linux",
              "mkfs.ext4": "e2fsprogs", "mount": "mount", "umount": "mount", "mountpoint": "util-linux", "findmnt": "util-linux", "df": "coreutils"}
missing_tools = [t for t in m.get("missing_tools", "").split() if t in PACKAGE_OF]
missing_packages = sorted(set(PACKAGE_OF[t] for t in missing_tools))
tools_need = "the tools the sandbox's set-up uses"
apt_line = "sudo apt-get install -y %s" % " ".join(missing_packages)
if "missing_tools" not in m:
    check("tools", "unproven", "not read", tools_need, "which tools are installed could not be read")
elif not missing_tools:
    check("tools", "pass", "all there", tools_need)
elif has_docker:
    check("tools", "unproven", "missing: %s" % ", ".join(missing_tools), tools_need,
          "the sandbox's set-up stops without %s, and nothing installs a package once Docker runs (apt can restart Docker). Install it first, at a quiet moment: %s" % (", ".join(missing_tools), apt_line))
elif all(pkg in INSTALLER_ADDS for pkg in missing_packages):
    # A fresh host: the installer adds them with Docker's own prerequisites, before any Docker exists.
    check("tools", "pass", "missing: %s" % ", ".join(missing_tools), tools_need,
          "the installer adds %s on a fresh host, with Docker; to add it yourself: %s" % (", ".join(missing_packages), apt_line))
else:
    left = [pkg for pkg in missing_packages if pkg not in INSTALLER_ADDS]
    check("tools", "unproven", "missing: %s" % ", ".join(missing_tools), tools_need,
          "the sandbox's set-up stops without %s, and the installer does not add %s. Install first: %s" % (", ".join(missing_tools), ", ".join(left), apt_line))

systemd = m.get("systemd") == "1"
check("systemd", "pass" if systemd else "fail", "yes" if systemd else "no", "yes",
      "" if systemd else "the sandbox's Docker daemon and disk are systemd units")

vcpus = num("vcpus")
check("vcpus", "unproven" if vcpus is None else ("pass" if vcpus >= BARS["needVcpus"] else "fail"),
      "unknown" if vcpus is None else int(vcpus), "%d or more, dedicated" % BARS["needVcpus"],
      "whether they are dedicated is what the speed checks measure: a plan's name is not the test")

total, avail = num("mem_total_mb"), num("mem_available_mb")
if total is None or avail is None:
    check("memory", "unproven", "unknown", "%d MiB available with the arbiter running" % BARS["needAvailableMb"], "/proc/meminfo could not be read")
else:
    # Before an install nothing of the arbiter is running yet; with one running MemAvailable is the lower figure.
    effective = int(min(avail, total - BARS["arbiterOwnMb"]))
    value = "%d MiB in all, %d MiB available now; %d MiB counted" % (total, avail, effective)
    need = "%d MiB available with the arbiter running" % BARS["needAvailableMb"]
    if effective >= BARS["needAvailableMb"]:
        spare = effective - BARS["needAvailableMb"]
        note = "%d MiB to spare" % spare
        if total < BARS["recommendedTotalMb"]: note += "; 16 GB is what to order"
        check("memory", "pass", value, need, note)
    elif effective >= BARS["needAvailableNoFixMb"]:
        check("memory", "fail", value, need, "every claim with a fix patch would abstain: it holds two sandboxes of 4,096 MiB and 1,280 MiB stays reserved")
    else:
        check("memory", "fail", value, need, "every claim would abstain: one sandbox is 4,096 MiB and 1,280 MiB stays reserved")

disk = num("disk_free_gb")
has_image = m.get("sandbox_image") == "1"
need_gb = BARS["needDiskWithImageGb"] if has_image else BARS["needDiskGb"]
disk_need = "%d GB free under %s%s" % (need_gb, m.get("disk_path", "/var/lib"), " (the sandbox's disk image is already there)" if has_image else "")
if disk is None:
    check("disk", "unproven", "unknown", disk_need, "the free space could not be read")
elif disk < need_gb:
    check("disk", "fail", "%d GB free" % disk, disk_need, "the sandbox's 40 GB image, the 10 GB it leaves free and the arbiter's own files do not fit")
else:
    check("disk", "pass", "%d GB free" % disk, disk_need,
          "" if has_image or disk >= BARS["recommendedDiskGb"] else "the installer warns under %d GB free" % BARS["recommendedDiskGb"])

quick = {"passAtS": BARS["quickPassS"], "failAtS": BARS["quickFailS"], "runsc": m.get("quick_runsc"), "gvisor": m.get("quick_gvisor"), "source": m.get("quick_source")}
qs = floats("quick_s")
if not qs:
    why = m.get("quick_skip", "not run")
    quick.update({"result": "unproven", "notRun": why})
    check("quick_check", "unproven", "not run", "%.1f s or less, and steady" % BARS["quickPassS"], why)
else:
    med, lo, hi = median(qs), min(qs), max(qs)
    swing = lo > 0 and hi / lo > BARS["steadyRatio"]
    if med >= BARS["quickFailS"]:
        result, note = "fail", "at or beyond the %.1f s of the host that timed out on real claims" % BARS["quickFailS"]
    elif med <= BARS["quickPassS"] and not swing:
        result, note = "pass", ""
    elif med <= BARS["quickPassS"]:
        result, note = "unproven", "the repeats swing from %.2f to %.2f s, which points to a shared CPU" % (lo, hi)
    else:
        result, note = "unproven", "between the %.1f s of the host that works and the %.1f s of the host that timed out" % (BARS["quickPassS"], BARS["quickFailS"])
    quick.update({"result": result, "runsS": qs, "medianS": round(med, 3), "minS": lo, "maxS": hi, "steady": not swing})
    check("quick_check", result, "median %.2f s (%.2f to %.2f over %d runs)" % (med, lo, hi, len(qs)), "%.1f s or less, and steady" % BARS["quickPassS"], note)

hand = {"passAtUs": BARS["handoverPassUs"], "failAtUs": BARS["handoverFailUs"], "cpus": m.get("handover_cpus")}
hs = floats("handover_us")
if not hs:
    why = m.get("handover_skip", "not run")
    hand.update({"result": "unproven", "notRun": why})
    check("handover", "unproven", "not run", "%d us or less" % BARS["handoverPassUs"], why)
else:
    med, lo, hi = median(hs), min(hs), max(hs)
    if med >= BARS["handoverFailUs"]:
        result, note = "fail", "at or beyond the %d us of the host that timed out on real claims" % BARS["handoverFailUs"]
    elif med <= BARS["handoverPassUs"]:
        result, note = "pass", ""
    else:
        result, note = "unproven", "between the %d us of the host that works and the %d us of the host that timed out" % (BARS["handoverPassUs"], BARS["handoverFailUs"])
    hand.update({"result": result, "runsUs": hs, "medianUs": round(med, 1), "minUs": lo, "maxUs": hi})
    check("handover", result, "median %.1f us (%.1f to %.1f over %d runs)" % (med, lo, hi, len(hs)), "%d us or less" % BARS["handoverPassUs"], note)

results = [c["result"] for c in checks]
verdict = "fail" if "fail" in results else ("unproven" if "unproven" in results else "pass")
reasons = ["%s: %s%s" % (c["id"], c["value"], ("; " + c["note"]) if c["note"] else "") for c in checks if c["result"] == verdict and verdict != "pass"]

facts = {
    "arch": arch or None, "os": os_name, "kernel": m.get("kernel"), "vcpus": None if vcpus is None else int(vcpus),
    "memTotalMb": None if total is None else int(total), "memAvailableMb": None if avail is None else int(avail),
    "diskFreeGb": None if disk is None else int(disk), "diskPath": m.get("disk_path"), "sandboxImagePresent": has_image,
    "cpuModel": m.get("cpu_model"), "virtualization": m.get("virt"), "systemd": systemd,
    "stealPctSinceBoot": num("steal_pct"), "root": m.get("root") == "1", "docker": has_docker,
    "missingTools": missing_tools, "missingPackages": missing_packages,
}
out = {"tool": "verdikta-host-check", "version": 1, "verdict": verdict, "reasons": reasons, "facts": facts,
       "checks": checks, "speed": {"quickCheck": quick, "handover": hand}, "bars": BARS}

if as_json:
    print(json.dumps(out))
else:
    print("Host acceptance for a Verdikta code-review node")
    print("  %s, %s, kernel %s, %s" % (facts["cpuModel"] or "unknown CPU", "virtualization " + (facts["virtualization"] or "unknown"), facts["kernel"] or "?", os_name))
    width = max(len(c["id"]) for c in checks)
    for c in checks:
        line = "  %-8s %-*s  %s  (needs %s)" % (c["result"].upper(), width, c["id"], c["value"], c["need"])
        print(line + ("\n           " + " " * width + c["note"] if c["note"] else ""))
    print("VERDICT: %s" % verdict.upper())
    if verdict == "pass":
        print("At or under the figures of a host that judges claims in time. The conformance self-test of the install still has to pass.")
    elif verdict == "fail":
        print("Do not install a code-review node here: a requirement is not met, or the host is as slow as one that timed out on real claims.")
    else:
        print("Not proven either way: between the host that works and the host that timed out, or a check could not run.")
        print("If the node is installed anyway, the self-test's canary run time and the first real claim decide.")
sys.exit({"pass": 0, "fail": 1, "unproven": 2}[verdict])
PY
exit "$rc"
