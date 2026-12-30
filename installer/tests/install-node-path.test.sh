#!/bin/bash
# A fresh server has no Node.js when the installer starts: step 2 installs it through nvm, into
# that step's own shell. This runs the REAL install.sh, configure-node.sh and lib/node-env.sh
# with no node, npm or npx anywhere on PATH and no nvm in HOME, as a server that never had them.
# The other steps are stubs that write down whether `node` ran for them; step 2's stub puts an
# nvm and a node into HOME the way setup-environment.sh does, and into nothing else.
#
# What it would have caught (2026-12-29, the first unattended install of a server that had
# never had nvm): step 8 ended with "configure-node.sh: line 72: node: command not found",
# exit 127, after install.sh's own @verdikta/common update had been skipped without a reason.
# The same run with the loader calls taken out of install.sh is a case below, so this file
# shows that it fails without the fix.
#
# Not here: a real nvm, a real Node.js, the real steps. `nvm` is a stand-in that, like the real
# one, is written for neither `set -e` nor `set -u`.
# Run: bash installer/tests/install-node-path.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if printf '%s\n' "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $(printf '%s\n' "$2" | tail -25)"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $(printf '%s\n' "$2" | grep -- "$3" | head -5)"; else ok; fi; }
is()    { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT

# Everything this host has on PATH, except Node.js: links in one directory, so no directory
# that also holds node (or /usr/bin itself, where a package puts it) has to be dropped.
CLEAN="$T/bin"; mkdir -p "$CLEAN"
IFS=: read -r -a path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        n="${f##*/}"
        case "$n" in node|nodejs|npm|npx|corepack|nvm) continue ;; esac
        [ -x "$f" ] && [ ! -d "$f" ] && [ ! -e "$CLEAN/$n" ] && ln -s "$f" "$CLEAN/$n"
    done
done
rm -f "$CLEAN/sleep"; printf '#!/bin/bash\nexit 0\n' > "$CLEAN/sleep"; chmod +x "$CLEAN/sleep"   # install.sh waits between steps
is "the test's PATH has no node" "$(PATH="$CLEAN" bash -c 'command -v node npm npx; true')" ""

# What setup-environment.sh leaves in HOME on a fresh server: nvm, and one Node.js under it.
# `node` writes what it was asked to run into the trace; `nvm.sh` would end a `set -e` or a
# `set -u` shell that read it unprotected, as the real one can.
fake_nvm() { # fake_nvm HOME VERSION
    local home="$1" ver="$2"
    mkdir -p "$home/.nvm/versions/node/v$ver/bin"
    cat > "$home/.nvm/nvm.sh" <<'E'
NVM_SCRATCH="$NVM_NEVER_SET"
false
nvm() {
    local want="${2:-}"
    case "${1:-}" in
        use)
            if [ "$want" = default ]; then want="$(ls "$NVM_DIR/versions/node" | head -1)"; fi
            want="v${want#v}"
            [ -x "$NVM_DIR/versions/node/$want/bin/node" ] || return 3
            PATH="$NVM_DIR/versions/node/$want/bin:$PATH"; export PATH ;;
        *) return 0 ;;
    esac
}
E
    cat > "$home/.nvm/versions/node/v$ver/bin/node" <<E
#!/bin/bash
if [ "\${1:-}" = "--version" ]; then echo "v$ver"; exit 0; fi
echo "node-call \$*" >> "\$TRACE"
case " \$* " in *" mode "*) echo '{"mode":"v1"}' ;; esac
exit 0
E
    printf '#!/bin/bash\nexit 0\n' > "$home/.nvm/versions/node/v$ver/bin/npm"
    chmod +x "$home/.nvm/versions/node/v$ver/bin/node" "$home/.nvm/versions/node/v$ver/bin/npm"
}

############################################
# lib/node-env.sh by itself
############################################
# env -i: the NVM_DIR of whoever runs this test is honoured by the loader, as it should be.
H="$T/h-lib"; mkdir -p "$H"
out=$(env -i HOME="$H" PATH="$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; load_node_env; echo rc=\$?" 2>&1)
is "no nvm, no node: load_node_env says 1" "$out" "rc=1"
out=$(env -i HOME="$H" PATH="$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; require_node_env 'the test'; echo rc=\$?" 2>&1)
has "no nvm, no node: require_node_env says what is missing" "$out" "Node.js is not available, and the test needs it"
has "no nvm, no node: and where it looked" "$out" "no nvm at $H/.nvm"
has "no nvm, no node: it returns, the caller exits" "$out" "rc=1"

