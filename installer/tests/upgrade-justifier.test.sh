#!/bin/bash
# What an upgrade says and does about the justifier model: the REAL upgrade-arbiter.sh, run
# unattended from its first line to its "proceed?" question, which the answers say no to.
#
# Until 2026-12-30 the upgrade's justifier lines stood inside the API-key review. That review's
# default is no, and an unattended upgrade may not answer yes to it (validate-answers.sh refuses
# VA_UPGRADE_REVIEW_API_KEYS=y), so:
#   - a node whose justifier its provider had retired was upgraded without a word about it;
#   - VA_UPGRADE_UPDATE_JUSTIFIER=y with VA_JUSTIFIER_MODEL passed the answer check and was
#     never applied;
#   - where an interactive run did reach the lines, they wrote one of the four places the
#     installer keeps the choice in.
# The test that existed ran those lines by themselves, cut out of the script with awk. They
# passed. This one runs the script, so that what it proves is that an upgrade reaches them:
# unattended (the case that was broken), and with the answers typed.
#
# The stand-ins: `node` (answers the operator-contract question, as a node with a current
# contract would), the tools that look for a running arbiter (nothing runs here), and a local
# address that answers the upgrade's RPC preflight (eth_chainId over HTTP, a TCP connect). The
# upgrade itself, its prompt library, its answer check, the justifier tool and the list are the
# repository's own. RETIRED is the one model name written here.
# Run: bash installer/tests/upgrade-justifier.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RETIRED="OpenAI:gpt-5-nano-2025-08-07"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if printf '%s\n' "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $(printf '%s\n' "$2" | tail -14)"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $(printf '%s\n' "$2" | grep -- "$3" | head -3)"; else ok; fi; }
is()    { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'kill "${RPC_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT
TOOL="$ROOT/util/justifier-models.py"
menu=$(python3 "$TOOL" menu)
first=$(printf '%s\n' "$menu" | head -1 | cut -f2,3 | tr '\t' ':')
use=$(python3 "$TOOL" retired "$RETIRED" | cut -f2)
# An offered model of a provider the node below has no key for.
other=$(printf '%s\n' "$menu" | awk -F'\t' '$2 == "Anthropic" {print $2 ":" $3; exit}')
[ -n "$first" ] && [ -n "$use" ] && [ -n "$other" ] && ok || bad "the list gives no first model, replacement or Anthropic model"

# Stand-ins, first on PATH.
BIN="$T/bin"; mkdir -p "$BIN"
cat > "$BIN/node" <<'SH'
#!/bin/bash
echo "node $*" >> "${TRACE:-/dev/null}"
case "$*" in
    --version) echo v20.18.1 ;;
    *"job-template.cjs mode"*) echo '{"mode":"v1"}' ;;
