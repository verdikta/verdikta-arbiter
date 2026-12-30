#!/bin/bash

# Verdikta Arbiter - Update RPC Endpoints Utility
# Standalone utility to change Chainlink node RPC endpoints,
# regenerate config.toml, and optionally restart the node.

set -e

# Script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

# ── Shared prompt helpers (installer/lib/prompts.sh) ─────────────────────────
# Interactive by default; --answers FILE / --unattended answer prompts from
# VA_* variables. Falls back to plain interactive prompts on installs that
# predate the library.
_load_prompts_lib() {
    local base="$1" cand
    for cand in "$base/installer/lib/prompts.sh" "$base/../lib/prompts.sh" "$base/lib/prompts.sh"; do
        if [ -f "$cand" ]; then
            # shellcheck disable=SC1090
            source "$cand"
            return 0
        fi
    done
    return 1
}
ANSWERS_FILE=""
UNATTENDED_REQUESTED=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --answers|-a) shift; [ -z "${1:-}" ] && { echo "--answers requires a file argument"; exit 1; }; ANSWERS_FILE="$1"; shift ;;
        --unattended) UNATTENDED_REQUESTED=true; shift ;;
        --help|-h)
            echo "Usage: $0 [--answers FILE | --unattended]"
            echo "  --answers FILE   answer every prompt from FILE (VA_* KEY=value lines)"
            echo "  --unattended     answer every prompt from VA_* environment variables"
            exit 0 ;;
        *) echo "Unknown option: $1 (see --help)"; exit 1 ;;
    esac
done
if ! _load_prompts_lib "$SCRIPT_DIR"; then
    if [ -n "$ANSWERS_FILE" ] || [ "$UNATTENDED_REQUESTED" = "true" ] || [ "${VERDIKTA_UNATTENDED:-0}" = "1" ]; then
        echo "Error: unattended mode needs installer/lib/prompts.sh (upgrade this installation first)."
        exit 1
    fi
    unattended_mode() { return 1; }
    ask_yes_no() {
        local prompt="$1" default="${2:-}" response hint="(y/n)"
        [ "$default" = "y" ] && hint="(Y/n)"; [ "$default" = "n" ] && hint="(y/N)"
        while true; do
            read -p "$prompt $hint: " response || exit 1
            [ -z "$response" ] && response="$default"
            case "$response" in [Yy]*) return 0;; [Nn]*) return 1;; *) echo "Please answer yes (y) or no (n).";; esac
        done
    }
    prompt_value() { local v; read -p "$1" v || exit 1; eval "$2=\"\$v\""; }
    prompt_secret() { local v; read -sp "$1" v || exit 1; echo; eval "$2=\"\$v\""; }
fi
# An address is written whole at a terminal and by its host in an unattended run, whose output
# is a log (log_url, installer/lib/prompts.sh). A prompt library older than that has no
# unattended mode worth the name: there the addresses stay as they are.
if ! declare -F log_url >/dev/null 2>&1; then
    log_url() { printf '%s' "$1"; }
fi
if [ -n "$ANSWERS_FILE" ]; then
    load_answers_file "$ANSWERS_FILE"
elif [ "$UNATTENDED_REQUESTED" = "true" ]; then
    export VERDIKTA_UNATTENDED=1
    VERDIKTA_UNATTENDED=1
fi

# Color definitions
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

# ── Locate installer .env ────────────────────────────────────────────────────

# Each candidate is the installer/.env of the tree this script runs from (the
# same three places as the template search below). Never search one level
# above the install root: from $HOME/verdikta-arbiter-node that is
# $HOME/installer/.env (or $HOME/.env), and this script WRITES what it finds —
# a stray file there took every update while the installation's own .env (the
# one upgrade-arbiter.sh and the registration scripts read) kept the old
# endpoints (#40). A symlink is resolved first: save_env_var replaces the file
# it is given, which would swap the link for a detached copy and leave the
# link's target stale.
ENV_FILE=""
ENV_SEARCH_LOCATIONS=(
    "$SCRIPT_DIR/installer/.env"           # install root
)
if [ "$(basename "$SCRIPT_DIR")" = "util" ]; then
    ENV_SEARCH_LOCATIONS+=("$SCRIPT_DIR/../.env")   # installer/util/ (repo or installed copy) -> installer/.env