fake_nvm "$H" 20.18.1
out=$(env -i HOME="$H" PATH="$CLEAN" TRACE=/dev/null bash -c "set -eu; source '$ROOT/lib/node-env.sh'; require_node_env 'the test'; node --version; echo \"flags=\$-\"" 2>&1)
has "nvm in HOME: node runs afterwards, under set -eu" "$out" "^v20.18.1$"
has "set -e is put back" "$out" "flags=.*e"
has "set -u is put back" "$out" "flags=.*u"
out=$(env -i HOME="$H" PATH="$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; load_node_env; echo \"flags=\$-\"" 2>&1)
hasnt "a shell without set -e or -u does not get them" "$out" "flags=.*[eu]"
# What the child of that shell sees is what a step of install.sh sees.
out=$(env -i HOME="$H" PATH="$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; load_node_env; bash -c 'node --version'" 2>&1)
is "a child shell inherits the PATH" "$out" "v20.18.1"

# Only another version than the installer's is there: nvm's default is taken.
H2="$T/h-other"; mkdir -p "$H2"; fake_nvm "$H2" 22.11.0
out=$(env -i HOME="$H2" PATH="$CLEAN" TRACE=/dev/null bash -c "set -eu; source '$ROOT/lib/node-env.sh'; require_node_env x; node --version" 2>&1)
is "another version only: nvm's default" "$out" "v22.11.0"

# nvm is there and has no Node.js (an install that stopped halfway).
H3="$T/h-empty"; mkdir -p "$H3"; fake_nvm "$H3" 20.18.1; rm -rf "$H3/.nvm/versions/node/v20.18.1"
out=$(env -i HOME="$H3" PATH="$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; require_node_env x; echo rc=\$?" 2>&1)
has "nvm without a Node.js: 1, and the command that installs one" "$out" "nvm install 20.18.1"
has "nvm without a Node.js: rc" "$out" "rc=1"

# A file named node that does not run is not Node.js (a broken link, another architecture's binary).
H4="$T/h-broken"; mkdir -p "$H4" "$T/brokenbin"
printf '#!/bin/bash\necho "node: cannot execute binary file" >&2\nexit 126\n' > "$T/brokenbin/node"; chmod +x "$T/brokenbin/node"
out=$(env -i HOME="$H4" PATH="$T/brokenbin:$CLEAN" TRACE=/dev/null bash -c "source '$ROOT/lib/node-env.sh'; load_node_env; echo rc=\$?" 2>&1)
is "a node that does not run counts as none" "$out" "rc=1"

############################################
# The real install.sh, its steps as stubs
############################################
# tree NAME: a checkout with the real install.sh and lib, and stub steps that trace.
tree() {
    local r="$T/$1/repo"
    mkdir -p "$r/installer/bin" "$r/installer/util" "$r/installer/lib" "$r/ai-node" "$r/external-adapter" "$T/$1/home"
    cp "$ROOT/bin/install.sh" "$r/installer/bin/install.sh"
    cp "$ROOT/lib/"*.sh "$r/installer/lib/"
    local step
    for step in bin/install-ai-node.sh bin/install-adapter.sh bin/setup-docker.sh bin/setup-chainlink.sh \
                bin/configure-node.sh bin/register-oracle-dispatcher.sh util/check-prerequisites.sh \
                util/verify-installation.sh bin/validate-answers.sh; do
        cat > "$r/installer/$step" <<E
#!/bin/bash
v=\$(node --version 2>&1) || v="MISSING(\$?)"
echo "step ${step##*/} node=\$v" >> "\$TRACE"
# What configure-node.sh's line 72 did: a node call whose failure ends the step.
case "${step##*/}" in configure-node.sh) node "\$0.cjs" mode >/dev/null || exit \$? ;; esac
exit 0
E
    done
    # Step 7 leaves the contract file; step 2 is written per case.
    cat > "$r/installer/bin/deploy-contracts.sh" <<'E'
