#!/bin/bash
#
# Verdikta Arbiter — Justifier model rotation tool
#
# Updates JUSTIFIER_MODEL in the AI Node's .env.local file, validates the
# provider class, warns about common foot-guns (Ollama without a running
# Ollama daemon, malformed values), shows the effective OpenRouter mapping
# when applicable, and restarts the AI Node so the new value takes effect.
#
# JUSTIFIER_MODEL syntax:
#     Provider:model-name
#
#   - Provider class is normalized; accepted values:
#       OpenAI, Anthropic, xAI (Grok), Hyperbolic, Open-source (= Ollama)
#   - For OpenRouter-routed setups (no native key for that class but
#     OPENROUTER_API_KEY set), the model name is mapped through the table
#     at ai-node/src/config/openrouter-models.ts.
#   - Ollama is local-only and NEVER routed through OpenRouter.
#
# Usage:
#   ./update-justifier-model.sh                          # interactive
#   ./update-justifier-model.sh --model OpenAI:gpt-6-luna
#   ./update-justifier-model.sh --dry-run                # show changes, don't write
#   ./update-justifier-model.sh --no-restart             # update .env.local but don't restart AI Node
#   ./update-justifier-model.sh --install-dir DIR        # override install root
#
# Exit codes: 0 success, 1 user-visible failure, 64 misuse.
#

set -o pipefail

############################################
# Colors
############################################
if [ -t 1 ]; then
    C_RED='\033[0;31m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'
    C_BLUE='\033[0;34m'; C_DIM='\033[2m'; C_BOLD='\033[1m'; C_NC='\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_DIM='' C_BOLD='' C_NC=''
fi

############################################
# Args
############################################
MODEL=""
DRY_RUN=0
RESTART=1
INSTALL_DIR=""

usage() {
    cat <<EOF
Usage: $0 [--model "Provider:model-name"] [--dry-run] [--no-restart] [--install-dir DIR] [-h]

  --model VAL        Provide JUSTIFIER_MODEL value inline (skip prompt).
  --dry-run          Validate the value and show what would change; don't write or restart.
  --no-restart       Update .env.local but don't restart the AI Node.
  --install-dir DIR  Override autodetected install root (default: /root/verdikta-arbiter-node).
  -h, --help         This help.

Accepted provider classes (case-insensitive):
  OpenAI, Anthropic, xAI (a.k.a. Grok), Hyperbolic, Open-source (a.k.a. Ollama)

For an operator with only OPENROUTER_API_KEY, the gateway routes any non-Ollama
class through OpenRouter automatically.

The models this release offers, and the ones known to be retired by their provider, are in
justifier-models.json beside this script (list them: python3 justifier-models.py menu). A
retired model is refused here. Whether the provider answers for the model you set is what
justifier-check.sh asks, with one short question to the running AI Node.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --model)       shift; MODEL="${1:-}"; shift ;;
        --dry-run)     DRY_RUN=1; shift ;;
        --no-restart)  RESTART=0; shift ;;
        --install-dir) shift; INSTALL_DIR="${1:-}"; shift ;;
        -h|--help)     usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 64 ;;
    esac
done

############################################
# Locate install dir
############################################
if [ -z "$INSTALL_DIR" ]; then
    if   [ -d "/root/verdikta-arbiter-node/ai-node" ]; then
        INSTALL_DIR="/root/verdikta-arbiter-node"
    elif [ -d "$HOME/verdikta-arbiter-node/ai-node" ]; then
        INSTALL_DIR="$HOME/verdikta-arbiter-node"
    else
        d="$(dirname "$(readlink -f "$0")")"
        while [ "$d" != "/" ]; do
            if [ -d "$d/ai-node" ]; then INSTALL_DIR="$d"; break; fi
            d="$(dirname "$d")"
        done
    fi
fi
[ -z "$INSTALL_DIR" ] && { echo -e "${C_RED}ERROR: could not locate install dir (try --install-dir).${C_NC}" >&2; exit 1; }
AI_NODE_DIR="$INSTALL_DIR/ai-node"
AI_NODE_ENV="$AI_NODE_DIR/.env.local"

