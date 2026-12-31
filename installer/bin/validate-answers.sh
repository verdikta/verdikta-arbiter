#!/bin/bash
#
# Validate the VA_* answers of an unattended run BEFORE anything is installed.
#
#   validate-answers.sh install   # answers for install.sh --answers/--unattended
#   validate-answers.sh upgrade   # answers for upgrade-arbiter.sh
#
# Reads the answers from the environment (install.sh / upgrade-arbiter.sh
# export the answers file before calling this). Prints every problem it finds
# and exits 65 if there is at least one; exits 0 when the answers are usable.
# Secrets are never echoed — only their presence and shape are reported.
#
# The full key reference lives in installer/config/unattended.env.example.

MODE="${1:-install}"
PROBLEMS=0

problem() {
    echo "  ✗ $1" >&2
    PROBLEMS=$((PROBLEMS + 1))
}

# justifier_answer KEY VALUE: a choice of this release's menu or Provider:model, and not a model
# its provider retired (installer/util/justifier-models.json, beside this script's directory in
# a checkout and in an install). Until 2026-12-29 the install took the numbers 1 to 10 and
# nothing else, and 1 was a retired model. Without the list or python3 only the shape is checked.
# A retired model's message says exactly what to change: an answers file written for an earlier
# release can name one, and the run ends here (exit 65) before anything is stopped or installed.
# A choice number is a position in THIS release's list, which is not the list of the release the
# file was written for: what a number stands for now is said, on every run.
justifier_answer() {
    local key="$1" value="$2" otherwise="${3:-}" tool picked name use
    [ -n "$otherwise" ] || otherwise="leave $key out for the default of this release"
    tool="$(cd "$(dirname "${BASH_SOURCE[0]}")/../util" 2>/dev/null && pwd)/justifier-models.py"
    if [ -f "$tool" ] && command -v python3 >/dev/null 2>&1; then
        if picked="$(python3 "$tool" resolve "$value" 2>&1)"; then
            name="$(printf '%s' "$picked" | cut -f1,2 | tr '\t' ':')"
            case "$picked" in
                *$'\t'retired)
                    use="$(python3 "$tool" retired "$name" 2>/dev/null | cut -f2)"
                    problem "$key='$value' names a model its provider has retired ($name): the justifier would be refused on every request. Set $key=\"${use:-a model of installer/util/justifier-models.json}\"${use:+ (what this release offers in its place)}, or $otherwise" ;;
                *)
                    if [[ "$value" =~ ^[0-9]+$ ]]; then
                        echo "Note: $key=$value is $name in this release. A number is a position in this release's list (installer/util/justifier-models.json), and the list changes between releases: write $key=\"$name\" to keep that model whatever the release." >&2
                    fi ;;
            esac
        else
            problem "$key: $picked"
        fi
    elif ! [[ "$value" =~ ^[0-9]+$ ]] && ! [[ "$value" =~ ^[A-Za-z][A-Za-z\ -]*:[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]]; then
        problem "$key must be a menu number or Provider:model"
    fi
}

is_yes_no() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        y|yes|true|1|n|no|false|0|"") return 0 ;;
        *) return 1 ;;
    esac
}

is_yes() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        y|yes|true|1) return 0 ;;
        *) return 1 ;;
    esac
}

check_yes_no_keys() {
    local key
    for key in "$@"; do
        local val
        val="$(eval "printf '%s' \"\${${key}:-}\"")"
        if ! is_yes_no "$val"; then
            problem "$key='$val' must be y or n"
        fi
    done
}

echo "Validating unattended answers ($MODE)..." >&2

# ---- keys common to install and upgrade -----------------------------------
check_yes_no_keys VA_CONTINUE_ON_RPC_FAILURE VA_PULL_OLLAMA_MODELS VA_INSTALL_CRON \
    VA_INSTALL_LOG_ROTATION_CRON VA_STATUS_PAGE_REPORTING VA_FUND_KEYS \
    VA_START_SERVICES VA_RESTART_SERVICES VA_INSTALL_BOOT_SERVICE

if [ -n "${VA_FUND_AMOUNT:-}" ]; then
    if ! [[ "$VA_FUND_AMOUNT" =~ ^[0-9]+\.?[0-9]*$ ]] || ! awk "BEGIN{exit !($VA_FUND_AMOUNT > 0)}"; then
        problem "VA_FUND_AMOUNT='$VA_FUND_AMOUNT' must be a positive number (ETH per key)"
    fi
fi

if [ -n "${VA_ORACLE_FEE_ETH:-}" ]; then
    if ! [[ "$VA_ORACLE_FEE_ETH" =~ ^[0-9]+\.?[0-9]*$ ]] || ! awk "BEGIN{exit !($VA_ORACLE_FEE_ETH > 0 && $VA_ORACLE_FEE_ETH <= 0.0004)}"; then
        problem "VA_ORACLE_FEE_ETH='$VA_ORACLE_FEE_ETH' must be a positive ETH amount no greater than the dispatcher ceiling 0.0004 (default 0.00002)"
    fi
fi

