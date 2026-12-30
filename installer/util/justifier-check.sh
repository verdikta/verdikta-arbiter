#!/bin/bash
#
# Verdikta Arbiter: does the provider answer for the node's justifier model?
#
# The justifier writes the final justification of every request, and a code-review claim has no
# result without it (CODE_REVIEW_JUSTIFIER_FAILED). Nothing else on a node asks a provider about
# that one model before a real request does: the doctor calls no model, and a model its provider
# retired looks like any other name in a file. In December 2026 the installer's default justifier
# was retired by its provider, and nodes were installed with it, registered, and failed claims.
#
# This asks the configured justifier ONE short question through the running AI Node
# (POST /api/generate): the same provider class, key and gateway a justification's call takes.
# It costs a few tokens of the operator's provider credit, which is why it is a tool of its own
# and not a doctor check. A model this release knows as retired (justifier-models.json) fails
# without a call.
#
#   justifier-check.sh [--install-dir DIR] [--json] [--timeout SECONDS]
#
# Without --install-dir it judges the install this copy lies in, else the one at
# /root/verdikta-arbiter-node or ~/verdikta-arbiter-node. Run from a checkout it never judges the
# checkout's own ai-node/.env.local, which is not what the node runs.
#
#   JUSTIFIER PASS     the provider answered for the model
#   JUSTIFIER FAIL     it did not: the model is not served, the key is refused, quota, an error
#   JUSTIFIER UNKNOWN  it could not be asked: no AI Node, no service token, no model set
#
# Exit 0 PASS, 1 FAIL, 2 UNKNOWN, 64 misuse. The provider's own words are never printed (they can
# quote a key): the reason is one of this script's sentences, and the whole message is in the AI
# Node's log. The service token is read from ai-node/.env.local and reaches curl on its standard
# input, never on a command line.

set -u

INSTALL_DIR=""
JSON=0
TIMEOUT=90
while [ $# -gt 0 ]; do
    case "$1" in
        --install-dir) shift; INSTALL_DIR="${1:-}"; shift ;;
        --json)        JSON=1; shift ;;
        --timeout)     shift; TIMEOUT="${1:-}"; shift ;;
        -h|--help)     sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1 (see --help)" >&2; exit 64 ;;
    esac
done
case "$TIMEOUT" in ''|*[!0-9]*) echo "--timeout needs a number of seconds" >&2; exit 64 ;; esac

# Which node? The one this copy is installed in, else the install at its usual place. Never a
# checkout: a checkout has an ai-node folder and an .env.local of its own (what the node's were on
# the day of the install), and until 2026-12-30 this script, run from one, walked up to it first
# and judged that file: it could say PASS for a model the node does not run (review). An install's
# root is told from a checkout's by the management scripts that lie in it.
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
is_install_root() { [ -d "$1/ai-node" ] && [ -f "$1/start-arbiter.sh" ]; }
if [ -z "$INSTALL_DIR" ]; then
    for _cand in "$SELF_DIR" "/root/verdikta-arbiter-node" "$HOME/verdikta-arbiter-node"; do
        if is_install_root "$_cand" 2>/dev/null; then INSTALL_DIR="$_cand"; break; fi
    done
fi

VERDICT=""; REASON=""; MODEL=""; HTTP=""; SECONDS_TAKEN=""
finish() { # finish VERDICT REASON
    VERDICT="$1"; REASON="$2"
    if [ "$JSON" = 1 ]; then
        python3 - "$VERDICT" "$MODEL" "$REASON" "$HTTP" "$SECONDS_TAKEN" <<'PY'
import json, sys
verdict, model, reason, http, seconds = sys.argv[1:6]
print(json.dumps({
    "schema": "verdikta.justifier-check/1",
    "verdict": verdict.lower(),
    "justifier": model,
    "reason": reason,
    "httpStatus": int(http) if http.isdigit() else None,
    "seconds": int(seconds) if seconds.isdigit() else None,
}))
PY
    else
        echo "JUSTIFIER $VERDICT  ${MODEL:-(no model)}  $REASON"
    fi
    case "$VERDICT" in PASS) exit 0 ;; FAIL) exit 1 ;; *) exit 2 ;; esac
}

command -v python3 >/dev/null 2>&1 || { echo "JUSTIFIER UNKNOWN  python3 is not installed"; exit 2; }
command -v curl >/dev/null 2>&1 || finish UNKNOWN "curl is not installed"
[ -n "$INSTALL_DIR" ] && [ -d "$INSTALL_DIR/ai-node" ] || finish UNKNOWN "no arbiter installation found: run the copy in the install directory, or name the directory with --install-dir"
ENV_FILE="$INSTALL_DIR/ai-node/.env.local"
[ -f "$ENV_FILE" ] || finish UNKNOWN "ai-node/.env.local is not there"
# Said beside the verdict (not in the JSON line): whose setting this is.
[ "$JSON" = 1 ] || echo "Judging the justifier of the node in $INSTALL_DIR" >&2

# One value of a KEY=value file: the last line for the key, quotes off. Printed to the caller only.
env_value() {
    python3 - "$1" "$2" <<'PY'
import re, sys
key, path = sys.argv[1], sys.argv[2]
value = ""
try:
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            m = re.match(r"^\s*(?:export\s+)?" + re.escape(key) + r"\s*=\s*(.*?)\s*$", line)
            if m:
                value = m.group(1)
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                    value = value[1:-1]
except OSError:
    pass
sys.stdout.write(value)
PY
}