# The list of justifier models (installer/util/justifier-models.json): the copy beside this
# script first. An upgrade runs the new release's copy of this tool against an install that may
# still hold an older list, and the older list does not know what was retired since.
JUSTIFIER_TOOL=""
for _cand in "$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")/justifier-models.py" \
             "$INSTALL_DIR/justifier-models.py" "$INSTALL_DIR/installer/util/justifier-models.py"; do
    if [ -f "$_cand" ] && [ -f "${_cand%.py}.json" ]; then JUSTIFIER_TOOL="$_cand"; break; fi
done

if [ ! -d "$AI_NODE_DIR" ]; then
    echo -e "${C_RED}ERROR: ai-node directory not found at $AI_NODE_DIR.${C_NC}" >&2
    exit 1
fi

############################################
# Prompt if --model not supplied
############################################
echo -e "${C_BLUE}${C_BOLD}Verdikta Arbiter — rotate JUSTIFIER_MODEL${C_NC}"

# Show current value (if any) so the operator has context
if [ -f "$AI_NODE_ENV" ] && grep -q '^JUSTIFIER_MODEL=' "$AI_NODE_ENV"; then
    CURRENT=$(grep '^JUSTIFIER_MODEL=' "$AI_NODE_ENV" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
    echo "Current value: ${C_DIM}${CURRENT}${C_NC}"
else
    CURRENT=""
    echo "Current value: ${C_DIM}(not set; AI Node falls back to default-justifier-model which fails at runtime)${C_NC}"
fi

if [ -z "$MODEL" ]; then
    echo
    echo "Enter the new value in the form ${C_BOLD}Provider:model-name${C_NC}."
    if [ -n "$JUSTIFIER_TOOL" ] && _menu="$(python3 "$JUSTIFIER_TOOL" menu 2>/dev/null)"; then
        echo "This release offers:"
        while IFS=$'\t' read -r _n _provider _model _label; do
            echo "  ${C_BOLD}${_provider}:${_model}${C_NC}  (${_label})"
        done <<< "$_menu"
    fi
    echo
    read -r -p "JUSTIFIER_MODEL=" MODEL
fi

if [ -z "$MODEL" ]; then
    echo -e "${C_RED}No value provided. Aborting.${C_NC}" >&2
    exit 1
fi

############################################
# 1. Format validation
############################################
echo
echo -e "${C_BLUE}Validating value…${C_NC}"
if [[ "$MODEL" != *:* ]]; then
    echo -e "${C_RED}ERROR: missing ':' separator.${C_NC}"
    echo -e "${C_YELLOW}Format must be Provider:model-name (e.g. OpenAI:gpt-6-luna)${C_NC}"
    exit 1
fi
PROVIDER_RAW="${MODEL%%:*}"
MODEL_NAME="${MODEL#*:}"

if [ -z "$PROVIDER_RAW" ] || [ -z "$MODEL_NAME" ]; then
    echo -e "${C_RED}ERROR: both provider and model name must be non-empty.${C_NC}"
    echo -e "${C_YELLOW}You provided: provider='$PROVIDER_RAW' model='$MODEL_NAME'${C_NC}"
    exit 1
fi

# Normalize provider class to canonical buckets (case-insensitive)
PROVIDER_LC=$(echo "$PROVIDER_RAW" | tr '[:upper:]' '[:lower:]')
PROVIDER_CLASS=""
case "$PROVIDER_LC" in
    openai)               PROVIDER_CLASS="openai" ;;
    anthropic)            PROVIDER_CLASS="anthropic" ;;
    xai|grok)             PROVIDER_CLASS="xai" ;;
    hyperbolic|"hyperbolic api") PROVIDER_CLASS="hyperbolic" ;;
    ollama|open-source)   PROVIDER_CLASS="ollama" ;;
    *)
        echo -e "${C_RED}ERROR: unknown provider class '$PROVIDER_RAW'.${C_NC}"
        echo -e "${C_YELLOW}Accepted classes: OpenAI, Anthropic, xAI (Grok), Hyperbolic, Open-source (Ollama)${C_NC}"
        exit 1
        ;;