fi
for _env_path in "${ENV_SEARCH_LOCATIONS[@]}"; do
    if [ -f "$_env_path" ]; then
        ENV_FILE="$(readlink -f "$_env_path" 2>/dev/null || true)"
        [ -n "$ENV_FILE" ] || ENV_FILE="$(cd "$(dirname "$_env_path")" && pwd)/$(basename "$_env_path")"
        break
    fi
done

if [ -z "$ENV_FILE" ]; then
    echo -e "${RED}Error: installer .env not found in any of these locations:${NC}"
    for _env_path in "${ENV_SEARCH_LOCATIONS[@]}"; do
        echo -e "${RED}  - $_env_path${NC}"
    done
    exit 1
fi

source "$ENV_FILE"

# ── Locate config template ───────────────────────────────────────────────────

# The script runs from three places: the repo (installer/util/), the install
# root (where install.sh copies it), and the install root's installer/util/
# copy. Each candidate below is the chainlink-node/ directory of THAT tree.
# Never search one level above the install root: from $HOME/verdikta-arbiter-node
# that is $HOME (or /), where a stale or foreign template can live — a
# regenerated config with unfilled <WS_URL>/<HTTP_URL> placeholders took a
# node down that way. A candidate also has to carry the placeholder this
# script fills in, or it is the wrong file whatever its name.
TEMPLATE_FILE=""
TEMPLATE_SEARCH_LOCATIONS=(
    "$SCRIPT_DIR/chainlink-node/config_template.toml"          # install root
    "$SCRIPT_DIR/../../chainlink-node/config_template.toml"    # installer/util/ (repo or installed copy) -> root
)
for _tpl_path in "${TEMPLATE_SEARCH_LOCATIONS[@]}"; do
    if [ -f "$_tpl_path" ] && grep -q '<EVM_NODES_BLOCK>' "$_tpl_path"; then
        TEMPLATE_FILE="$(cd "$(dirname "$_tpl_path")" && pwd)/$(basename "$_tpl_path")"
        break
    fi
done

if [ -z "$TEMPLATE_FILE" ]; then
    echo -e "${RED}Error: config_template.toml not found. Cannot regenerate Chainlink config.${NC}"
    exit 1
fi

# ── Resolve network settings ─────────────────────────────────────────────────

NETWORK_TYPE="${NETWORK_TYPE:-testnet}"
DEPLOYMENT_NETWORK="${DEPLOYMENT_NETWORK:-base_sepolia}"

if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
    CHAIN_ID="8453"
    NETWORK_NAME_CONFIG="Base-Mainnet"
    NETWORK_LABEL="Base Mainnet"
    TIP_CAP_DEFAULT="1 gwei"
    FEE_CAP_DEFAULT="10 gwei"
    CURRENT_HTTP_URLS="${BASE_MAINNET_RPC_HTTP_URLS:-}"
    CURRENT_WS_URLS="${BASE_MAINNET_RPC_WS_URLS:-}"
else
    CHAIN_ID="84532"
    NETWORK_NAME_CONFIG="Base-Sepolia"
    NETWORK_LABEL="Base Sepolia"
    TIP_CAP_DEFAULT="2 gwei"
    FEE_CAP_DEFAULT="30 gwei"
    CURRENT_HTTP_URLS="${BASE_SEPOLIA_RPC_HTTP_URLS:-}"
    CURRENT_WS_URLS="${BASE_SEPOLIA_RPC_WS_URLS:-}"
fi

CHAINLINK_DIR="$HOME/.chainlink-${NETWORK_TYPE}"

# ── Helper functions ──────────────────────────────────────────────────────────

# ask_yes_no / prompt_value come from installer/lib/prompts.sh (see loader above)

normalize_rpc_list() {
    local raw="$1"
    raw="$(echo "$raw" | tr -d ' ' | sed 's/;*$//')"
    echo "$raw"
}

save_env_var() {
    local var_name="$1"
    local var_val="$2"
    local env_file="$3"

    if [ -z "$var_val" ]; then
        return
    fi

    if [ -f "$env_file" ]; then
        grep -v "^$var_name=" "$env_file" > "${env_file}.tmp" 2>/dev/null || true
        mv "${env_file}.tmp" "$env_file"
    fi
    echo "$var_name=\"$var_val\"" >> "$env_file"
}