if [ -n "${VA_RPC_HTTP_URLS:-}" ] || [ -n "${VA_RPC_WS_URLS:-}" ]; then
    [ -z "${VA_RPC_HTTP_URLS:-}" ] && problem "VA_RPC_WS_URLS is set but VA_RPC_HTTP_URLS is empty (both are needed)"
    [ -z "${VA_RPC_WS_URLS:-}" ] && problem "VA_RPC_HTTP_URLS is set but VA_RPC_WS_URLS is empty (both are needed)"
    if [ -n "${VA_RPC_HTTP_URLS:-}" ] && [ -n "${VA_RPC_WS_URLS:-}" ]; then
        http_n=$(printf '%s' "$VA_RPC_HTTP_URLS" | tr -d ' ' | sed 's/;*$//' | awk -F';' '{print NF}')
        ws_n=$(printf '%s' "$VA_RPC_WS_URLS" | tr -d ' ' | sed 's/;*$//' | awk -F';' '{print NF}')
        [ "$http_n" != "$ws_n" ] && problem "VA_RPC_HTTP_URLS has $http_n endpoint(s) but VA_RPC_WS_URLS has $ws_n; the lists must pair up"
        case "$VA_RPC_HTTP_URLS" in http://*|https://*) ;; *) problem "VA_RPC_HTTP_URLS must start with http:// or https://" ;; esac
        case "$VA_RPC_WS_URLS" in ws://*|wss://*) ;; *) problem "VA_RPC_WS_URLS must start with ws:// or wss://" ;; esac
    fi
fi

if [ -n "${VA_STATUS_PAGE_WEBHOOK:-}" ]; then
    case "$VA_STATUS_PAGE_WEBHOOK" in http://*|https://*) ;; *) problem "VA_STATUS_PAGE_WEBHOOK must be an http(s) URL" ;; esac
fi