esac
# The model name is written into installer/.env (JUSTIFICATION_MODEL_NAME="..."), which install.sh,
# upgrade-arbiter.sh, register-oracle.sh and the doctor read as shell: inside double quotes a
# backtick or "$(" is a command, run at the next one of them. So a name is held to the characters
# model names have (the rule of justifier-models.py, MODEL_NAME) before anything is written.
# Until 2026-12-30 it was only tested for being empty (review).
if ! [[ "$MODEL_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]{0,99}$ ]]; then
    echo -e "${C_RED}ERROR: the model name may hold letters, digits and . _ : / - only, and at most 100 characters.${C_NC}"
    echo -e "${C_YELLOW}Nothing was changed. Give the name as the provider writes it (e.g. OpenAI:gpt-6-luna).${C_NC}"
    exit 1
fi
echo -e "  provider:  ${C_BOLD}$PROVIDER_RAW${C_NC}  (normalized class: $PROVIDER_CLASS)"
echo -e "  model:     ${C_BOLD}$MODEL_NAME${C_NC}"

# A model its provider retired is refused: the justifier would answer nothing, on every request
# (2026-12: the installer's default was such a model, and nodes ran on it for days).
if [ -n "$JUSTIFIER_TOOL" ] && _retired="$(python3 "$JUSTIFIER_TOOL" retired "$MODEL" 2>/dev/null)"; then
    echo -e "${C_RED}ERROR: $MODEL was retired by its provider (since $(printf '%s' "$_retired" | cut -f1)).${C_NC}"
    _use="$(printf '%s' "$_retired" | cut -f2)"
    [ -n "$_use" ] && echo -e "${C_YELLOW}This release offers $_use in its place.${C_NC}"
    exit 1
fi

############################################
# 2. Footgun warnings
############################################
echo
echo -e "${C_BLUE}Pre-flight checks…${C_NC}"

# Detect available API keys (read installer/.api_keys if present)
HAVE_OPENAI=0; HAVE_ANTHROPIC=0; HAVE_XAI=0; HAVE_HYPERBOLIC=0; HAVE_OPENROUTER=0
if [ -f "$INSTALL_DIR/installer/.api_keys" ]; then
    # shellcheck disable=SC1091
    set +u; source "$INSTALL_DIR/installer/.api_keys"; set -u 2>/dev/null || true
    [ -n "$OPENAI_API_KEY" ]      && HAVE_OPENAI=1
    [ -n "$ANTHROPIC_API_KEY" ]   && HAVE_ANTHROPIC=1
    [ -n "$XAI_API_KEY" ]         && HAVE_XAI=1
    [ -n "$HYPERBOLIC_API_KEY" ]  && HAVE_HYPERBOLIC=1
    [ -n "$OPENROUTER_API_KEY" ]  && HAVE_OPENROUTER=1
fi

# Ollama special case: must have a running Ollama daemon since it's never routed.
if [ "$PROVIDER_CLASS" = "ollama" ]; then
    if curl -fsS --max-time 3 http://localhost:11434/api/tags >/dev/null 2>&1; then
        echo -e "${C_GREEN}  ✓ Ollama daemon reachable at localhost:11434${C_NC}"
        if curl -fsS --max-time 3 http://localhost:11434/api/tags 2>/dev/null \
            | grep -q "\"name\":\"$MODEL_NAME\""; then
            echo -e "${C_GREEN}  ✓ Ollama has the '$MODEL_NAME' model pulled${C_NC}"
        else
            echo -e "${C_YELLOW}  ⚠ Ollama is running but does NOT have '$MODEL_NAME' pulled.${C_NC}"
            echo -e "${C_YELLOW}    Pull it first: ollama pull $MODEL_NAME${C_NC}"
            echo -e "${C_YELLOW}    Otherwise justification will fail at runtime.${C_NC}"
        fi
    else
        echo -e "${C_RED}  ✗ Ollama daemon NOT reachable at localhost:11434${C_NC}"
        echo -e "${C_RED}    The Ollama provider class is LOCAL-ONLY — never routed via OpenRouter.${C_NC}"
        echo -e "${C_RED}    Without a running Ollama daemon, every justification will fail.${C_NC}"
        if [ "$HAVE_OPENROUTER" = "1" ]; then
            echo -e "${C_YELLOW}    Tip: you have OPENROUTER_API_KEY set — pick a non-Ollama class (e.g.,${C_NC}"
            echo -e "${C_YELLOW}    OpenAI:gpt-6-luna) and it will route through OpenRouter.${C_NC}"
        fi
        exit 1
    fi
else
    # Non-Ollama: must have either the matching native key OR OpenRouter
    HAVE_NATIVE_VAR="HAVE_$(echo "$PROVIDER_CLASS" | tr '[:lower:]' '[:upper:]')"
    HAVE_NATIVE="${!HAVE_NATIVE_VAR:-0}"
    if [ "$HAVE_NATIVE" = "1" ]; then
        echo -e "${C_GREEN}  ✓ Native API key found for $PROVIDER_CLASS — will route directly to the provider${C_NC}"
    elif [ "$HAVE_OPENROUTER" = "1" ]; then
        # Compute what OpenRouter will actually call (best-effort table lookup)
        case "$PROVIDER_CLASS" in
            openai)     PREFIX="openai" ;;
            anthropic)  PREFIX="anthropic" ;;
            xai)        PREFIX="x-ai" ;;
            hyperbolic) PREFIX="meta-llama" ;;
        esac
        # Mirror resolveOpenRouterModelId() from openrouter-models.ts
        EFFECTIVE=""
        if [ "$PROVIDER_CLASS" = "hyperbolic" ] && [[ "$MODEL_NAME" == *"/"* ]]; then
            EFFECTIVE="$MODEL_NAME"
        else
            EFFECTIVE="$PREFIX/$MODEL_NAME"
        fi
        # Strip trailing -YYYY-MM-DD date suffix
        STRIPPED=$(echo "$EFFECTIVE" | sed -E 's/-[0-9]{4}-[0-9]{2}-[0-9]{2}$//')
        if [ "$STRIPPED" != "$EFFECTIVE" ]; then
            EFFECTIVE="$STRIPPED"
        fi
        # Mirror OPENROUTER_MODEL_MAP from ai-node/src/config/openrouter-models.ts.
        # We check BEFORE date-stripping (some map entries include the date),
        # so the lookup order matches the TS resolver: exact → strip-date → fallback.
        # First, exact-with-date hits:
        case "$EFFECTIVE" in
            openai/gpt-5-2025-08-07)                  EFFECTIVE="openai/gpt-5" ;;
            openai/gpt-5-mini-2025-08-07)             EFFECTIVE="openai/gpt-5-mini" ;;
            openai/gpt-5-nano-2025-08-07)             EFFECTIVE="openai/gpt-5-nano" ;;
            openai/gpt-5.1-2025-11-13)                EFFECTIVE="openai/gpt-5.1" ;;
            openai/gpt-5.1-codex-2025-11-13)          EFFECTIVE="openai/gpt-5.1-codex" ;;
            openai/gpt-5.1-codex-mini-2025-11-13)     EFFECTIVE="openai/gpt-5.1-codex-mini" ;;
            openai/gpt-5.2-2025-12-11)                EFFECTIVE="openai/gpt-5.2" ;;
            anthropic/claude-3-sonnet-20240229)       EFFECTIVE="anthropic/claude-3-sonnet" ;;
            anthropic/claude-3-5-sonnet-20241022)     EFFECTIVE="anthropic/claude-3.5-sonnet" ;;
            anthropic/claude-3-5-sonnet-20240620)     EFFECTIVE="anthropic/claude-3.5-sonnet-20240620" ;;
            anthropic/claude-3-5-haiku-20241022)      EFFECTIVE="anthropic/claude-3.5-haiku" ;;
            anthropic/claude-3-7-sonnet-20250219)     EFFECTIVE="anthropic/claude-3.7-sonnet" ;;
            anthropic/claude-sonnet-4-20250514)       EFFECTIVE="anthropic/claude-sonnet-4" ;;
            anthropic/claude-sonnet-4-5-20250929)     EFFECTIVE="anthropic/claude-sonnet-4.5" ;;
            anthropic/claude-haiku-4-5-20251001)      EFFECTIVE="anthropic/claude-haiku-4.5" ;;
            x-ai/grok-4-1-fast-reasoning|x-ai/grok-4-1-fast-non-reasoning) EFFECTIVE="x-ai/grok-4.1-fast" ;;
            x-ai/grok-4-fast-reasoning|x-ai/grok-4-fast-non-reasoning)     EFFECTIVE="x-ai/grok-4-fast" ;;
            x-ai/grok-4-0709)                         EFFECTIVE="x-ai/grok-4" ;;
            x-ai/grok-code-fast-1)                    EFFECTIVE="x-ai/grok-code-fast-1" ;;
        esac
        echo -e "${C_GREEN}  ✓ OPENROUTER_API_KEY set — will route via OpenRouter${C_NC}"
        echo -e "${C_GREEN}  ✓ Effective OpenRouter model: ${C_BOLD}$EFFECTIVE${C_NC}"
    else
        echo -e "${C_RED}  ✗ No API key configured for $PROVIDER_CLASS AND no OPENROUTER_API_KEY set${C_NC}"
        echo -e "${C_YELLOW}    The AI Node won't be able to invoke this justifier.${C_NC}"
        echo -e "${C_YELLOW}    Add OPENROUTER_API_KEY (or the native key) before applying.${C_NC}"
        exit 1
    fi