extract_infura_key_from_urls() {
    local urls="$1"
    local key=""
    IFS=';' read -r -a url_array <<< "$urls"
    for url in "${url_array[@]}"; do
        if echo "$url" | grep -q "infura.io/v3/"; then
            key="$(echo "$url" | sed 's|.*infura.io/v3/||' | sed 's|[/?].*||')"
            if [ -n "$key" ]; then echo "$key"; return 0; fi
        fi
        if echo "$url" | grep -q "infura.io/ws/v3/"; then
            key="$(echo "$url" | sed 's|.*infura.io/ws/v3/||' | sed 's|[/?].*||')"
            if [ -n "$key" ]; then echo "$key"; return 0; fi
        fi
    done
    echo ""
}

check_rpc_url() {
    local url="$1"
    local type="$2"
    python3 - "$url" "$type" << 'PY'
import json, sys
from urllib.parse import urlparse

url = sys.argv[1]
kind = sys.argv[2]
timeout_seconds = 7

if kind == "http":
    try:
        import urllib.request
        payload = json.dumps({"jsonrpc":"2.0","id":1,"method":"eth_chainId","params":[]}).encode("utf-8")
        headers = {"Content-Type":"application/json", "User-Agent":"verdikta-arbiter/1.0"}
        req = urllib.request.Request(url, data=payload, headers=headers)
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            if resp.status < 200 or resp.status >= 300:
                sys.exit(1)
            body = resp.read().decode("utf-8", errors="ignore")
            if '"result"' not in body:
                sys.exit(1)
        sys.exit(0)
    except Exception:
        sys.exit(1)

if kind == "ws":
    try:
        import socket
        parsed = urlparse(url)
        host = parsed.hostname
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        if not host:
            sys.exit(1)
        sock = socket.create_connection((host, port), timeout=timeout_seconds)
        sock.close()
        sys.exit(0)
    except Exception:
        sys.exit(1)

sys.exit(1)
PY
}

check_chainlink_health() {
    local timeout=${1:-30}
    local count=0
    while [ $count -lt $timeout ]; do
        if curl -s -f http://localhost:6688/health >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
        count=$((count + 2))
    done
    return 1
}

# ── Display header ────────────────────────────────────────────────────────────

echo ""
echo -e "${BLUE}============================================================${NC}"
echo -e "${BLUE}  Verdikta Arbiter - Update RPC Endpoints${NC}"
echo -e "${BLUE}============================================================${NC}"
echo ""
echo -e "${BLUE}Network:     ${NC}$NETWORK_LABEL ($DEPLOYMENT_NETWORK)"
echo -e "${BLUE}Config dir:  ${NC}$CHAINLINK_DIR"
echo -e "${BLUE}Environment: ${NC}$ENV_FILE"
echo ""

# ── Show current endpoints ────────────────────────────────────────────────────

echo -e "${BLUE}Current RPC Endpoints:${NC}"
if [ -n "$CURRENT_HTTP_URLS" ]; then
    IFS=';' read -r -a _display_http <<< "$CURRENT_HTTP_URLS"
    for i in "${!_display_http[@]}"; do
        echo -e "  HTTP $((i+1)): $(log_url "${_display_http[$i]}")"
    done
else
    echo -e "  HTTP: ${YELLOW}(none configured)${NC}"
fi
if [ -n "$CURRENT_WS_URLS" ]; then
    IFS=';' read -r -a _display_ws <<< "$CURRENT_WS_URLS"
    for i in "${!_display_ws[@]}"; do
        echo -e "  WS   $((i+1)): $(log_url "${_display_ws[$i]}")"
    done
else
    echo -e "  WS:   ${YELLOW}(none configured)${NC}"
fi
echo ""

# ── Prompt for new endpoints ──────────────────────────────────────────────────

echo -e "${BLUE}Choose how to configure your new RPC endpoints:${NC}"
echo -e "  1) Enter an Infura API Key (endpoints will be generated automatically)"
echo -e "  2) Enter custom RPC URLs (Alchemy, QuickNode, your own Infura URLs, etc.)"
echo ""

NEW_HTTP_URLS=""
NEW_WS_URLS=""
NEW_INFURA_KEY=""

