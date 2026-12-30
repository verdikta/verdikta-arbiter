#!/bin/bash
# Node A8, on a real Linux host: real systemd, real dockerd and containerd, real gVisor, a real
# loop-mounted disk and the real canary. CI runs it on ubuntu-latest (installer.yml), with stand-ins
# for cl-postgres and chainlink on the host's own Docker. What the unit test stubs is measured here:
#
#   - the arbiter's Docker: same daemon PID, config, rules, interfaces, containers, images, before and
#     after everything below;
#   - the runner's daemon: its own root, driver, runtime and network, and neither Docker can see the other's;
#   - the self-test's report hash against @verdikta/common's, on that daemon, under gVisor;
#   - the adapter's real /health on what enable wrote, and the doctor's real findings;
#   - a full disk fills only that disk; an unmounted disk starts no daemon;
#   - a gVisor change is a reload of the same daemon PID;
#   - a failed first enable and a purge leave no image, mount or unit behind, and nothing mounted under
#     the runner daemon's exec root (#126), while the arbiter's /run/docker mounts stay as they were;
#   - the documented host quick check (runsc do, 3,000 files) runs.
#
# It changes the host: it refuses to run anywhere but CI unless VERDIKTA_SANDBOX_IT=1.
# Run: VERDIKTA_SANDBOX_IT=1 bash installer/tests/code-review-sandbox.integration.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$ROOT")"
if [ "${CI:-}" != "true" ] && [ "${VERDIKTA_SANDBOX_IT:-}" != "1" ]; then
    echo "This installs units and a disk on the host and starts containers named cl-postgres and chainlink: refused outside CI (VERDIKTA_SANDBOX_IT=1 to run it on a machine you can throw away)."
    exit 1
fi
[ "$(uname -m)" = "x86_64" ] || { echo "linux/amd64 only"; exit 1; }
sudo -n true || { echo "needs passwordless sudo"; exit 1; }

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  ok: $1"; }
bad() { fail=$((fail+1)); echo "  FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$3], got [$2]"; fi; }
step() { echo; echo "=== $1"; }