fi

############################################
# 3. Apply
############################################
echo
echo -e "${C_BLUE}Updating $AI_NODE_ENV…${C_NC}"

# The AI Node reads JUSTIFIER_MODEL from its own .env.local, and that is the value that counts.
# The installer keeps the choice in two more places, and reads it back from them: installer/.env
# (JUSTIFICATION_MODEL_PROVIDER and _NAME: what install-ai-node.sh applies, and what a re-install
# shows as the current selection), in the install and in the checkout it was installed from, and
# the checkout's own ai-node/.env.local, which install.sh copies over the install's. Until
# 2026-12-30 this tool changed the first file only, so the old model stayed in the other three
# and `install.sh --resume-registration` put it back. All of them are written now.
case "$PROVIDER_CLASS" in
    openai) PROVIDER_NAME="OpenAI" ;; anthropic) PROVIDER_NAME="Anthropic" ;; xai) PROVIDER_NAME="xAI" ;;
    hyperbolic) PROVIDER_NAME="Hyperbolic" ;; *) PROVIDER_NAME="Ollama" ;;
esac
# The checkout: beside the install root, or the conventional one in HOME. It must hold an
# installer env of its own and lie under HOME (update-rpc-endpoints.sh has the same rule and why).
CHECKOUT_DIR=""
for _cand in "$INSTALL_DIR/../verdikta-arbiter" "$HOME/verdikta-arbiter"; do
    [ -f "$_cand/installer/.env" ] || continue
    _abs="$(cd "$_cand" && pwd)"
    case "$_abs" in "$HOME"/*) ;; *) continue ;; esac
    [ "$_abs" != "$(cd "$INSTALL_DIR" && pwd)" ] || continue
    grep -q '^DEPLOYMENT_NETWORK=' "$_abs/installer/.env" || continue
    CHECKOUT_DIR="$_abs"; break
done
ALSO_ENV_FILES=()
[ -f "$INSTALL_DIR/installer/.env" ] && ALSO_ENV_FILES+=("$INSTALL_DIR/installer/.env")
[ -n "$CHECKOUT_DIR" ] && ALSO_ENV_FILES+=("$CHECKOUT_DIR/installer/.env")
ALSO_AI_ENV=""
if [ -n "$CHECKOUT_DIR" ] && [ -f "$CHECKOUT_DIR/ai-node/.env.local" ] && [ ! "$CHECKOUT_DIR/ai-node/.env.local" -ef "$AI_NODE_ENV" ]; then
    ALSO_AI_ENV="$CHECKOUT_DIR/ai-node/.env.local"
fi

# set_env_line FILE KEY VALUE: every KEY= line of FILE becomes KEY=VALUE, or one is appended.
# The value is written as given. The new text goes to a temporary file in the same folder, which
# gets the file's mode (and owner, where that is allowed) and is then renamed over it: these files
# hold the node's keys (installer/.env the deployment wallet's), and a write in place that runs
# out of disk leaves such a file empty (review 2026-12-30). A file that cannot be replaced is
# left exactly as it was, and the function says so by its exit code.
set_env_line() {
    python3 - "$1" "$2" "$3" <<'PY'
import os, re, sys, tempfile
path, key, value = sys.argv[1:4]
path = os.path.realpath(path)
with open(path) as f:
    text = f.read()
line = key + "=" + value
pattern = re.compile(r"^" + re.escape(key) + r"=.*$", re.MULTILINE)
if pattern.search(text):
    text = pattern.sub(lambda _m: line, text)
else:
    text = text + ("" if text.endswith("\n") or not text else "\n") + line + "\n"
before = os.stat(path)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix="." + os.path.basename(path) + ".")
try:
    with os.fdopen(fd, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, before.st_mode & 0o7777)
    try:
        os.chown(tmp, before.st_uid, before.st_gid)
    except OSError:
        pass
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

if [ "$DRY_RUN" = "1" ]; then
    echo -e "${C_DIM}  (--dry-run; these would be modified:)${C_NC}"
    if [ -n "$CURRENT" ]; then
        echo "  - $AI_NODE_ENV: JUSTIFIER_MODEL: replace '$CURRENT' → '$MODEL'"
    else
        echo "  - $AI_NODE_ENV: JUSTIFIER_MODEL: append '$MODEL'"
    fi
    for _f in ${ALSO_ENV_FILES[@]+"${ALSO_ENV_FILES[@]}"}; do
        echo "  - $_f: JUSTIFICATION_MODEL_PROVIDER=\"$PROVIDER_NAME\", JUSTIFICATION_MODEL_NAME=\"$MODEL_NAME\""
    done
    [ -n "$ALSO_AI_ENV" ] && echo "  - $ALSO_AI_ENV: JUSTIFIER_MODEL=$PROVIDER_NAME:$MODEL_NAME"
    echo -e "${C_GREEN}Dry run complete.${C_NC}"
    exit 0
fi

if [ ! -f "$AI_NODE_ENV" ]; then
    echo -e "${C_YELLOW}  $AI_NODE_ENV does not exist; creating it.${C_NC}"
    # The file the AI Node's provider keys go into: private from its first byte.
    ( umask 077; : > "$AI_NODE_ENV" )
fi
( umask 077; cp -p "$AI_NODE_ENV" "${AI_NODE_ENV}.bak.$(date +%Y%m%d-%H%M%S)" )

_had_line=0; grep -q '^JUSTIFIER_MODEL=' "$AI_NODE_ENV" && _had_line=1
if ! set_env_line "$AI_NODE_ENV" JUSTIFIER_MODEL "$MODEL"; then
    echo -e "${C_RED}ERROR: could not write $AI_NODE_ENV (its folder's permissions, or no space left). The file is as it was, and nothing else was changed.${C_NC}" >&2
    exit 1
fi
if [ "$_had_line" = 1 ]; then
    echo -e "${C_GREEN}  ✓ JUSTIFIER_MODEL updated in $AI_NODE_ENV${C_NC}"
else
    echo -e "${C_GREEN}  ✓ JUSTIFIER_MODEL appended to $AI_NODE_ENV${C_NC}"
fi

# ...and the installer's own copies of the choice, so that nothing it runs later brings the old
# model back. A copy that cannot be written is said: the AI Node has the new value all the same.
OTHER_FAILED=0
for _f in ${ALSO_ENV_FILES[@]+"${ALSO_ENV_FILES[@]}"}; do
    if set_env_line "$_f" JUSTIFICATION_MODEL_PROVIDER "\"$PROVIDER_NAME\"" \
        && set_env_line "$_f" JUSTIFICATION_MODEL_NAME "\"$MODEL_NAME\""; then
        echo -e "${C_GREEN}  ✓ the installer's record updated: $_f${C_NC}"
    else
        OTHER_FAILED=1
        echo -e "${C_YELLOW}  ⚠ could not update $_f: it still names the old model, and a re-install would show it as the current selection.${C_NC}"
    fi
done
if [ -n "$ALSO_AI_ENV" ]; then
    if set_env_line "$ALSO_AI_ENV" JUSTIFIER_MODEL "$PROVIDER_NAME:$MODEL_NAME"; then
        echo -e "${C_GREEN}  ✓ the checkout's copy updated: $ALSO_AI_ENV${C_NC}"
    else
        OTHER_FAILED=1
        echo -e "${C_YELLOW}  ⚠ could not update $ALSO_AI_ENV: install.sh --resume-registration would copy the old model over the install's.${C_NC}"
    fi
fi
if [ -z "$CHECKOUT_DIR" ]; then
    echo -e "${C_DIM}  (no checkout found beside the install or at $HOME/verdikta-arbiter: nothing else to update)${C_NC}"
fi

############################################
# 4. Restart AI Node (optional)
############################################

# Port-3000 helpers (ss-first, lsof-fallback) — same pattern as the EA-side
# robustness fix in update-pinata-key.sh.
port_3000_held() {
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE '[:.]3000$' && return 0
        return 1
    fi
    lsof -nP -iTCP:3000 -sTCP:LISTEN >/dev/null 2>&1
}

if [ "$RESTART" = "1" ]; then
    echo
    echo -e "${C_BLUE}Restarting the AI Node to pick up the new value…${C_NC}"
    if [ -x "$AI_NODE_DIR/stop.sh" ] && [ -x "$AI_NODE_DIR/start.sh" ]; then
        (cd "$AI_NODE_DIR" && ./stop.sh) || true
        # Active wait for port 3000 to release
        for _i in 1 2 3 4 5; do
            port_3000_held || break
            sleep 1
        done
        (cd "$AI_NODE_DIR" && ./start.sh)
        # Wait for AI Node to bind and answer (seconds for the production
        # build; .env.local is read at runtime, so no rebuild is needed)
        echo -e "${C_DIM}  waiting up to 60s for AI Node to respond on :3000…${C_NC}"
        for _i in $(seq 1 60); do
            if curl -fsS --max-time 2 http://localhost:3000/api/health -o /dev/null 2>/dev/null; then
                echo -e "${C_GREEN}  ✓ AI Node restarted and responding on :3000${C_NC}"
                break
            fi
            sleep 1
        done
        if ! curl -fsS --max-time 2 http://localhost:3000/api/health -o /dev/null 2>/dev/null; then
            echo -e "${C_YELLOW}  AI Node didn't respond within 60s; check logs at $AI_NODE_DIR/logs/${C_NC}"
        fi
    else
        echo -e "${C_YELLOW}  stop.sh/start.sh not found at $AI_NODE_DIR; please restart manually.${C_NC}"
    fi
else
    echo
    echo -e "${C_BLUE}Skipping AI Node restart (--no-restart). Restart manually to apply:${C_NC}"
    echo "  $AI_NODE_DIR/stop.sh && $AI_NODE_DIR/start.sh"
fi

echo
echo -e "${C_GREEN}${C_BOLD}Done.${C_NC}"
echo "Tip: run the doctor to confirm everything is healthy:"
echo "  $INSTALL_DIR/arbiter-doctor.sh --quiet"