#!/bin/bash
v=$(node --version 2>&1) || v="MISSING($?)"
echo "step deploy-contracts.sh node=$v" >> "$TRACE"
echo 'OPERATOR_ADDR="0x0000000000000000000000000000000000000001"' > "$(dirname "$0")/../.contracts"
E
    for step in start-arbiter.sh stop-arbiter.sh arbiter-status.sh; do
        printf '#!/bin/bash\nexit 0\n' > "$r/installer/util/$step"
    done
    : > "$r/installer/util/update-verdikta-common.js"
    : > "$r/installer/util/configure-service-auth.cjs"
    : > "$r/installer/util/common-pin.js"
    # The AI Node's build script, as the copy into the install carries it: it writes down that it
    # was asked, and fails when the case says so (BUILD_RC).
    cat > "$r/ai-node/build.sh" <<'E'
#!/bin/bash
echo "build-call $* node=$(node --version 2>&1)" >> "$TRACE"
exit "${BUILD_RC:-0}"
E
    chmod +x "$r/ai-node/build.sh"
    # The two service env files as the install's steps 3 and 4 leave them in the checkout.
    echo 'JUSTIFIER_MODEL=as-installed' > "$r/ai-node/.env.local"
    echo 'IPFS_PINNING_KEY=as-installed' > "$r/external-adapter/.env"
}
# step2 NAME HOW: setup-environment.sh as a fresh server's ("nvm"), or one that installs nothing ("none").
step2() {
    local r="$T/$1/repo" h="$T/$1/home"
    {
        echo '#!/bin/bash'
        echo 'echo "step setup-environment.sh" >> "$TRACE"'
        if [ "$2" = nvm ]; then
            declare -f fake_nvm
            echo "fake_nvm '$h' 20.18.1"
            # Its own shell has node from here on, as the real step's has: nothing else does.
            echo "export NVM_DIR='$h/.nvm'; set +eu; . \"\$NVM_DIR/nvm.sh\"; nvm use 20.18.1; node --version >/dev/null || exit 9"
        fi
        cat <<E
mkdir -p "$T/$1/install"
cat > "\$(dirname "\$0")/../.env" <<'ENV'
INSTALL_DIR="$T/$1/install"
DEPLOYMENT_NETWORK="base_sepolia"
NETWORK_TYPE="testnet"
BASE_SEPOLIA_RPC_HTTP_URLS="http://127.0.0.1:1"
BASE_SEPOLIA_RPC_WS_URLS="ws://127.0.0.1:1"
ENV
E
    } > "$r/installer/bin/setup-environment.sh"
}
# run NAME [install.sh arguments]: the install, unattended, on the clean PATH.
run() {
    local name="$1"; shift
    : > "$T/$name/trace"
    ( cd "$T/$name/repo" && env -i HOME="$T/$name/home" PATH="$CLEAN" TRACE="$T/$name/trace" TERM=dumb BUILD_RC="${BUILD_RC:-0}" \
        VERDIKTA_UNATTENDED=1 VA_CONTINUE_ON_RPC_FAILURE=y VA_INSTALL_BOOT_SERVICE=n VA_INSTALL_FIREWALL=n \
        VA_INSTALL_CRON=n VA_LOG_LEVEL=3 VA_FUND_KEYS=n VA_INSTALL_CODE_REVIEW_SANDBOX=n VA_START_SERVICES=n \
        bash installer/bin/install.sh --unattended "$@" 2>&1 )
}

# 1. The fresh server.
tree fresh; step2 fresh nvm
out=$(run fresh); rc=$?
trace=$(cat "$T/fresh/trace")
is "fresh server: the install ends well" "$rc" "0"
has "fresh server: it starts with no Node.js (step 1 had none)" "$trace" "step check-prerequisites.sh node=MISSING(127)"
for s in install-ai-node.sh install-adapter.sh setup-docker.sh setup-chainlink.sh deploy-contracts.sh \
         configure-node.sh register-oracle-dispatcher.sh verify-installation.sh; do
    has "fresh server: $s has node" "$trace" "step $s node=v20.18.1"
done
has "fresh server: install.sh says which Node.js the steps get" "$out" "Node.js v20.18.1 is on PATH for the remaining steps"
has "fresh server: install.sh's own common update ran" "$trace" "node-call .*update-verdikta-common.js"
has "fresh server: step 8's node call ran" "$trace" "node-call .*configure-node.sh.cjs mode"
has "fresh server: the service credentials were configured" "$trace" "node-call .*configure-service-auth.cjs configure $T/fresh/install"
has "fresh server: the common pins were compared" "$trace" "node-call .*common-pin.js --agree"
hasnt "fresh server: nothing was not found" "$out" "command not found"
hasnt "fresh server: no update was skipped quietly" "$out" "Could not update @verdikta/common"
has "fresh server: the install reached its end" "$out" "Installation Complete"
# The rebuild after the common update is asked for, in the install's copy, with Node.js. Until
# 2026-12-30 the line had no space after its `!` and ran a command named "!/…/build.sh".
has "fresh server: the AI Node's build is checked after the copy" "$trace" "build-call --if-needed node=v20.18.1"
hasnt "fresh server: no command is looked up under a name that starts with !" "$out" "No such file or directory"
hasnt "fresh server: a build that is current gets no warning" "$out" "AI Node production build failed"