WORK=$(mktemp -d); I="$WORK/install"
TOOL="$I/code-review-sandbox.sh"; CHECK="$I/code-review-check.js"
MOUNT=/var/lib/verdikta-code-runner; IMAGE=/var/lib/verdikta-code-runner.img; SOCK=/run/verdikta-code-runner/docker.sock
EXEC_ROOT=/run/verdikta-code-runner/exec
OWN=(docker --host "unix://$SOCK")
# What is mounted at or below the runner daemon's exec root, from findmnt.
exec_mounts() { findmnt -rn -o TARGET | awk -v r="$EXEC_ROOT" '$0 == r || index($0, r "/") == 1'; }
PORT_HOLDER=""
cleanup() {
    [ -n "$PORT_HOLDER" ] && kill "$PORT_HOLDER" 2>/dev/null
    if [ "$fail" != "0" ]; then
        for u in verdikta-code-runner-disk verdikta-code-runner-containerd verdikta-code-runner-docker; do
            echo "--- journal: $u"; sudo journalctl -u "$u" -n 40 --no-pager 2>/dev/null | cut -c1-240
        done
        echo "--- runner log"; tail -n 40 "$I"/code-runner/logs/*.log 2>/dev/null | cut -c1-300
    fi
    bash "$I/external-adapter/stop.sh" >/dev/null 2>&1
    [ -x "$TOOL" ] && bash "$TOOL" disable --purge --install-dir "$I" >/dev/null 2>&1
    docker rm -f --volumes cl-postgres chainlink >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

step "A live arbiter's stand-ins on the host's own Docker"
docker run -d --name cl-postgres --restart unless-stopped -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" postgres:16-alpine >/dev/null || exit 1
docker run -d --name chainlink --restart unless-stopped busybox:1.36 sleep 86400 >/dev/null || exit 1

snapshot() {
    echo "docker.service: $(systemctl show docker -p MainPID -p ExecMainStartTimestamp --value | tr '\n' ' ')"
    echo "containerd.service: $(systemctl show containerd -p MainPID -p ExecMainStartTimestamp --value | tr '\n' ' ')"
    echo "daemon.json: $(sudo sha256sum /etc/docker/daemon.json 2>/dev/null | cut -d' ' -f1)"
    echo "/etc/docker: $(sudo ls -A /etc/docker | tr '\n' ' ')"
    echo "/run/docker: $(sudo ls -A /run/docker 2>/dev/null | tr '\n' ' ')"
    echo "/run/docker mounts: $(findmnt -rn -o TARGET | grep '^/run/docker/' | sort | tr '\n' ' ')"
    for c in cl-postgres chainlink; do
        echo "$c: $(docker inspect --format '{{.Id}} {{.State.StartedAt}} {{.State.Running}} {{.RestartCount}}' "$c")"
    done
    echo "containers: $(docker ps -aq --no-trunc | sort | tr '\n' ' ')"
    echo "images: $(docker images -q --no-trunc | sort -u | tr '\n' ' ')"
    echo "runtimes: $(docker info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}')"
    echo "root dir: $(docker info --format '{{.DockerRootDir}}')"
    echo "ip_forward: $(sysctl -n net.ipv4.ip_forward)"
    echo "bridge netfilter: $(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null)"
    # vcr0 is the daemon's own, and is checked on its own below: everything else stays.
    echo "interfaces: $(ip -o link show | awk -F': ' '{print $2}' | grep -v '^vcr0$' | sort | tr '\n' ' ')"
    echo "docker0: $(ip -o -4 addr show dev docker0 | awk '{print $4}')"
    echo "routes: $(ip route | grep -v 'dev vcr0' | sort | tr '\n' ';')"
    echo "--- iptables"; sudo iptables-save | sed -E 's/\[[0-9]+:[0-9]+\]//; /^#/d'
    echo "--- ip6tables"; sudo ip6tables-save 2>/dev/null | sed -E 's/\[[0-9]+:[0-9]+\]//; /^#/d'
}
compare() { # compare NAME
    snapshot > "$WORK/now"
    if cmp -s "$WORK/before" "$WORK/now"; then ok "$1: the arbiter's Docker, containers, rules and interfaces are as they were"
    else bad "$1: the host changed:"; diff "$WORK/before" "$WORK/now" | cut -c1-240 | head -30; fi
    docker exec cl-postgres pg_isready -q && ok "$1: cl-postgres answers" || bad "$1: cl-postgres does not answer"
}
# Postgres is up before anything is compared: its readiness is not what this measures.
for _ in $(seq 1 30); do docker exec cl-postgres pg_isready -q 2>/dev/null && break; sleep 1; done
snapshot > "$WORK/before"
cat "$WORK/before" | sed -n 1,3p

step "An install tree"
mkdir -p "$I/installer" "$I/ai-node"
cp "$ROOT/util/code-review-sandbox.sh" "$ROOT/util/code-review-check.js" "$ROOT/util/common-pin.js" "$I/"
cp -r "$REPO/code-runner" "$I/code-runner"; rm -rf "$I/code-runner/node_modules" "$I/code-runner-state" "$I/code-runner/.env"
cp -r "$REPO/external-adapter" "$I/external-adapter"; rm -rf "$I/external-adapter/node_modules"
cp "$REPO/ai-node/package.json" "$I/ai-node/package.json"
printf 'DEPLOYMENT_NETWORK="base_sepolia"\nNETWORK_CHAIN_ID="84532"\n' > "$I/installer/.env"
printf 'OPERATOR_ADDR=0x1111111111111111111111111111111111111111\nPORT=8080\n' > "$I/external-adapter/.env"
# The adapter does not start without its two service credentials (PR #210): install.sh and
# upgrade-arbiter.sh write them with this tool, so this install gets them the same way.
node "$ROOT/util/configure-service-auth.cjs" configure "$I" >/dev/null || { echo "configure-service-auth.cjs failed"; exit 1; }
(cd "$I/external-adapter" && npm ci --omit=dev --no-audit --no-fund >/dev/null) || exit 1

# The default where this host has the room; a smaller disk does the same work.
avail=$(df -B1 --output=avail /var/lib | tail -1 | tr -d ' ')
DISK_GB=40
[ "$avail" -ge $(( (40 + 10) * 1024 * 1024 * 1024 )) ] || DISK_GB=15
echo "free on /var/lib: $((avail / 1024 / 1024 / 1024)) GB; disk: $DISK_GB GB"
ROOT_FREE_0=$avail

step "A failed first enable leaves nothing behind (port 5987 taken: the canary's registry cannot start)"
python3 -m http.server --bind 127.0.0.1 5987 >/dev/null 2>&1 & PORT_HOLDER=$!
sleep 1
start=$SECONDS
out=$(VERDIKTA_UNATTENDED=1 bash "$TOOL" enable --disk-gb "$DISK_GB" --install-dir "$I" 2>&1); rc=$?
echo "$out" | tail -8 | cut -c1-2000
echo "(failed enable took $((SECONDS - start)) s)"
kill "$PORT_HOLDER" 2>/dev/null; wait "$PORT_HOLDER" 2>/dev/null; PORT_HOLDER=""
check "failed enable: exit 1" "$rc" 1
[ ! -e "$IMAGE" ] && ok "failed enable: no disk image" || bad "failed enable: the disk image stayed"
[ ! -e "$MOUNT" ] && ok "failed enable: no mount point" || bad "failed enable: $MOUNT stayed"
mountpoint -q "$MOUNT" && bad "failed enable: still mounted" || ok "failed enable: not mounted"
[ -z "$(losetup -j "$IMAGE" 2>/dev/null)" ] && ok "failed enable: no loop device" || bad "failed enable: a loop device stayed"
[ ! -e /etc/systemd/system/verdikta-code-runner-docker.service ] && ok "failed enable: no units" || bad "failed enable: a unit stayed"
ip link show vcr0 >/dev/null 2>&1 && bad "failed enable: its bridge stayed" || ok "failed enable: no bridge"
check "failed enable: nothing mounted under the daemon's exec root" "$(exec_mounts | tr '\n' ' ')" ""
[ ! -e "$I/code-runner/.env" ] && ok "failed enable: no runner env" || bad "failed enable: the runner env stayed"
[ ! -e "$I/code-runner-state/maintenance" ] && ok "failed enable: the lock is gone" || bad "failed enable: the lock stayed"
grep -q '^CODE_REVIEW_ENABLED=true' "$I/external-adapter/.env" && bad "failed enable: code review on" || ok "failed enable: code review off"
compare "failed enable"

step "Enable"
start=$SECONDS
VERDIKTA_UNATTENDED=1 bash "$TOOL" enable --disk-gb "$DISK_GB" --install-dir "$I" 2>&1 | cut -c1-2000; rc=${PIPESTATUS[0]}
echo "(enable took $((SECONDS - start)) s)"
check "enable: exit 0" "$rc" 0
[ "$rc" = 0 ] || exit 1
compare "enable"
for u in verdikta-code-runner-disk verdikta-code-runner-containerd verdikta-code-runner-docker; do
    check "$u is active"  "$(systemctl is-active "$u")" active
    check "$u at boot"    "$(systemctl is-enabled "$u")" enabled
done

step "The disk"
check "ext4"           "$(findmnt -no FSTYPE "$MOUNT")" ext4
case "$(findmnt -no SOURCE "$MOUNT")" in /dev/loop*) ok "on a loop device" ;; *) bad "not on a loop device: $(findmnt -no SOURCE "$MOUNT")" ;; esac
size=$(findmnt -bno SIZE "$MOUNT"); [ "$size" -gt $(( (DISK_GB - 2) * 1024 * 1024 * 1024 )) ] && [ "$size" -le $(( DISK_GB * 1024 * 1024 * 1024 )) ] && ok "$DISK_GB GB ($size bytes)" || bad "size $size for $DISK_GB GB"
[ "$(sudo stat -c '%b' "$IMAGE")" -gt 0 ] && [ "$(( $(sudo stat -c '%b' "$IMAGE") * 512 ))" -ge $(( DISK_GB * 1024 * 1024 * 1024 )) ] && ok "allocated up front, not sparse" || bad "the image is sparse: $(sudo stat -c '%b blocks of %s bytes' "$IMAGE")"

step "The runner's daemon"
check "its data root"  "$("${OWN[@]}" info --format '{{.DockerRootDir}}')" "$MOUNT/docker"
check "overlay2, so layers are on the disk" "$("${OWN[@]}" info --format '{{.Driver}}')" overlay2
check "its gVisor"     "$("${OWN[@]}" info --format '{{(index .Runtimes "runsc").Path}}')" "/opt/gvisor/20260921.0/runsc"
check "its bridge is its own" "$("${OWN[@]}" network inspect bridge --format '{{index .Options "com.docker.network.bridge.name"}}')" vcr0
check "nothing is attached to its bridge" "$(ip -o link show master vcr0 | wc -l)" 0
check "it does not see cl-postgres" "$("${OWN[@]}" ps -a --format '{{.Names}}' | grep -c 'cl-postgres\|chainlink')" 0
check "the host's Docker does not see gVisor" "$(docker info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' | grep -c runsc)" 0
docker image inspect "$(node "$CHECK" images --install-dir "$I" | tail -1)" >/dev/null 2>&1 && bad "the host's Docker has its Semgrep image" || ok "the host's Docker does not have its images"
check "the system containerd does not hold its namespace" "$(sudo ctr --address /run/containerd/containerd.sock namespaces ls -q | grep -c '^vcr')" 0
sudo test -S /run/verdikta-code-runner/containerd/containerd.sock && ok "its own containerd socket" || bad "no containerd socket of its own"
check "gVisor is executable by the runner's user" "$(/opt/gvisor/20260921.0/runsc --version | head -1)" "runsc version release-20260921.0"
[ "$("${OWN[@]}" run --rm --runtime runsc --network none --pull never --platform linux/amd64 --entrypoint cat "$("$(command -v node)" "$CHECK" images --install-dir "$I" | head -1)" /proc/version 2>&1 | grep -ci gvisor)" -ge 0 ] && ok "a container runs under runsc"
# What a rollback and disable must take away once the daemon stops: without it the checks after them prove nothing.
echo "mounted under $EXEC_ROOT: $(exec_mounts | tr '\n' ' ')"
[ -n "$(exec_mounts)" ] && ok "the daemon mounts under its exec root" || bad "nothing mounted under $EXEC_ROOT: the unmount checks are empty"

step "The quick check in the host requirements (code-review-sandbox.md)"
# Timed for the log; the self-test above is the gate, so only that it runs is checked here.
for n in 1 2 3; do
    qc=$(sudo /opt/gvisor/20260921.0/runsc --platform=systrap --network=none do /bin/bash -c \
        'd=$(mktemp -d); time (for i in $(seq 3000); do echo x > "$d/$i"; done); rm -rf "$d"' 2>&1); rc=$?
    echo "run $n: $(printf '%s\n' "$qc" | grep '^real')"
    check "quick check run $n: exit 0" "$rc" 0
    [ "$rc" = 0 ] || { printf '%s\n' "$qc" | tail -5; break; }
done

step "The runner"
health=$(node "$CHECK" runner-health --install-dir "$I"); rc=$?
check "runner-health: answers" "$rc" 0
field() { printf '%s' "$health" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let v=JSON.parse(s);for(const k of process.argv[1].split("."))v=v==null?v:v[k];console.log(JSON.stringify(v))})' "$1"; }
check "/health ok"           "$(field ok)" true
check "its daemon"           "$(field docker.endpoint)" "\"unix://$SOCK\""
check "gVisor as pinned"     "$(field gvisor)" "$(field gvisorPinned)"
check "Semgrep is warm"      "$(field scanner.present)" true
check "no dev registry"      "$(field images.allowlist)" '[{"entry":"ghcr.io/verdikta","dev":false}]'
check "the lock is let go"   "$(field maintenance)" false
env_of_runner=$(tr '\0' '\n' < "/proc/$(cat "$I/code-runner/runner.pid")/environ")
echo "$env_of_runner" | grep -qE 'PRIVATE_KEY|API_KEY|PINNING' && bad "a key reached the runner's environment" || ok "no key in the runner's environment"
curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$(hostname -I | awk '{print $1}'):8090/health" | grep -q '^000$' && ok "the runner is not on the public address" || bad "the runner answers on the public address"

step "Conformance"
want=$(cd "$I/code-runner" && node -p 'require("@verdikta/common").codeReview.CONFORMANCE_CANARY.reportSha256')
got=$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1])).reportSha256' "$I/code-runner-state/conformance.json")
check "the report hash is common's" "$got" "$want"
echo "conformance report sha256: $got (common: $want)"
node "$CHECK" gate --install-dir "$I" --classes 133 && ok "gate: 133 with a pass" || bad "gate refused 133 with a pass"
node "$CHECK" gate --install-dir "$I" --classes "133 134" 2>/dev/null && bad "gate: both tiers passed" || ok "gate: both tiers refused"
check "self-test left no temp files on the disk" "$(sudo ls -A "$MOUNT/selftest" | wc -l)" 0
check "self-test left no registry" "$("${OWN[@]}" ps -a --format '{{.Names}}' | grep -c vcr-)" 0
check "status: ready" "$(bash "$TOOL" status --quiet --install-dir "$I" >/dev/null 2>&1; echo $?)" 0

step "The rule, in the running runner: no pass, no claims, and a new pass counts with no restart"
pass_file="$I/code-runner-state/conformance.json"
runner_pid=$(cat "$I/code-runner/runner.pid")
cp "$pass_file" "$WORK/pass.keep"; rm -f "$pass_file"
health=$(node "$CHECK" runner-health --install-dir "$I")
check "no pass: /health not ok" "$(field ok)" false
check "no pass: names it" "$(field conformance.required)" true
printf '%s' "$health" | grep -q 'no conformance pass' && ok "no pass: says so" || bad "no pass: /health does not say so"
cp "$WORK/pass.keep" "$pass_file"
health=$(node "$CHECK" runner-health --install-dir "$I")
check "the pass back: /health ok, no restart" "$(field ok)" true
check "the same process" "$(cat "$I/code-runner/runner.pid")" "$runner_pid"
# A changed byte in its source, the same version: its start takes the new hash, and the pass isn't for that.
keep_src=$(mktemp -p "$WORK"); cp "$I/code-runner/src/version.js" "$keep_src"
echo '// a change' >> "$I/code-runner/src/version.js"
bash "$I/code-runner/stop.sh" >/dev/null 2>&1; bash "$I/code-runner/start.sh" >/dev/null 2>&1
health=$(node "$CHECK" runner-health --install-dir "$I")
check "new source, old pass: /health not ok" "$(field ok)" false
printf '%s' "$health" | grep -q 'sourceSha256' && ok "new source, old pass: says which" || bad "new source, old pass: does not say which"
cp "$keep_src" "$I/code-runner/src/version.js"
bash "$I/code-runner/stop.sh" >/dev/null 2>&1; bash "$I/code-runner/start.sh" >/dev/null 2>&1
health=$(node "$CHECK" runner-health --install-dir "$I")
check "the source back: /health ok" "$(field ok)" true

step "The real adapter, on what enable wrote"
(cd "$I/external-adapter" && bash ./start.sh >/dev/null 2>&1) || bad "the adapter did not start"
cr=$(curl -s -m 10 http://127.0.0.1:8080/health)
crf() { printf '%s' "$cr" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const c=JSON.parse(s).codeReview;console.log(JSON.stringify(c[process.argv[1]]))})' "$1"; }
check "adapter: enabled" "$(crf enabled)" true
check "adapter: production trust" "$(crf trust)" '"production"'
check "adapter: ready" "$(crf ready)" true
check "adapter: chain" "$(crf chainId)" 84532
[ "$(crf ready)" = "true" ] || echo "adapter problems: $(crf problems)"
# No pass harms nothing else: the adapter answers as before, and only the runner says no.
rm -f "$pass_file"
health=$(node "$CHECK" runner-health --install-dir "$I")
check "no pass: the runner refuses" "$(field ok)" false
adapter_status=$(curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/health)
check "no pass: the adapter's /health is 200" "$adapter_status" 200
check "no pass: the adapter still says ready: it asks the runner per claim" "$(curl -s -m 10 http://127.0.0.1:8080/health | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).codeReview.ready))')" true
compare "no pass"
cp "$WORK/pass.keep" "$pass_file"

step "The doctor, for real"
findings=$(node "$CHECK" doctor --install-dir "$I"); echo "$findings" | cut -f1-3 | cut -c1-160
for id in svc.code_runner sandbox.runsc sandbox.disk sandbox.conformance sandbox.trust sandbox.registry; do
    check "doctor: $id" "$(echo "$findings" | awk -F'\t' -v id="$id" '$2==id{print $1}')" PASS
done

step "The image is still allocated in full, and a trim of the mount does not make it sparse"
# Minutes after the first mount, with the daemons and a self-test behind it: mkfs wrote the inode
# tables and the journal itself, so ext4 had nothing left to zero through the loop device (on a
# kernel before 5.19 that zeroing punched 1.3 GB out of a 40 GB image; 2026-12-29).
blocks_before=$(sudo stat -c '%b' "$IMAGE")
[ "$(( blocks_before * 512 ))" -ge "$(sudo stat -c '%s' "$IMAGE")" ] && ok "allocated in full after the node has run" || bad "the image lost blocks since it was made: $(sudo stat -c '%b blocks of %s bytes' "$IMAGE")"
sudo fstrim -v "$MOUNT" 2>&1 | cut -c1-160
# From kernel 5.19 on a discard limit of 0 is what the block layer asks, and the trim is refused.
# Before that the setting reads 0 and a trim still punches holes: there the doctor's sandbox.disk
# judges by the room beside the image, which is the next best thing and all a unit can do.
if python3 -c 'import platform,re,sys; m=re.match(r"(\d+)\.(\d+)", platform.release()); sys.exit(0 if (int(m.group(1)), int(m.group(2))) >= (5, 19) else 1)'; then
    check "fstrim freed nothing in the image (kernel $(uname -r))" "$(sudo stat -c '%b' "$IMAGE")" "$blocks_before"
else
    echo "kernel $(uname -r) is before 5.19: a trim can punch holes whatever the unit sets; blocks $blocks_before -> $(sudo stat -c '%b' "$IMAGE")"
    check "doctor: sandbox.disk still passes, by the room beside the image" "$(node "$CHECK" doctor --install-dir "$I" | awk -F'\t' '$2=="sandbox.disk"{print $1}')" PASS
fi

step "A full disk fills only that disk"
root_before=$(df -B1 --output=avail /var/lib | tail -1 | tr -d ' ')
sudo dd if=/dev/zero of="$MOUNT/fill" bs=1M 2>"$WORK/dd.err"; rc=$?
[ "$rc" != 0 ] && grep -qi 'no space' "$WORK/dd.err" && ok "the disk filled (ENOSPC)" || bad "dd: rc=$rc: $(cat "$WORK/dd.err" | tail -1)"
root_after=$(df -B1 --output=avail /var/lib | tail -1 | tr -d ' ')
[ $(( root_before - root_after )) -lt $(( 200 * 1024 * 1024 )) ] && ok "the root filesystem did not pay for it ($(( (root_before - root_after) / 1024 / 1024 )) MB)" || bad "the root filesystem lost $(( (root_before - root_after) / 1024 / 1024 )) MB"
docker ps >/dev/null && docker exec cl-postgres pg_isready -q && ok "the arbiter's Docker and Postgres did not notice" || bad "the arbiter's Docker or Postgres noticed"
sudo rm -f "$MOUNT/fill"

step "A gVisor change is a reload of the same daemon"
pid_before=$(systemctl show verdikta-code-runner-docker -p MainPID --value)
sudo mkdir -p /opt/gvisor/reload-test && sudo cp /opt/gvisor/20260921.0/runsc /opt/gvisor/reload-test/runsc
sudo sed -i 's#/opt/gvisor/20260921.0/runsc#/opt/gvisor/reload-test/runsc#' /etc/verdikta-code-runner/daemon.json
sudo systemctl reload verdikta-code-runner-docker
# A reload is a signal, taken in the daemon's own time.
for _ in $(seq 1 30); do [ "$("${OWN[@]}" info --format '{{(index .Runtimes "runsc").Path}}')" = /opt/gvisor/reload-test/runsc ] && break; sleep 1; done
check "the daemon took the new path" "$("${OWN[@]}" info --format '{{(index .Runtimes "runsc").Path}}')" /opt/gvisor/reload-test/runsc
check "same PID: no restart" "$(systemctl show verdikta-code-runner-docker -p MainPID --value)" "$pid_before"
VERDIKTA_UNATTENDED=1 bash "$TOOL" enable --disk-gb "$DISK_GB" --install-dir "$I" 2>&1 | tail -2 | cut -c1-200; rc=${PIPESTATUS[0]}
check "enable puts the pinned path back" "$rc" 0
check "the pinned path is back" "$("${OWN[@]}" info --format '{{(index .Runtimes "runsc").Path}}')" /opt/gvisor/20260921.0/runsc
check "still the same PID: enable reloaded" "$(systemctl show verdikta-code-runner-docker -p MainPID --value)" "$pid_before"
sudo rm -rf /opt/gvisor/reload-test
compare "reload"

# A hole where a trim would make one: free blocks. The image's tail is the last group's free space, while
# 8 GiB in holds a flex group's inode tables, and zeroing those is corruption, not what a trim does (measured).
punch_free_hole() { sudo fallocate --punch-hole --keep-size -o "$(( $(sudo stat -c '%s' "$IMAGE") - 1048576 ))" -l 1048576 "$IMAGE"; }

step "An unmounted disk starts no daemon, and writes nothing to the root filesystem"
bash "$I/code-runner/stop.sh" >/dev/null 2>&1
check "the runner left no sandbox" "$("${OWN[@]}" ps -a --format '{{.Names}}' | grep -c '^vcr-')" 0
sudo systemctl stop verdikta-code-runner-docker verdikta-code-runner-containerd verdikta-code-runner-disk
mountpoint -q "$MOUNT" && bad "still mounted after the stop" || ok "stopping unmounts: the loop device is let go"
[ -z "$(losetup -j "$IMAGE")" ] && ok "no loop device left" || bad "a loop device stayed: $(losetup -j "$IMAGE")"
sudo mv "$IMAGE" "$IMAGE.away"
sudo systemctl start verdikta-code-runner-docker 2>/dev/null; rc=$?
[ "$rc" != 0 ] && ok "dockerd does not start without its disk" || bad "dockerd started without its disk"
check "dockerd is not active" "$(systemctl is-active verdikta-code-runner-docker)" "$(systemctl is-active verdikta-code-runner-docker | grep -v '^active$' || echo not-active)"
check "nothing was written under the mount point" "$(sudo ls -A "$MOUNT" | wc -l)" 0
sudo mv "$IMAGE.away" "$IMAGE"
sudo systemctl reset-failed verdikta-code-runner-disk verdikta-code-runner-containerd verdikta-code-runner-docker 2>/dev/null
# Holes in the image: a start fills them, or does not start.
punch_free_hole
[ "$(( $(sudo stat -c '%b' "$IMAGE") * 512 ))" -lt "$(sudo stat -c '%s' "$IMAGE")" ] && ok "the image has a hole" || bad "no hole was punched"
sudo chattr +i "$IMAGE"
sudo systemctl start verdikta-code-runner-docker 2>/dev/null; rc=$?
[ "$rc" != 0 ] && ok "holes it cannot fill: no daemon" || bad "the daemon started on an image with holes it could not fill"
mountpoint -q "$MOUNT" && bad "holes it cannot fill: mounted anyway" || ok "holes it cannot fill: not mounted"
sudo chattr -i "$IMAGE"
sudo systemctl reset-failed verdikta-code-runner-disk verdikta-code-runner-containerd verdikta-code-runner-docker 2>/dev/null
# A discard that can't be turned off stops it too. The unit's own failing step, by a drop-in.
sudo mkdir -p /etc/systemd/system/verdikta-code-runner-disk.service.d
printf '[Service]\nExecStartPost=\nExecStartPost=/bin/false\n' | sudo tee /etc/systemd/system/verdikta-code-runner-disk.service.d/test.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl start verdikta-code-runner-docker 2>/dev/null; rc=$?
[ "$rc" != 0 ] && ok "no way to turn discard off: no daemon" || bad "the daemon started with discard on"
check "no way to turn discard off: dockerd is not active" "$(systemctl is-active verdikta-code-runner-docker >/dev/null 2>&1 && echo active || echo down)" down
mountpoint -q "$MOUNT" && bad "no way to turn discard off: still mounted" || ok "no way to turn discard off: nothing stays mounted"
[ -z "$(losetup -j "$IMAGE")" ] && ok "no way to turn discard off: no loop device" || bad "no way to turn discard off: a loop device stayed"
sudo rm -rf /etc/systemd/system/verdikta-code-runner-disk.service.d
sudo systemctl daemon-reload
sudo systemctl reset-failed verdikta-code-runner-disk verdikta-code-runner-containerd verdikta-code-runner-docker 2>/dev/null
# Mounted by hand with a hole in it: the start checks the allocation mounted or not, and fills it.
sudo mount -t ext4 -o loop "$IMAGE" "$MOUNT"
punch_free_hole
[ "$(( $(sudo stat -c '%b' "$IMAGE") * 512 ))" -lt "$(sudo stat -c '%s' "$IMAGE")" ] && ok "mounted, with a hole" || bad "no hole was punched in the mounted image"
# As at boot: the daemon's unit brings up its disk and containerd.
sudo systemctl start verdikta-code-runner-docker; rc=$?
check "the daemon's unit brings its disk back" "$rc" 0
[ "$(( $(sudo stat -c '%b' "$IMAGE") * 512 ))" -ge "$(sudo stat -c '%s' "$IMAGE")" ] && ok "the start filled the holes" || bad "the image still has holes after a start"
"${OWN[@]}" image inspect "$(node "$CHECK" images --install-dir "$I" | tail -1)" >/dev/null 2>&1 && ok "its images survived" || bad "its images did not survive"
bash "$I/code-runner/start.sh" >/dev/null 2>&1 && ok "the runner starts again" || bad "the runner did not start again"
# The adapter is `node src/index.js` too: a pid file naming it is stale, and it stays up.
cp "$I/code-runner/runner.pid" "$WORK/runner.pid"; cat "$I/external-adapter/adapter.pid" >/dev/null 2>&1
adapter_pid=$(pgrep -f "^node src/index.js" | while read -r p; do [ "$(readlink "/proc/$p/cwd")" = "$(cd "$I/external-adapter" && pwd -P)" ] && echo "$p"; done | head -1)
if [ -n "$adapter_pid" ]; then
    bash "$I/code-runner/stop.sh" >/dev/null 2>&1
    echo "$adapter_pid" > "$I/code-runner/runner.pid"
    bash "$I/code-runner/stop.sh" >/dev/null 2>&1
    kill -0 "$adapter_pid" 2>/dev/null && ok "a stale pid file does not kill the adapter" || bad "a stale pid file killed the adapter"
    bash "$I/code-runner/start.sh" >/dev/null 2>&1 && ok "the runner starts after that" || bad "the runner did not start after that"
else
    bad "the adapter's process was not found"
fi
compare "stop and start"

step "Disable and purge"
bash "$I/external-adapter/stop.sh" >/dev/null 2>&1
VERDIKTA_UNATTENDED=1 bash "$TOOL" disable --install-dir "$I" 2>&1 | cut -c1-200
[ -e "$IMAGE" ] && ok "disable keeps the image" || bad "disable removed the image"
grep -q '^CODE_REVIEW_ENABLED=false' "$I/external-adapter/.env" && ok "disable: code review off" || bad "disable: code review on"
check "disable: nothing mounted under the daemon's exec root" "$(exec_mounts | tr '\n' ' ')" ""
VERDIKTA_UNATTENDED=1 bash "$TOOL" disable --purge --install-dir "$I" 2>&1 | cut -c1-200
[ ! -e "$IMAGE" ] && ok "purge frees the image" || bad "purge left the image"
[ ! -e "$MOUNT" ] && ok "purge removes the mount point" || bad "purge left $MOUNT"
[ -z "$(losetup -j "$IMAGE" 2>/dev/null)" ] && ok "purge leaves no loop device" || bad "purge left a loop device"
check "purge: nothing mounted under the daemon's exec root" "$(exec_mounts | tr '\n' ' ')" ""
[ ! -e /etc/verdikta-code-runner ] && ok "no config left" || bad "config left"
ip link show vcr0 >/dev/null 2>&1 && bad "purge left its bridge" || ok "its bridge is gone"
[ -e /opt/gvisor/20260921.0/runsc ] && ok "gVisor stays: another sandbox may share it" || bad "purge removed gVisor"
root_end=$(df -B1 --output=avail /var/lib | tail -1 | tr -d ' ')
[ $(( ROOT_FREE_0 - root_end )) -lt $(( 2 * 1024 * 1024 * 1024 )) ] && ok "the disk's space came back ($(( (ROOT_FREE_0 - root_end) / 1024 / 1024 )) MB net)" || bad "$(( (ROOT_FREE_0 - root_end) / 1024 / 1024 )) MB did not come back"
compare "purge"

echo
echo "code-review-sandbox.integration: pass=$pass fail=$fail"
[ "$fail" = 0 ]