while true; do
    UNATTENDED_RPC_CHOICE=2
    if [ -z "${VA_RPC_HTTP_URLS:-}" ] && [ -n "${VA_INFURA_API_KEY:-}" ]; then UNATTENDED_RPC_CHOICE=1; fi
    prompt_value "Select option (1 or 2) [2]: " rpc_method_choice "" "$UNATTENDED_RPC_CHOICE"
    rpc_method_choice="${rpc_method_choice:-2}"

    case "$rpc_method_choice" in
        1)
            echo ""
            echo -e "${BLUE}Infura will provide HTTP and WebSocket RPC endpoints for $NETWORK_LABEL.${NC}"
            echo -e "${YELLOW}Get your key at: https://app.infura.io${NC}"

            local_default_key="${INFURA_API_KEY:-}"
            if [ -n "$local_default_key" ]; then
                prompt_secret "Enter your Infura API Key [existing key]: " input_key VA_INFURA_API_KEY
                input_key="${input_key:-$local_default_key}"
            else
                prompt_secret "Enter your Infura API Key: " input_key VA_INFURA_API_KEY
            fi

            if [ -z "$input_key" ]; then
                echo -e "${RED}Error: Infura API Key is required.${NC}"
                continue
            fi

            NEW_INFURA_KEY="$input_key"
            if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
                NEW_HTTP_URLS="https://base-mainnet.infura.io/v3/$input_key"
                NEW_WS_URLS="wss://base-mainnet.infura.io/ws/v3/$input_key"
            else
                NEW_HTTP_URLS="https://base-sepolia.infura.io/v3/$input_key"
                NEW_WS_URLS="wss://base-sepolia.infura.io/ws/v3/$input_key"
            fi
            echo -e "${GREEN}Generated $NETWORK_LABEL RPC endpoints from Infura key.${NC}"
            break
            ;;
        2)
            echo ""
            echo -e "${YELLOW}Provide semicolon-separated HTTP and WS URLs (no spaces).${NC}"
            echo -e "${YELLOW}Example: https://base-sepolia.g.alchemy.com/v2/KEY;https://other-rpc.example.com${NC}"
            echo ""
            echo -e "${BLUE}${NETWORK_LABEL} RPC endpoints:${NC}"

            prompt_value "Enter HTTP RPC URLs (semicolon-separated) [$CURRENT_HTTP_URLS]: " http_input VA_RPC_HTTP_URLS
            prompt_value "Enter WS RPC URLs (semicolon-separated) [$CURRENT_WS_URLS]: " ws_input VA_RPC_WS_URLS

            http_input="${http_input:-$CURRENT_HTTP_URLS}"
            ws_input="${ws_input:-$CURRENT_WS_URLS}"
            http_input="$(normalize_rpc_list "$http_input")"
            ws_input="$(normalize_rpc_list "$ws_input")"

            if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
                echo -e "${RED}Error: Both HTTP and WS URL lists are required.${NC}"
                prompt_value "Enter HTTP RPC URLs (semicolon-separated): " http_input VA_RPC_HTTP_URLS
                prompt_value "Enter WS RPC URLs (semicolon-separated): " ws_input VA_RPC_WS_URLS
                http_input="$(normalize_rpc_list "$http_input")"
                ws_input="$(normalize_rpc_list "$ws_input")"
                if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
                    echo -e "${RED}Error: Both HTTP and WS URL lists are required. Aborting.${NC}"
                    exit 1
                fi
            fi

            IFS=';' read -r -a _h_arr <<< "$http_input"
            IFS=';' read -r -a _w_arr <<< "$ws_input"
            if [ "${#_h_arr[@]}" -ne "${#_w_arr[@]}" ]; then
                echo -e "${RED}Error: HTTP URL count (${#_h_arr[@]}) does not match WS URL count (${#_w_arr[@]}).${NC}"
                echo -e "${RED}Each HTTP endpoint needs a corresponding WS endpoint. Aborting.${NC}"
                exit 1
            fi

            NEW_HTTP_URLS="$http_input"
            NEW_WS_URLS="$ws_input"

            extracted_key="$(extract_infura_key_from_urls "$http_input")"
            if [ -z "$extracted_key" ]; then
                extracted_key="$(extract_infura_key_from_urls "$ws_input")"
            fi
            if [ -n "$extracted_key" ]; then
                NEW_INFURA_KEY="$extracted_key"
                echo -e "${GREEN}Detected Infura API key from your URLs.${NC}"
            fi
            break
            ;;
        *)
            echo -e "${RED}Invalid choice. Please enter 1 or 2.${NC}"
            ;;
    esac