# 1a. A full install over what an earlier one left takes the checkout's env files, which its own
#     steps 2 to 4 have just written: only a resume keeps the install's (case 4).
echo 'JUSTIFIER_MODEL=left-by-an-earlier-install' > "$T/fresh/install/ai-node/.env.local"
run fresh >/dev/null 2>&1
is "a full install replaces an older install's AI Node settings" "$(grep '^JUSTIFIER_MODEL=' "$T/fresh/install/ai-node/.env.local")" "JUSTIFIER_MODEL=as-installed"
[ -z "$(find "$T/fresh/install" -name '*.live')" ] && ok || bad "a full install left a .live copy"

# 1b. The same, and that build fails: the install says so and goes on (start.sh retries it).
tree buildfail; step2 buildfail nvm
out=$(BUILD_RC=1 run buildfail); rc=$?
is "a failed rebuild does not end the install" "$rc" "0"
has "a failed rebuild is said" "$out" "Warning: AI Node production build failed in $T/buildfail/install/ai-node"
has "a failed rebuild: what happens next is said" "$out" "start.sh will retry it"

# 2. The same server and steps, install.sh as it was: without the two loader calls. This is the
#    failure of 2026-12-29, and the reason case 1 means something.
tree before; step2 before nvm
sed -i.bak 's/^if ! require_node_env .*; then$/if false; then/' "$T/before/repo/installer/bin/install.sh"
is "the loader calls are out of the copy" "$(grep -c '^if false; then$' "$T/before/repo/installer/bin/install.sh")" "2"
out=$(run before); rc=$?
trace=$(cat "$T/before/trace")
is "without the loader: exit 127" "$rc" "127"
has "without the loader: step 8 is where it ends" "$out" "node: command not found"
has "without the loader: step 8 had no node" "$trace" "step configure-node.sh node=MISSING(127)"
has "without the loader: the common update was skipped with a wrong reason" "$out" "Could not update @verdikta/common"
hasnt "without the loader: step 9 never ran" "$trace" "step register-oracle-dispatcher.sh"

# 3. Step 2 ends well and leaves no Node.js: the install stops there and says so, it does not
#    go on to fail five steps later.
tree none; step2 none none
out=$(run none); rc=$?
trace=$(cat "$T/none/trace")
is "no Node.js after step 2: exit 1" "$rc" "1"
has "no Node.js after step 2: the reason" "$out" "Node.js is not available, and the rest of the installation needs it"
hasnt "no Node.js after step 2: step 3 does not start" "$trace" "step install-ai-node.sh"
hasnt "no Node.js after step 2: no 127" "$out" "command not found"