esac
exit 0
SH
for name in lsof netstat ss curl docker; do printf '#!/bin/bash\nexit 1\n' > "$BIN/$name"; done
chmod +x "$BIN"/*
CLEAN="$BIN:/usr/bin:/bin:/usr/sbin:/sbin"

# What the upgrade's RPC preflight asks before it goes on: one JSON-RPC answer, one open port.
python3 - "$T/rpc.port" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", "0")))
        data = json.dumps({"jsonrpc": "2.0", "id": 1, "result": "0x14a34"}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
server = HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as handle: handle.write(str(server.server_address[1]))
server.serve_forever()
PY
RPC_PID=$!
disown "$RPC_PID" 2>/dev/null || true
for _ in $(seq 1 50); do [ -s "$T/rpc.port" ] && break; sleep 0.1; done
RPC_PORT=$(cat "$T/rpc.port")

# tree NAME MODEL: a checkout (HOME/verdikta-arbiter, a copy of the repository's installer) and an
# install made from it (HOME/verdikta-arbiter-node) whose justifier is MODEL in all four places.
tree() {
    local h="$T/$1/home" model="$2" d
    local co="$h/verdikta-arbiter" in="$h/verdikta-arbiter-node"
    mkdir -p "$co/installer" "$co/chainlink-node" "$co/ai-node" "$in/installer" "$in/chainlink-node" "$in/ai-node"
    cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/util" "$ROOT/config" "$co/installer/"
    cp "$ROOT/../chainlink-node/basicJobSpec" "$co/chainlink-node/"
    cp "$ROOT/../chainlink-node/basicJobSpec" "$in/chainlink-node/"
    for d in "$co" "$in"; do
        printf 'OPENAI_API_KEY=k\nLOG_LEVEL=info\nJUSTIFIER_MODEL=%s\n' "$model" > "$d/ai-node/.env.local"
        printf 'DEPLOYMENT_NETWORK="base_sepolia"\nNETWORK_TYPE="testnet"\nBASE_SEPOLIA_RPC_HTTP_URLS="http://127.0.0.1:%s"\nBASE_SEPOLIA_RPC_WS_URLS="ws://127.0.0.1:%s"\nJUSTIFICATION_MODEL_PROVIDER="%s"\nJUSTIFICATION_MODEL_NAME="%s"\n' "$RPC_PORT" "$RPC_PORT" "${model%%:*}" "${model#*:}" > "$d/installer/.env"
        chmod 600 "$d/ai-node/.env.local" "$d/installer/.env"
    done
    printf 'OPENAI_API_KEY="k"\nANTHROPIC_API_KEY=""\nHYPERBOLIC_API_KEY=""\nXAI_API_KEY=""\nOPENROUTER_API_KEY=""\n' > "$in/installer/.api_keys"
    echo 'OPERATOR_ADDR="0x0000000000000000000000000000000000000001"' > "$in/installer/.contracts"
    for d in start-arbiter.sh stop-arbiter.sh arbiter-status.sh; do printf '#!/bin/bash\necho "RAN %s" >> "%s"\n' "$d" "$T/$1/ran" > "$in/$d"; chmod +x "$in/$d"; done
    : > "$T/$1/ran"; : > "$T/$1/trace"
}
# upgrade NAME [KEY=VALUE ...]: the real script, unattended, with these answers and "proceed? no".
upgrade() {
    local name="$1"; shift
    local h="$T/$name/home" a="$T/$name/answers.env" kv
    { echo "VA_INSTALL_DIR=\"$h/verdikta-arbiter-node\""; echo 'VA_UPGRADE_PROCEED="n"'; for kv in "$@"; do echo "${kv%%=*}=\"${kv#*=}\""; done; } > "$a"
    ( cd "$h/verdikta-arbiter" && env -i HOME="$h" PATH="$CLEAN" TERM=dumb TRACE="$T/$name/trace" \
        bash installer/bin/upgrade-arbiter.sh --answers "$a" 2>&1 )
}
four() { # four NAME: the justifier as each of the four places has it, one line
    local h="$T/$1/home"
    printf '%s|%s|%s|%s' \
        "$(grep '^JUSTIFIER_MODEL=' "$h/verdikta-arbiter-node/ai-node/.env.local" | cut -d= -f2-)" \
        "$(. "$h/verdikta-arbiter-node/installer/.env"; echo "$JUSTIFICATION_MODEL_PROVIDER:$JUSTIFICATION_MODEL_NAME")" \
        "$(. "$h/verdikta-arbiter/installer/.env"; echo "$JUSTIFICATION_MODEL_PROVIDER:$JUSTIFICATION_MODEL_NAME")" \
        "$(grep '^JUSTIFIER_MODEL=' "$h/verdikta-arbiter/ai-node/.env.local" | cut -d= -f2-)"
}

############################################
# 1. A default unattended upgrade of a node whose justifier was retired
############################################
tree plain "$RETIRED"
out=$(upgrade plain); rc=$?
is "default: the run ends where the answers say (proceed: no)" "$rc" "0"
has "default: it got to the last question before anything is stopped" "$out" "Upgrade cancelled by user"
# The key review was not entered: its default, as in every unattended upgrade.
has "default: the key review was skipped" "$out" "Skipping API key configuration"
has "default: the retired justifier is said all the same" "$out" "JUSTIFIER MODEL RETIRED: $RETIRED was retired by its provider"
has "default: with what it means" "$out" "writes no justification and fails every code-review claim until it is changed (this release offers $use)"
has "default: with the unattended answers that change it" "$out" "VA_UPGRADE_UPDATE_JUSTIFIER=y with VA_JUSTIFIER_MODEL=\"$use\""
has "default: and the command for afterwards" "$out" "update-justifier-model.sh --model \"$use\""
# Said where the run ends too, not only where it scrolled past.
is "default: said again at the end of the run" "$(printf '%s\n' "$out" | grep -c "JUSTIFIER MODEL RETIRED: $RETIRED")" "2"
has "default: the question was asked and answered by its default" "$out" "Update JUSTIFIER_MODEL now? (y/n): n  \[unattended: VA_UPGRADE_UPDATE_JUSTIFIER\]"
# The node's setting is the operator's: nothing was changed without an answer.
is "default: all four places still name the node's model" "$(four plain)" "$RETIRED|$RETIRED|$RETIRED|$RETIRED"
hasnt "default: the ERR trap did not fire" "$out" "Upgrade failed"
is "default: nothing of the node was started or stopped" "$(cat "$T/plain/ran")" ""

############################################
# 2. The unattended pair changes the model, through the tool that writes every place
############################################
tree pair "$RETIRED"
out=$(upgrade pair VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$first"); rc=$?
is "the pair: the run ends well" "$rc" "0"
has "the pair: the retired justifier is said first" "$out" "JUSTIFIER MODEL RETIRED: $RETIRED"
has "the pair: the model is set" "$out" "JUSTIFIER_MODEL set to: $first"
is "the pair: all four places name the new model" "$(four pair)" "$first|$first|$first|$first"
has "the pair: the rest of the node's file is kept" "$(cat "$T/pair/home/verdikta-arbiter-node/ai-node/.env.local")" "^OPENAI_API_KEY=k$"
is "the pair: the node's file keeps its mode" "$(stat -c '%a' "$T/pair/home/verdikta-arbiter-node/ai-node/.env.local" 2>/dev/null || stat -f '%Lp' "$T/pair/home/verdikta-arbiter-node/ai-node/.env.local")" "600"
# Once changed it is no longer said to be retired at the end, and a cancelled run says what is left to do.
is "the pair: the retired line is not repeated after the change" "$(printf '%s\n' "$out" | grep -c "JUSTIFIER MODEL RETIRED")" "1"
has "the pair: a run that stops here says the AI Node was not restarted" "$out" "nothing was restarted. To apply it"
hasnt "the pair: the ERR trap did not fire" "$out" "Upgrade failed"
is "the pair: nothing of the node was started or stopped" "$(cat "$T/pair/ran")" ""

############################################
# 3. A model that cannot be set ends the run before anything is stopped
############################################
# An offered model of a provider this node has no key for: the tool refuses it.
tree nokey "$RETIRED"
out=$(upgrade nokey VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$other"); rc=$?
is "no key for the model: the run fails" "$rc" "1"
has "no key for the model: the tool's own reason" "$out" "No API key configured for anthropic AND no OPENROUTER_API_KEY set"
has "no key for the model: said as a failure with what to change" "$out" "JUSTIFIER UPDATE FAILED: update-justifier-model.sh did not set VA_JUSTIFIER_MODEL"
has "no key for the model: the two ways out" "$out" "Correct VA_JUSTIFIER_MODEL, or set VA_UPGRADE_UPDATE_JUSTIFIER=n"
has "no key for the model: nothing was stopped" "$out" "Nothing was changed, and the arbiter was not stopped"
hasnt "no key for the model: it did not go on to the upgrade" "$out" "Do you want to proceed with the upgrade"
is "no key for the model: all four places are as they were" "$(four nokey)" "$RETIRED|$RETIRED|$RETIRED|$RETIRED"
hasnt "no key for the model: the ERR trap did not fire" "$out" "Upgrade failed"

# An answers file that names the retired model itself (one written for an earlier release): the
# answer check ends the run before the upgrade's first step, and says exactly what to change.
tree stale "$RETIRED"
out=$(upgrade stale VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$RETIRED"); rc=$?
is "answers naming the retired model: exit 65" "$rc" "65"
has "answers naming the retired model: what to set" "$out" "Set VA_JUSTIFIER_MODEL=\"$use\" (what this release offers in its place), or set VA_UPGRADE_UPDATE_JUSTIFIER=n to upgrade with the model the node has"
is "answers naming the retired model: nothing was changed" "$(four stale)" "$RETIRED|$RETIRED|$RETIRED|$RETIRED"
hasnt "answers naming the retired model: the upgrade did not start" "$out" "API Key Configuration"

############################################
# 4. A node whose justifier is offered
############################################
tree fine "$first"
out=$(upgrade fine); rc=$?
is "an offered justifier: the run ends well" "$rc" "0"
hasnt "an offered justifier: no retired line" "$out" "RETIRED"
has "an offered justifier: the current model is named" "$out" "Current JUSTIFIER_MODEL: $first"
is "an offered justifier: nothing was changed" "$(four fine)" "$first|$first|$first|$first"

############################################
# 5. An interactive upgrade: the question is asked when the model is retired, and only then
############################################
# The answers are typed, here on standard input, in the order the upgrade asks: the key review
# (no), the justifier (yes, and the model), the RPC lists (no), proceed (no).
interactive() { # interactive NAME ANSWERS
    local h="$T/$1/home"
    ( cd "$h/verdikta-arbiter" && printf "$2" | env -i HOME="$h" PATH="$CLEAN" TERM=dumb TRACE="$T/$1/trace" \
        bash installer/bin/upgrade-arbiter.sh --target-dir "$h/verdikta-arbiter-node" 2>&1 )
}
tree typed "$RETIRED"
out=$(interactive typed "n\ny\n$first\nn\nn\n"); rc=$?
is "interactive: the run ends where the answers say" "$rc" "0"
has "interactive: the key review was answered no" "$out" "Skipping API key configuration"
has "interactive: the retired justifier is said" "$out" "JUSTIFIER MODEL RETIRED: $RETIRED"
has "interactive: the model was set" "$out" "JUSTIFIER_MODEL set to: $first"
is "interactive: all four places name the new model" "$(four typed)" "$first|$first|$first|$first"
has "interactive: it got to the last question" "$out" "Upgrade cancelled by user"
hasnt "interactive: the ERR trap did not fire" "$out" "Upgrade failed"
# No to the question: the node keeps its model, and the upgrade says once more what that means.
tree typedno "$RETIRED"
out=$(interactive typedno "n\nn\nn\nn\n"); rc=$?
is "interactive, answered no: the run ends well" "$rc" "0"
is "interactive, answered no: nothing was changed" "$(four typedno)" "$RETIRED|$RETIRED|$RETIRED|$RETIRED"
is "interactive, answered no: said where found and where the run ends" "$(printf '%s\n' "$out" | grep -c "JUSTIFIER MODEL RETIRED: $RETIRED")" "2"
# A node whose model is offered is not asked at all (one question fewer: review, RPC, proceed).
tree typedfine "$first"
out=$(interactive typedfine "n\nn\nn\n"); rc=$?
is "interactive, an offered model: the run ends well" "$rc" "0"
hasnt "interactive, an offered model: the question is not asked" "$out" "Update JUSTIFIER_MODEL now"
has "interactive, an offered model: it got to the last question" "$out" "Upgrade cancelled by user"

############################################
# 6. The script itself
############################################
UP="$ROOT/bin/upgrade-arbiter.sh"
# The justifier lines are outside the key review: the review's own "if" has closed before them.
review=$(grep -n 'VA_UPGRADE_REVIEW_API_KEYS; then' "$UP" | head -1 | cut -d: -f1)
skipped=$(grep -n 'Skipping API key configuration' "$UP" | head -1 | cut -d: -f1)
said=$(grep -n 'JUSTIFIER MODEL RETIRED:' "$UP" | head -1 | cut -d: -f1)
asked=$(grep -n 'VA_UPGRADE_UPDATE_JUSTIFIER; then' "$UP" | head -1 | cut -d: -f1)
[ -n "$review" ] && [ -n "$skipped" ] && [ -n "$said" ] && [ -n "$asked" ] && [ "$review" -lt "$skipped" ] && [ "$skipped" -lt "$said" ] && [ "$said" -lt "$asked" ] && ok \
    || bad "the justifier lines are not after the key review's end (review $review, its else $skipped, retired line $said, question $asked)"
# The upgrade changes the model through the tool, and writes no env file of the node itself for it.
grep -q 'update-justifier-model.sh" --model "\$NEW_JUSTIFIER" --install-dir "\$TARGET_DIR" --no-restart' "$UP" && ok || bad "the upgrade does not change the justifier through update-justifier-model.sh"
grep -Eq 'sed -i[^|]*JUSTIFIER_MODEL=|JUSTIFIER_MODEL=%s.*>> *"\$AI_NODE_ENV_LOCAL"' "$UP" && bad "the upgrade still writes JUSTIFIER_MODEL into one file by itself" || ok

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