done

# ── Show what will change ─────────────────────────────────────────────────────

echo ""
echo -e "${BLUE}New RPC Endpoints:${NC}"
IFS=';' read -r -a _new_http <<< "$NEW_HTTP_URLS"
for i in "${!_new_http[@]}"; do
    echo -e "  HTTP $((i+1)): ${GREEN}${_new_http[$i]}${NC}"
done
IFS=';' read -r -a _new_ws <<< "$NEW_WS_URLS"
for i in "${!_new_ws[@]}"; do
    echo -e "  WS   $((i+1)): ${GREEN}${_new_ws[$i]}${NC}"
done
echo ""

# ── RPC connectivity check ───────────────────────────────────────────────────

echo -e "${BLUE}Checking RPC endpoint connectivity...${NC}"
FAILED_CHECKS=""

IFS=';' read -r -a HTTP_URL_ARRAY <<< "$NEW_HTTP_URLS"
IFS=';' read -r -a WS_URL_ARRAY <<< "$NEW_WS_URLS"

for url in "${HTTP_URL_ARRAY[@]}"; do
    if check_rpc_url "$url" "http"; then
        echo -e "  ${GREEN}✓${NC} HTTP: $(log_url "$url")"
    else
        echo -e "  ${RED}✗${NC} HTTP: $(log_url "$url")"
        FAILED_CHECKS="${FAILED_CHECKS}\n  HTTP: $(log_url "$url")"
    fi
done
for url in "${WS_URL_ARRAY[@]}"; do
    if check_rpc_url "$url" "ws"; then
        echo -e "  ${GREEN}✓${NC} WS:   $(log_url "$url")"
    else
        echo -e "  ${RED}✗${NC} WS:   $(log_url "$url")"
        FAILED_CHECKS="${FAILED_CHECKS}\n  WS:   $(log_url "$url")"
    fi
done

if [ -n "$FAILED_CHECKS" ]; then
    echo ""
    echo -e "${RED}Some RPC endpoints failed connectivity checks:${NC}${FAILED_CHECKS}"
    if ! ask_yes_no "Continue anyway?" "n" VA_CONTINUE_ON_RPC_FAILURE; then
        echo -e "${YELLOW}Aborted. No changes were made.${NC}"
        exit 0
    fi
else
    echo -e "${GREEN}All endpoints passed connectivity checks.${NC}"
fi
echo ""

# ── Confirm before applying ──────────────────────────────────────────────────

if ! ask_yes_no "Apply these new RPC endpoints?" "y" "" y; then
    echo -e "${YELLOW}Aborted. No changes were made.${NC}"
    exit 0
fi

# ── Update .env file(s) ──────────────────────────────────────────────────────

echo ""
echo -e "${BLUE}Updating environment configuration...${NC}"

if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
    save_env_var "BASE_MAINNET_RPC_HTTP_URLS" "$NEW_HTTP_URLS" "$ENV_FILE"
    save_env_var "BASE_MAINNET_RPC_WS_URLS" "$NEW_WS_URLS" "$ENV_FILE"
    DEFAULT_RPC_URL="$(echo "$NEW_HTTP_URLS" | cut -d';' -f1)"
    save_env_var "BASE_MAINNET_RPC_URL" "$DEFAULT_RPC_URL" "$ENV_FILE"
else
    save_env_var "BASE_SEPOLIA_RPC_HTTP_URLS" "$NEW_HTTP_URLS" "$ENV_FILE"
    save_env_var "BASE_SEPOLIA_RPC_WS_URLS" "$NEW_WS_URLS" "$ENV_FILE"
    DEFAULT_RPC_URL="$(echo "$NEW_HTTP_URLS" | cut -d';' -f1)"
    save_env_var "BASE_SEPOLIA_RPC_URL" "$DEFAULT_RPC_URL" "$ENV_FILE"
fi

if [ -n "$NEW_INFURA_KEY" ]; then
    save_env_var "INFURA_API_KEY" "$NEW_INFURA_KEY" "$ENV_FILE"
fi

chmod 600 "$ENV_FILE"
echo -e "${GREEN}✓ Environment file updated: $ENV_FILE${NC}"