# 4. --resume-registration skips step 2: Node.js comes from the nvm an earlier run left.
tree resume; step2 resume nvm
run resume >/dev/null 2>&1                       # the earlier run: .env, .contracts, nvm in HOME
is "a full install copies the checkout's env files into the install" "$(grep -h '^JUSTIFIER_MODEL=\|^IPFS_PINNING_KEY=' "$T/resume/install/ai-node/.env.local" "$T/resume/install/external-adapter/.env" | tr '\n' ' ')" "JUSTIFIER_MODEL=as-installed IPFS_PINNING_KEY=as-installed "
rm -f "$T/resume/install/start-arbiter.sh"       # its post-installation steps are to be done again
# Since the install, the node's own settings were changed where the services read them
# (update-justifier-model.sh, a key rotation): the checkout's copies are the old ones.
echo 'JUSTIFIER_MODEL=changed-on-the-node' > "$T/resume/install/ai-node/.env.local"
echo 'IPFS_PINNING_KEY=changed-on-the-node' > "$T/resume/install/external-adapter/.env"
chmod 600 "$T/resume/install/ai-node/.env.local"
out=$(run resume --resume-registration); rc=$?
trace=$(cat "$T/resume/trace")
is "resume: ends well" "$rc" "0"
# 2026-12-30: a resume copied the checkout's files over them, and a retired justifier came back.
# (The log level is asked again by a resume and written into both files: that line is the answer's.)
is "resume: the node's own AI Node settings stay" "$(grep '^JUSTIFIER_MODEL=' "$T/resume/install/ai-node/.env.local")" "JUSTIFIER_MODEL=changed-on-the-node"
is "resume: the node's own adapter settings stay" "$(grep '^IPFS_PINNING_KEY=' "$T/resume/install/external-adapter/.env")" "IPFS_PINNING_KEY=changed-on-the-node"
is "resume: the kept file keeps its mode" "$(stat -c '%a' "$T/resume/install/ai-node/.env.local" 2>/dev/null || stat -f '%Lp' "$T/resume/install/ai-node/.env.local")" "600"
has "resume: it says what it kept" "$out" "Kept this node's own ai-node/.env.local"
[ -z "$(find "$T/resume/install" -name '*.live')" ] && ok || bad "a .live copy was left in the install"
[ -x "$T/resume/install/ai-node/build.sh" ] && ok || bad "resume: the rest of the component was not copied"
# What else the checkout holds does arrive: a file the node did not have, and a hidden one.
echo 'new in the checkout' > "$T/resume/repo/ai-node/added-since.txt"; echo 'hidden' > "$T/resume/repo/ai-node/.hidden-since"
mkdir -p "$T/resume/repo/ai-node/sub/.deep"; echo 'deep' > "$T/resume/repo/ai-node/sub/.deep/.env.local"
run resume --resume-registration >/dev/null 2>&1; rc2=$?
is "a second resume: ends well" "$rc2" "0"
is "resume: a new file of the checkout is copied" "$(cat "$T/resume/install/ai-node/added-since.txt" 2>/dev/null)" "new in the checkout"
is "resume: a hidden file of the checkout is copied" "$(cat "$T/resume/install/ai-node/.hidden-since" 2>/dev/null)" "hidden"
is "resume: only the component's own env file is kept back, not a file of that name deeper down" "$(cat "$T/resume/install/ai-node/sub/.deep/.env.local" 2>/dev/null)" "deep"
is "resume: the node's settings are still its own" "$(grep '^JUSTIFIER_MODEL=' "$T/resume/install/ai-node/.env.local")" "JUSTIFIER_MODEL=changed-on-the-node"
# (A first version renamed the node's env file away for the length of the copy and back, so a
# copy that stopped in between left the node without its settings. Review, 2026-12-30.)
# A copy that fails part way: the install ends there, and the node's settings are where the node
# reads them, whole. (A file of the checkout that cannot be read makes cp fail; root reads anything.)
if [ "$(id -u)" != "0" ]; then
    echo 'unreadable' > "$T/resume/repo/ai-node/zz-unreadable"; chmod 000 "$T/resume/repo/ai-node/zz-unreadable"
    out2=$(run resume --resume-registration); rc3=$?
    chmod 600 "$T/resume/repo/ai-node/zz-unreadable"; rm -f "$T/resume/repo/ai-node/zz-unreadable"
    [ "$rc3" -ne 0 ] && ok || bad "a copy that failed did not end the resume (exit $rc3)"
    is "a failed copy: the node's AI Node settings are in place" "$(grep '^JUSTIFIER_MODEL=' "$T/resume/install/ai-node/.env.local")" "JUSTIFIER_MODEL=changed-on-the-node"
    is "a failed copy: the file keeps its mode" "$(stat -c '%a' "$T/resume/install/ai-node/.env.local" 2>/dev/null || stat -f '%Lp' "$T/resume/install/ai-node/.env.local")" "600"
    [ -z "$(find "$T/resume/install" -name '*.live')" ] && ok || bad "a failed copy left the settings under another name"