if [ "$MODE" = "install" ]; then
    # ---- install-only keys --------------------------------------------------
    check_yes_no_keys VA_INSTALL_NODE VA_INSTALL_DOCKER VA_USE_NONEMPTY_DIR \
        VA_ROUTE_ALL_VIA_OPENROUTER VA_DOCKER_BACKUP_EXISTING_DB \
        VA_DOCKER_CONTINUE_WITHOUT_BACKUP VA_DOCKER_REMOVE_EXISTING VA_REGISTER_ORACLE \
        VA_INSTALL_FIREWALL

    case "${VA_EXISTING_INSTALL_ACTION:-}" in
        ""|overwrite|cancel) ;;
        *) problem "VA_EXISTING_INSTALL_ACTION='$VA_EXISTING_INSTALL_ACTION' must be overwrite or cancel" ;;
    esac

    case "${VA_NETWORK:-}" in
        ""|base_sepolia|sepolia|testnet|1|base_mainnet|mainnet|2) ;;
        *) problem "VA_NETWORK='$VA_NETWORK' must be base_sepolia or base_mainnet" ;;
    esac

    if [ -z "${VA_PRIVATE_KEY:-}" ]; then
        problem "VA_PRIVATE_KEY is required (deployment wallet private key, 64 hex chars, no 0x)"
    else
        pk="${VA_PRIVATE_KEY#0x}"
        if ! [[ "$pk" =~ ^[a-fA-F0-9]{64}$ ]]; then
            problem "VA_PRIVATE_KEY has the wrong shape (expected 64 hex characters, with or without 0x)"
        fi
    fi

    if [ -z "${VA_RPC_HTTP_URLS:-}" ] && [ -z "${VA_INFURA_API_KEY:-}" ]; then
        problem "RPC endpoints are required: set VA_RPC_HTTP_URLS + VA_RPC_WS_URLS, or VA_INFURA_API_KEY"
    fi

    if [ -n "${VA_ARBITER_COUNT:-}" ] && ! [[ "$VA_ARBITER_COUNT" =~ ^([1-9]|10)$ ]]; then
        problem "VA_ARBITER_COUNT='$VA_ARBITER_COUNT' must be 1-10"
    fi

    if [ -n "${VA_JUSTIFICATION_MODEL:-}" ]; then
        justifier_answer VA_JUSTIFICATION_MODEL "$VA_JUSTIFICATION_MODEL"
    fi

    case "${VA_LOG_LEVEL:-}" in
        ""|1|2|3|4|error|warn|warning|info|debug) ;;
        *) problem "VA_LOG_LEVEL='$VA_LOG_LEVEL' must be error, warn, info or debug" ;;
    esac

    if [ -n "${VA_CHAINLINK_EMAIL:-}" ] && ! [[ "$VA_CHAINLINK_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
        problem "VA_CHAINLINK_EMAIL='$VA_CHAINLINK_EMAIL' is not an email address"
    fi

    if is_yes "${VA_REGISTER_ORACLE:-}"; then
        if [ -z "${VA_AGGREGATOR_ADDRESS:-}" ]; then
            problem "VA_REGISTER_ORACLE=y needs VA_AGGREGATOR_ADDRESS (the dispatcher/aggregator contract, 0x...)"
        elif ! [[ "$VA_AGGREGATOR_ADDRESS" =~ ^0x[a-fA-F0-9]{40}$ ]]; then
            problem "VA_AGGREGATOR_ADDRESS='$VA_AGGREGATOR_ADDRESS' is not a 0x-prefixed 40-hex address"
        fi
        if [ -n "${VA_CLASS_IDS:-}" ] && ! [[ "$(printf '%s' "$VA_CLASS_IDS" | tr ',' ' ')" =~ ^[[:space:]]*[0-9]+([[:space:],]+[0-9]+)*[[:space:]]*$ ]]; then
            problem "VA_CLASS_IDS='$VA_CLASS_IDS' must be numbers separated by spaces or commas (e.g. 128 or 128,129)"
        fi
    fi
else
    # ---- upgrade-only keys --------------------------------------------------
    check_yes_no_keys VA_UPGRADE_REVIEW_API_KEYS VA_UPGRADE_UPDATE_JUSTIFIER \
        VA_UPGRADE_UPDATE_RPC VA_UPGRADE_PROCEED VA_UPGRADE_BACKUP VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS \
        VA_UPGRADE_REGENERATE_JOBS VA_UPGRADE_SWITCH_COMMON_LATEST \
        VA_UPGRADE_INTEGRATE_MODELS VA_UPGRADE_RECONFIGURE_JOBS \
        VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG VA_UPGRADE_CHAINLINK_FINALITY \
        VA_UPGRADE_DOCKER_LOG_ROTATION \
        VA_UPGRADE_HARDEN_PORTS VA_UPGRADE_BIND_CHAINLINK_LOCAL VA_UPGRADE_JOB_TIMEOUTS \
        VA_UPGRADE_CODE_REVIEW_SANDBOX
    if [ -n "${VA_UPGRADE_BACKUP_KEEP:-}" ] && ! [[ "$VA_UPGRADE_BACKUP_KEEP" =~ ^[0-9]{1,3}$ ]]; then
        problem "VA_UPGRADE_BACKUP_KEEP='$VA_UPGRADE_BACKUP_KEEP' must be a whole number (install backups to keep; 0 keeps them all, default 3)"
    fi
    if is_yes "${VA_UPGRADE_REVIEW_API_KEYS:-}"; then
        problem "VA_UPGRADE_REVIEW_API_KEYS=y walks an interactive key-by-key review; leave it n and rotate keys with update-pinata-key.sh / installer/.api_keys instead"
    fi
    if is_yes "${VA_UPGRADE_UPDATE_JUSTIFIER:-}" && [ -z "${VA_JUSTIFIER_MODEL:-}" ]; then
        problem "VA_UPGRADE_UPDATE_JUSTIFIER=y needs VA_JUSTIFIER_MODEL (Provider:model)"
    fi
    if is_yes "${VA_UPGRADE_UPDATE_JUSTIFIER:-}" && [ -n "${VA_JUSTIFIER_MODEL:-}" ]; then
        case "$VA_JUSTIFIER_MODEL" in
            *:*) justifier_answer VA_JUSTIFIER_MODEL "$VA_JUSTIFIER_MODEL" "set VA_UPGRADE_UPDATE_JUSTIFIER=n to upgrade with the model the node has" ;;
            *)   problem "VA_JUSTIFIER_MODEL must be Provider:model" ;;
        esac
    fi
    if is_yes "${VA_UPGRADE_UPDATE_RPC:-}" && [ -z "${VA_RPC_HTTP_URLS:-}" ] && [ -z "${VA_INFURA_API_KEY:-}" ]; then
        problem "VA_UPGRADE_UPDATE_RPC=y needs VA_RPC_HTTP_URLS + VA_RPC_WS_URLS, or VA_INFURA_API_KEY"
    fi
fi

# ---- the code-review sandbox (install and upgrade) ----------------------------
check_yes_no_keys VA_INSTALL_CODE_REVIEW_SANDBOX
if [ -n "${VA_CODE_REVIEW_DISK_GB:-}" ] && { ! [[ "$VA_CODE_REVIEW_DISK_GB" =~ ^[0-9]{1,5}$ ]] || [ "$VA_CODE_REVIEW_DISK_GB" -lt 12 ]; }; then
    problem "VA_CODE_REVIEW_DISK_GB='$VA_CODE_REVIEW_DISK_GB' must be a whole number of GB, at least 12"
fi
if [ -n "${VA_CODE_RUNNER_SLOTS:-}" ] && { ! [[ "$VA_CODE_RUNNER_SLOTS" =~ ^[0-9]{1,2}$ ]] || [ "$VA_CODE_RUNNER_SLOTS" -lt 1 ] || [ "$VA_CODE_RUNNER_SLOTS" -gt 16 ]; }; then
    problem "VA_CODE_RUNNER_SLOTS='$VA_CODE_RUNNER_SLOTS' must be a whole number from 1 to 16"
fi

if [ "$PROBLEMS" -gt 0 ]; then
    echo "$PROBLEMS problem(s) found in the unattended answers." >&2
    exit 65
fi
echo "Unattended answers look valid." >&2
exit 0