# Also update the repo-side .env (the checkout install.sh/upgrade-arbiter.sh
# read) when one exists and differs from ENV_FILE. Candidates are the repo's
# own installer/.env when running from the repo, and the conventional
# checkout next to the install root. A candidate must already exist, hold
# an installer env (DEPLOYMENT_NETWORK=), and live under $HOME — a relative
# walk from the install root used to reach /installer/.env at the
# filesystem root and write the RPC lists (and their keys) there.
REPO_ENV_FILE=""
REPO_ENV_CANDIDATES=(
    "$SCRIPT_DIR/../.env"                          # repo installer/util/ -> installer/.env
    "$HOME/verdikta-arbiter/installer/.env"        # conventional checkout beside the install root
    "$SCRIPT_DIR/../verdikta-arbiter/installer/.env"  # checkout as a sibling of the install root
)
for _repo_env in "${REPO_ENV_CANDIDATES[@]}"; do
    [ -f "$_repo_env" ] || continue
    _repo_env_abs="$(cd "$(dirname "$_repo_env")" && pwd)/$(basename "$_repo_env")"
    case "$_repo_env_abs" in "$HOME"/*) ;; *) continue ;; esac
    [ "$_repo_env_abs" != "$ENV_FILE" ] || continue
    grep -q '^DEPLOYMENT_NETWORK=' "$_repo_env_abs" || continue
    REPO_ENV_FILE="$_repo_env_abs"
    break
done

if [ -n "$REPO_ENV_FILE" ]; then
    if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
        save_env_var "BASE_MAINNET_RPC_HTTP_URLS" "$NEW_HTTP_URLS" "$REPO_ENV_FILE"
        save_env_var "BASE_MAINNET_RPC_WS_URLS" "$NEW_WS_URLS" "$REPO_ENV_FILE"
        save_env_var "BASE_MAINNET_RPC_URL" "$DEFAULT_RPC_URL" "$REPO_ENV_FILE"
    else
        save_env_var "BASE_SEPOLIA_RPC_HTTP_URLS" "$NEW_HTTP_URLS" "$REPO_ENV_FILE"
        save_env_var "BASE_SEPOLIA_RPC_WS_URLS" "$NEW_WS_URLS" "$REPO_ENV_FILE"
        save_env_var "BASE_SEPOLIA_RPC_URL" "$DEFAULT_RPC_URL" "$REPO_ENV_FILE"
    fi
    if [ -n "$NEW_INFURA_KEY" ]; then
        save_env_var "INFURA_API_KEY" "$NEW_INFURA_KEY" "$REPO_ENV_FILE"
    fi
    chmod 600 "$REPO_ENV_FILE"
    echo -e "${GREEN}✓ Repo environment file also updated: $REPO_ENV_FILE${NC}"
fi

# ── Regenerate config.toml ───────────────────────────────────────────────────

echo ""
echo -e "${BLUE}Regenerating Chainlink config.toml...${NC}"

CONFIG_FILE="$CHAINLINK_DIR/config.toml"

if [ ! -d "$CHAINLINK_DIR" ]; then
    echo -e "${YELLOW}Warning: Chainlink directory $CHAINLINK_DIR does not exist.${NC}"
    echo -e "${YELLOW}Environment files have been updated. Run setup-chainlink.sh to create the config.${NC}"
    exit 0
fi

# Build EVM nodes block
EVM_NODES_BLOCK=""
for i in "${!HTTP_URL_ARRAY[@]}"; do
    node_index=$((i + 1))
    http_url="${HTTP_URL_ARRAY[$i]}"
    ws_url="${WS_URL_ARRAY[$i]}"
    EVM_NODES_BLOCK="${EVM_NODES_BLOCK}[[EVM.Nodes]]
Name=\"${NETWORK_NAME_CONFIG}-${node_index}\"
WSURL=\"${ws_url}\"
HTTPURL=\"${http_url}\"

"
done

# Back up current config
if [ -f "$CONFIG_FILE" ]; then
    BACKUP_FILE="${CONFIG_FILE}.backup.$(date +%Y%m%d-%H%M%S)"
    cp "$CONFIG_FILE" "$BACKUP_FILE"
    echo -e "${BLUE}Current config backed up to: $BACKUP_FILE${NC}"
fi

# Generate new config from template
export CHAIN_ID TIP_CAP_DEFAULT FEE_CAP_DEFAULT NETWORK_NAME_CONFIG EVM_NODES_BLOCK TEMPLATE_FILE CONFIG_FILE
python3 - << 'PY'
import os

template_path = os.environ["TEMPLATE_FILE"]
output_path = os.environ["CONFIG_FILE"]

with open(template_path, "r", encoding="utf-8") as f:
    content = f.read()

replacements = {
    "<CHAIN_ID>": os.environ["CHAIN_ID"],
    "<TIP_CAP_DEFAULT>": os.environ["TIP_CAP_DEFAULT"],
    "<FEE_CAP_DEFAULT>": os.environ["FEE_CAP_DEFAULT"],
    "<NETWORK_NAME>": os.environ["NETWORK_NAME_CONFIG"],
    "<EVM_NODES_BLOCK>": os.environ["EVM_NODES_BLOCK"].rstrip() + "\n",
}

for key, value in replacements.items():
    content = content.replace(key, value)

with open(output_path, "w", encoding="utf-8") as f:
    f.write(content)
PY

# Validate BEFORE touching the node: an unfilled placeholder or a missing
# node entry means the template was wrong, and restarting chainlink on such
# a file takes the arbiter down (config validation fails at startup).
_cfg_problems=""
if grep -qE '<[A-Z_]+>' "$CONFIG_FILE"; then
    _cfg_problems="${_cfg_problems}\n  unfilled placeholder(s): $(grep -oE '<[A-Z_]+>' "$CONFIG_FILE" | sort -u | tr '\n' ' ')"
fi
_cfg_nodes=$(grep -c '^\[\[EVM.Nodes\]\]' "$CONFIG_FILE")
if [ "$_cfg_nodes" != "${#HTTP_URL_ARRAY[@]}" ]; then
    _cfg_problems="${_cfg_problems}\n  expected ${#HTTP_URL_ARRAY[@]} [[EVM.Nodes]] entries, found $_cfg_nodes"
fi
if grep -E '^(WSURL|HTTPURL)=' "$CONFIG_FILE" | grep -vqE '^WSURL="wss?://|^HTTPURL="https?://'; then
    _cfg_problems="${_cfg_problems}\n  a WSURL/HTTPURL line is not a ws(s)/http(s) URL"
fi
if [ -n "$_cfg_problems" ]; then
    echo -e "${RED}Generated config is invalid:${NC}${_cfg_problems}"
    if [ -n "${BACKUP_FILE:-}" ] && [ -f "$BACKUP_FILE" ]; then
        cp -p "$BACKUP_FILE" "$CONFIG_FILE"
        echo -e "${YELLOW}Restored the previous config from $BACKUP_FILE. The node was NOT restarted.${NC}"
    fi
    echo -e "${YELLOW}Template used: $TEMPLATE_FILE${NC}"
    exit 1
fi
# Keep the previous file's mode/owner: the chainlink container runs as an
# unprivileged user and must still be able to read the config.
if [ -n "${BACKUP_FILE:-}" ] && [ -f "$BACKUP_FILE" ]; then
    chmod --reference="$BACKUP_FILE" "$CONFIG_FILE" 2>/dev/null || true
    chown --reference="$BACKUP_FILE" "$CONFIG_FILE" 2>/dev/null || true
fi
echo -e "${GREEN}✓ Config regenerated: $CONFIG_FILE ($_cfg_nodes RPC node(s), validated)${NC}"

# ── Restart Chainlink node ───────────────────────────────────────────────────

echo ""

NODE_RUNNING=false
if docker ps 2>/dev/null | grep -q "chainlink"; then
    NODE_RUNNING=true
fi

if [ "$NODE_RUNNING" = true ]; then
    echo -e "${YELLOW}The Chainlink node must be restarted for the new endpoints to take effect.${NC}"
    if ask_yes_no "Restart the Chainlink node now?" "y" VA_RESTART_SERVICES; then
        echo -e "${BLUE}→ Stopping Chainlink container...${NC}"
        docker stop chainlink --time=30
        if [ $? -ne 0 ]; then
            echo -e "${YELLOW}⚠ Graceful shutdown failed, forcing stop...${NC}"
            docker kill chainlink 2>/dev/null || true
        fi
        echo -e "${GREEN}✓ Chainlink container stopped${NC}"

        # Ensure PostgreSQL is running before starting Chainlink
        if ! docker ps | grep -q "cl-postgres"; then
            echo -e "${BLUE}→ Starting PostgreSQL...${NC}"
            docker start cl-postgres 2>/dev/null || true
            for i in {1..15}; do
                if docker exec cl-postgres pg_isready -q 2>/dev/null; then
                    echo -e "${GREEN}✓ PostgreSQL is ready${NC}"
                    break
                fi
                if [ $i -eq 15 ]; then
                    echo -e "${RED}⚠ PostgreSQL may not be ready${NC}"
                fi
                sleep 2
            done
        fi

        echo -e "${BLUE}→ Starting Chainlink container...${NC}"
        docker start chainlink
        if [ $? -ne 0 ]; then
            echo -e "${RED}✗ Failed to start Chainlink container${NC}"
            echo -e "${RED}  Check container logs: docker logs chainlink${NC}"
            exit 1
        fi
        echo -e "${GREEN}✓ Chainlink container started${NC}"

        echo -e "${BLUE}→ Waiting for Chainlink API to become available...${NC}"
        if check_chainlink_health 60; then
            echo -e "${GREEN}✓ Chainlink API is responding${NC}"
        else
            echo -e "${YELLOW}⚠ Chainlink API not responding after 60 seconds${NC}"
            echo -e "${YELLOW}  The node may still be starting up. Check logs:${NC}"
            echo -e "${YELLOW}  docker logs -f chainlink${NC}"
        fi
    else
        echo -e "${YELLOW}Skipping restart. Remember to restart the Chainlink node for changes to take effect.${NC}"
        echo -e "${YELLOW}  Restart with: docker restart chainlink${NC}"
    fi
elif docker ps -a 2>/dev/null | grep -q "chainlink"; then
    echo -e "${BLUE}Chainlink node is currently stopped. New config will apply on next start.${NC}"
    if ask_yes_no "Start the Chainlink node now?" "n" VA_START_SERVICES; then
        if ! docker ps | grep -q "cl-postgres"; then
            echo -e "${BLUE}→ Starting PostgreSQL...${NC}"
            docker start cl-postgres 2>/dev/null || true
            for i in {1..15}; do
                if docker exec cl-postgres pg_isready -q 2>/dev/null; then
                    echo -e "${GREEN}✓ PostgreSQL is ready${NC}"
                    break
                fi
                sleep 2
            done
        fi

        echo -e "${BLUE}→ Starting Chainlink container...${NC}"
        docker start chainlink
        if [ $? -ne 0 ]; then
            echo -e "${RED}✗ Failed to start Chainlink container${NC}"
            exit 1
        fi

        echo -e "${BLUE}→ Waiting for Chainlink API...${NC}"
        if check_chainlink_health 60; then
            echo -e "${GREEN}✓ Chainlink API is responding${NC}"
        else
            echo -e "${YELLOW}⚠ Chainlink API not responding after 60 seconds${NC}"
            echo -e "${YELLOW}  docker logs -f chainlink${NC}"
        fi
    fi
else
    echo -e "${YELLOW}No Chainlink container found. Config has been updated for the next deployment.${NC}"
fi

# ── Summary ──────────────────────────────────────────────────────────────────

echo ""
echo -e "${BLUE}============================================================${NC}"
echo -e "${GREEN}  RPC Endpoint Update Complete${NC}"
echo -e "${BLUE}============================================================${NC}"
echo ""
echo -e "${BLUE}Updated files:${NC}"
echo -e "  Environment: $ENV_FILE"
[ -n "$REPO_ENV_FILE" ] && echo -e "  Repo env:    $REPO_ENV_FILE"
echo -e "  Config:      $CONFIG_FILE"
[ -n "$BACKUP_FILE" ] && echo -e "  Backup:      $BACKUP_FILE"
echo ""
echo -e "${BLUE}Active endpoints:${NC}"
for i in "${!HTTP_URL_ARRAY[@]}"; do
    echo -e "  Node $((i+1)): HTTP=$(log_url "${HTTP_URL_ARRAY[$i]}")"
    echo -e "          WS=$(log_url "${WS_URL_ARRAY[$i]}")"
done
echo ""