fi
# The adapter's token: where the node's own is not the checkout's, the resume says so, with the
# command, and prints neither. Jobs made from the checkout by hand would send the checkout's.
printf 'IPFS_PINNING_KEY=changed-on-the-node\nEA_API_TOKEN=%s\n' "node-token-$(printf 'n%.0s' $(seq 1 24))" > "$T/resume/install/external-adapter/.env"
printf 'IPFS_PINNING_KEY=as-installed\nEA_API_TOKEN=%s\n' "checkout-token-$(printf 'c%.0s' $(seq 1 24))" > "$T/resume/repo/external-adapter/.env"
out3=$(run resume --resume-registration)
has "resume: a token that differs from the checkout's is said" "$out3" "this node's adapter token is not the one in the checkout"
has "resume: with the command that settles the live jobs" "$out3" "job-template.cjs check --install-dir"
hasnt "resume: neither token is printed" "$out3" "node-token-\|checkout-token-"
is "resume: the node's token is the one kept" "$(grep -c '^EA_API_TOKEN=node-token-' "$T/resume/install/external-adapter/.env")" "1"
sed -i.b "s/^EA_API_TOKEN=.*/$(grep '^EA_API_TOKEN=' "$T/resume/install/external-adapter/.env")/" "$T/resume/repo/external-adapter/.env"
hasnt "resume: the same token on both sides: nothing to say" "$(run resume --resume-registration)" "adapter token is not the one"
hasnt "resume: step 2 did not run" "$trace" "step setup-environment.sh"
has "resume: registration has node" "$trace" "step register-oracle-dispatcher.sh node=v20.18.1"
has "resume: the post-installation node calls ran" "$trace" "node-call .*configure-service-auth.cjs configure"
hasnt "resume: nothing was not found" "$out" "command not found"

############################################
# The real configure-node.sh, run by itself
############################################
# It gets as far as the Chainlink credentials, which are not here: past every node call of its
# start, which is what this is about.
C="$T/conf/repo"; mkdir -p "$C/installer/bin" "$C/installer/lib" "$C/installer/util" "$C/chainlink-node" "$T/conf/home"
cp "$ROOT/bin/configure-node.sh" "$C/installer/bin/"; cp "$ROOT/lib/"*.sh "$C/installer/lib/"
: > "$C/installer/bin/key-management.sh"; : > "$C/chainlink-node/basicJobSpec"; : > "$C/installer/util/job-template.cjs"
printf 'DEPLOYMENT_NETWORK="base_sepolia"\nNETWORK_TYPE="testnet"\nBASE_SEPOLIA_RPC_HTTP_URLS="http://127.0.0.1:1"\n' > "$C/installer/.env"
echo 'OPERATOR_ADDR="0x0000000000000000000000000000000000000001"' > "$C/installer/.contracts"
conf() { ( cd "$C" && env -i HOME="$T/conf/home" PATH="$CLEAN" TRACE="$T/conf/trace" TERM=dumb VERDIKTA_UNATTENDED=1 \
    bash installer/bin/configure-node.sh 2>&1 ); }
: > "$T/conf/trace"
out=$(conf); rc=$?
is "configure-node.sh, no Node.js anywhere: exit 1, not 127" "$rc" "1"
has "configure-node.sh, no Node.js anywhere: the reason" "$out" "Node.js is not available, and configuring the node's jobs and bridges needs it"
hasnt "configure-node.sh, no Node.js anywhere: no shell error" "$out" "command not found"
fake_nvm "$T/conf/home" 20.18.1
out=$(conf); rc=$?
has "configure-node.sh, nvm in HOME: its first node call ran" "$(cat "$T/conf/trace")" "node-call .*job-template.cjs mode"
has "configure-node.sh, nvm in HOME: and was read" "$out" "Operator request-authorization v1 verified"
hasnt "configure-node.sh, nvm in HOME: nothing was not found" "$out" "command not found"

# Every script install.sh starts after step 2, and install.sh itself: one that calls node, npm
# or npx as a command either loads Node.js itself or is started by install.sh, which has.
for f in "$ROOT/bin/install.sh" "$ROOT/bin/configure-node.sh"; do
    if grep -q 'lib/node-env.sh' "$f" && grep -q 'require_node_env' "$f"; then ok; else bad "${f##*/} does not load Node.js through lib/node-env.sh"; fi
done

# No shell script writes `!` against the command it negates: `if !"$x"` runs a command named "!…".
glued=$(grep -rnE --include='*.sh' '(^|[;&|(]|\bthen|\bdo|\bif|\belif|\bwhile|\buntil)[[:space:]]+!["$./~]' "$ROOT/bin" "$ROOT/util" "$ROOT/lib" "$ROOT/../ai-node" "$ROOT/../external-adapter" "$ROOT/../code-runner" --exclude-dir=node_modules --exclude-dir=.next 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
[ -z "$glued" ] && ok || bad "a '!' is written against its command: $glued"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