MODEL="$(env_value JUSTIFIER_MODEL "$ENV_FILE")"
[ -n "$MODEL" ] || finish UNKNOWN "JUSTIFIER_MODEL is not set in ai-node/.env.local"
case "$MODEL" in
    ?*:?*) ;;
    *) finish FAIL "JUSTIFIER_MODEL is not Provider:model" ;;
esac
case "$MODEL" in
    *[!A-Za-z0-9._:/\ -]*) MODEL="(unreadable)"; finish FAIL "JUSTIFIER_MODEL holds a character no model name has" ;;
esac
PROVIDER="${MODEL%%:*}"
NAME="${MODEL#*:}"

# Known to this release as retired: no call is needed, and none is made.
for tool in "$INSTALL_DIR/justifier-models.py" "$INSTALL_DIR/installer/util/justifier-models.py" "$SELF_DIR/justifier-models.py"; do
    if [ -f "$tool" ] && [ -f "${tool%.py}.json" ]; then
        if retired="$(python3 "$tool" retired "$MODEL" 2>/dev/null)"; then
            use="$(printf '%s' "$retired" | cut -f2)"
            finish FAIL "this release knows the model as retired by its provider (since $(printf '%s' "$retired" | cut -f1))${use:+; it offers $use in its place}"
        fi
        break
    fi
done

TOKEN="$(env_value AI_NODE_API_TOKEN "$ENV_FILE")"
[ -n "$TOKEN" ] || finish UNKNOWN "AI_NODE_API_TOKEN is not set in ai-node/.env.local"
case "$TOKEN" in *[!A-Za-z0-9_-]*) finish UNKNOWN "AI_NODE_API_TOKEN in ai-node/.env.local is not a service token" ;; esac
URL="${VERDIKTA_AI_NODE_URL:-http://127.0.0.1:3000}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verdikta-justifier.XXXXXXXX")" || finish UNKNOWN "no temporary directory"
trap 'rm -rf "$WORK"' EXIT
STARTED=$(date +%s)
CURL_RC=0
HTTP="$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | curl --config - -sS -o "$WORK/body" -w '%{http_code}' \
    --max-time "$TIMEOUT" \
    --form-string "provider=$PROVIDER" --form-string "model=$NAME" \
    --form-string "prompt=Reply with the single word OK." \
    "$URL/api/generate" 2>"$WORK/err")" || CURL_RC=$?
SECONDS_TAKEN=$(( $(date +%s) - STARTED ))
TOKEN=""

if [ "$CURL_RC" != 0 ]; then
    HTTP=""
    case "$CURL_RC" in
        7)  finish UNKNOWN "the AI Node does not answer at $URL (is the arbiter started?)" ;;
        28) finish FAIL "no answer within $TIMEOUT s" ;;
        *)  finish UNKNOWN "the AI Node could not be asked (curl exit $CURL_RC)" ;;
    esac
fi

# The AI Node's answer, read to a verdict. Its error text is the provider's and is not printed.
# (No apostrophe inside this here-document: bash 3.2 cannot read one within a command substitution.)
READ="$(python3 - "$WORK/body" "$HTTP" <<'PY'
import json, re, sys
path, status = sys.argv[1], sys.argv[2]
try:
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        body = json.load(handle)
except (OSError, ValueError):
    body = None
if status == "200" and isinstance(body, dict) and isinstance(body.get("result"), str) and body["result"].strip():
    print("PASS\tthe provider answered")
    sys.exit(0)
if status in ("401", "503") and isinstance(body, dict) and body.get("error") in ("Unauthorized", "Service authentication is not configured"):
    print("UNKNOWN\tthe AI Node refused the service token in ai-node/.env.local (restart the AI Node after a change of ai-node/.env.local)")
    sys.exit(0)
text = ""
if isinstance(body, dict) and isinstance(body.get("error"), str):
    text = body["error"].lower()
rules = [
    # What OpenRouter says of a key it no longer knows; "not found" below would read it as a model.
    (r"user not found", "the provider refused the key"),
    (r"\b404\b|not[ _]found|does not exist|no such model|unknown model|invalid model|decommission|deprecat|retired|no longer (available|supported)|is not supported|unsupported model|no endpoints found",
     "the provider does not serve this model (retired, or the name is wrong)"),
    (r"\b40[13]\b|unauthori[sz]ed|invalid[ _a-z]*api[ _-]?key|incorrect api key|authentication|permission|forbidden|user not found",
     "the provider refused the key"),
    (r"\b429\b|rate limit|quota|billing|insufficient|credit",
     "the provider refused for quota, rate or billing"),
    (r"timeout|timed out|etimedout|econnre|enotfound|eai_again|fetch failed|network|socket",
     "the provider could not be reached from this host"),
    (r"unsupported provider|api key .*not (set|configured)|no api key|missing .*api key",
     "the AI Node has no route to this provider (no key for it and none for OpenRouter)"),
]
for pattern, reason in rules:
    if re.search(pattern, text):
        print("FAIL\t" + reason)
        sys.exit(0)
if status == "200":
    print("FAIL\tthe answer was empty")
else:
    print("FAIL\tthe request failed (HTTP %s from the AI Node; its log has the message of the provider)" % status)
PY
)"
finish "$(printf '%s' "$READ" | cut -f1)" "$(printf '%s' "$READ" | cut -f2)${SECONDS_TAKEN:+ (${SECONDS_TAKEN} s)}"
