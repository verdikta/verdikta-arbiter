#!/bin/bash
#
# Verdikta Arbiter Doctor
#
# Comprehensive health diagnostic for a Verdikta Arbiter node.
# Catches the failure modes that produced the April–May 2026 silent outage:
#   - Node EOA unfunded
#   - setAuthorizedSenders never called
#   - Stuck transactions in chainlink TXM
#   - commitStore durability (on disk, or an older RAM-only build)
#   - Identity / configuration drift between .contracts, job spec, chainlink DB
#
# Operating modes:
#   ./arbiter-doctor.sh               # default: read-only diagnostic, human output
#   ./arbiter-doctor.sh --json        # one JSON object per check on stdout
#   ./arbiter-doctor.sh --quiet       # only FAIL/WARN/CRIT lines
#   ./arbiter-doctor.sh --fix         # interactive remediation (y/N per command)
#   ./arbiter-doctor.sh --collect [F] # bundle logs/state into tarball F (default ./arbiter-diag.tgz)
#
# Exit codes: 0 healthy, 1 warnings only, 2 failures, 3 critical, 64 misuse.
#

set -o pipefail

############################################
# Colors
############################################
if [ -t 1 ]; then
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[1;33m'
    C_BLUE='\033[0;34m'
    C_CYAN='\033[0;36m'
    C_DIM='\033[2m'
    C_BOLD='\033[1m'
    C_NC='\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_DIM='' C_BOLD='' C_NC=''
fi

############################################
# Globals
############################################
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
CRIT_COUNT=0
INFO_COUNT=0

# Findings buffered as `severity\tid\tlabel\tdetail\thint` lines (TAB-separated)
FINDINGS_FILE=""
trap '[ -n "$FINDINGS_FILE" ] && rm -f "$FINDINGS_FILE"' EXIT

MODE="diag"        # diag | fix | collect
OUTPUT="human"     # human | json | quiet
COLLECT_OUT="./arbiter-diag.tgz"

# Discovered configuration (filled in by discover_config)
INSTALL_DIR=""
CONTRACTS_FILE=""
ENV_FILE=""
OPERATOR_ADDR=""
NODE_ADDRESS=""
KEY_1_ADDRESS=""
AGGREGATOR_ADDRESS=""
DEPLOYMENT_NETWORK=""
RPC_URL=""
RPC_URL_SHOWN=""    # RPC_URL through redact_log: the only form the doctor prints
CHAIN_ID=""
ASSUME_YES=0
NO_SPEND=0          # --no-spend: --fix skips repairs that move funds

############################################
# Argument parsing
############################################
usage() {
    cat <<EOF
Usage: $0 [--json|--quiet] [--fix [-y] [--no-spend]] [--collect [FILE]] [--install-dir DIR] [-h]

  --json              Emit one JSON object per check to stdout
  --quiet             Only emit FAIL/WARN/CRIT lines (good for cron)
  --fix               Interactive remediation: walk through each failure and
                      offer a y/N command to apply. No destructive action is
                      taken without confirmation.
  -y, --yes           With --fix, auto-confirm every prompt (no TTY required).
                      Use only when you are sure all proposed fixes are safe.
  --no-spend          With --fix, skip every repair that moves funds (funding
                      the node key) and say what to run instead. For automated
                      callers: funding stays a separate, explicit decision.
  --collect [FILE]    Bundle sanitized logs + state into a tarball (default
                      ./arbiter-diag.tgz) and exit. Implies --quiet for the
                      doctor pass that runs first.
  --install-dir DIR   Override autodetected install root.
  -h, --help          This help.

Exit codes: 0 healthy, 1 warnings, 2 failures, 3 critical, 64 misuse.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --json) OUTPUT="json"; shift ;;
        --quiet) OUTPUT="quiet"; shift ;;
        --fix) MODE="fix"; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        --no-spend) NO_SPEND=1; shift ;;
        --collect)
            MODE="collect"
            shift
            if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
                COLLECT_OUT="$1"; shift
            fi
            ;;
        --install-dir)
            shift
            [ -z "${1:-}" ] && { echo "--install-dir requires an argument" >&2; exit 64; }
            INSTALL_DIR="$1"; shift
            ;;
        -h|--help) usage; exit 0 ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 64
            ;;
    esac
done

############################################
# Emit / record findings
############################################
# emit SEVERITY ID MESSAGE [HINT]
#   SEVERITY ∈ PASS WARN FAIL CRIT INFO
#   MESSAGE  — human description (shown for all severities)
#   HINT     — optional remediation hint (shown for WARN/FAIL/CRIT only)
emit() {
    local sev="$1" id="$2" msg="$3" hint="${4:-}"
    case "$sev" in
        PASS) PASS_COUNT=$((PASS_COUNT+1)) ;;
        WARN) WARN_COUNT=$((WARN_COUNT+1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT+1)) ;;
        CRIT) CRIT_COUNT=$((CRIT_COUNT+1)) ;;
        INFO) INFO_COUNT=$((INFO_COUNT+1)) ;;
    esac
    printf '%s\t%s\t%s\t%s\n' "$sev" "$id" "$msg" "$hint" >> "$FINDINGS_FILE"

    case "$OUTPUT" in
        json)
            printf '{"sev":"%s","id":"%s","msg":"%s","hint":"%s"}\n' \
                "$sev" "$id" "$(json_escape "$msg")" "$(json_escape "$hint")"
            ;;
        quiet)
            case "$sev" in
                WARN|FAIL|CRIT)
                    printf '%s  %-32s  %s\n' "$(sev_label "$sev")" "$id" "$msg"
                    [ -n "$hint" ] && printf '       → %s\n' "$hint"
                    ;;
            esac
            ;;
        human)
            printf '  %s  %-32s  %s\n' "$(sev_label "$sev")" "$id" "$msg"
            [ -n "$hint" ] && [ "$sev" != "PASS" ] && [ "$sev" != "INFO" ] \
                && printf '         %s→%s %s\n' "$C_DIM" "$C_NC" "$hint"
            ;;
    esac
}

sev_label() {
    case "$1" in
        PASS) echo -e "${C_GREEN}PASS${C_NC}" ;;
        WARN) echo -e "${C_YELLOW}WARN${C_NC}" ;;
        FAIL) echo -e "${C_RED}FAIL${C_NC}" ;;
        CRIT) echo -e "${C_RED}${C_BOLD}CRIT${C_NC}" ;;
        INFO) echo -e "${C_CYAN}INFO${C_NC}" ;;
    esac
}

json_escape() {
    # Minimal JSON string escape — backslash, quote, newline, tab, CR.
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g' -e 's/\t/\\t/g' -e 's/\r/\\r/g'
}

section_header() {
    [ "$OUTPUT" = "human" ] || return 0
    printf '\n%s%s%s\n' "$C_BLUE$C_BOLD" "$1" "$C_NC"
}

############################################
# Auto-discovery
############################################
discover_config() {
    # Find install dir if not provided
    if [ -z "$INSTALL_DIR" ]; then
        if [ -d "/root/verdikta-arbiter-node" ] && [ -f "/root/verdikta-arbiter-node/installer/.contracts" ]; then
            INSTALL_DIR="/root/verdikta-arbiter-node"
        elif [ -d "$HOME/verdikta-arbiter-node" ] && [ -f "$HOME/verdikta-arbiter-node/installer/.contracts" ]; then
            INSTALL_DIR="$HOME/verdikta-arbiter-node"
        else
            # Walk up from script location looking for installer/.contracts
            local d
            d="$(dirname "$(readlink -f "$0")")"
            while [ "$d" != "/" ]; do
                if [ -f "$d/installer/.contracts" ]; then INSTALL_DIR="$d"; break; fi
                d="$(dirname "$d")"
            done
        fi
    fi
    [ -z "$INSTALL_DIR" ] && { echo "ERROR: could not locate install dir (try --install-dir)" >&2; exit 64; }

    CONTRACTS_FILE="$INSTALL_DIR/installer/.contracts"
    ENV_FILE="$INSTALL_DIR/installer/.env"

    # Read .contracts (we still proceed even if missing — config checks will FAIL).
    if [ -f "$CONTRACTS_FILE" ]; then
        # shellcheck disable=SC1090
        set +u; source "$CONTRACTS_FILE"; set -u 2>/dev/null || true
    fi
    if [ -f "$ENV_FILE" ]; then
        # shellcheck disable=SC1090
        set +u; source "$ENV_FILE"; set -u 2>/dev/null || true
    fi

    # Determine RPC URL based on network
    case "${DEPLOYMENT_NETWORK:-}" in
        base_mainnet) RPC_URL="${BASE_MAINNET_RPC_URL:-}"; CHAIN_ID="8453" ;;
        base_sepolia) RPC_URL="${BASE_SEPOLIA_RPC_URL:-}"; CHAIN_ID="84532" ;;
        sepolia)      RPC_URL="${SEPOLIA_RPC_URL:-}";      CHAIN_ID="11155111" ;;
        *) RPC_URL="" ;;
    esac
    # What the doctor prints of it: the provider's key is in the URL's path.
    RPC_URL_SHOWN=$(printf '%s\n' "$RPC_URL" | redact_log)
}

############################################
# Helpers
############################################
# rpc_call METHOD PARAMS_JSON  → prints raw result, or empty on error
rpc_call() {
    local method="$1" params="$2"
    [ -z "$RPC_URL" ] && return 1
    local body
    body=$(printf '{"jsonrpc":"2.0","id":1,"method":"%s","params":%s}' "$method" "$params")
    curl -fsS --max-time 8 -H 'Content-Type: application/json' -d "$body" "$RPC_URL" 2>/dev/null \
        | python3 -c 'import sys,json
try:
    j=json.load(sys.stdin)
    if "error" in j: sys.exit(1)
    r=j.get("result")
    if r is None: sys.exit(1)
    if isinstance(r,(dict,list)): print(json.dumps(r))
    else: print(r)
except SystemExit as e: raise
except Exception: sys.exit(1)
' 2>/dev/null
}

# redact_log: stdin → stdout with credentials taken out (#126, node A8d). Every log
# line, log file and config copy the doctor prints, saves or bundles goes through it:
# Chainlink logs its RPC URLs whole, and providers put the API key in the path
# (Infura /v3/<key>, blockpi /v1/rpc/<key>) or the query.
#   - an http(s) or ws(s) URL keeps its scheme and host[:port]; its userinfo, path,
#     query and fragment become /<redacted>
#   - any other scheme's userinfo (postgresql://user:pass@host) becomes <redacted>@
#   - a value of 16+ token characters after key= or token= (apikey=, api_key=,
#     access_token=, ...), after a quoted "...key": / ...token: '...', or after Bearer
#   - a JWT anywhere (eyJ....eyJ....sig)
# A URL ends at white space, a quote, a backslash (JSON's \"), an angle bracket or a |
# (psql -At's column separator): none of them is part of a URL.
# LC_ALL=C: a log can hold bytes that are not UTF-8, and sed must not stop on them.
# remote-doctor.sh carries a byte-identical copy (installer/tests/doctor-redact.test.sh).
redact_log() {
    LC_ALL=C sed -E \
        -e 's%([Hh][Tt][Tt][Pp][Ss]?|[Ww][Ss][Ss]?)://([^/?#[:space:]"'\''\\<>|@]+)[/?#][^[:space:]"'\''\\<>|]*%\1://\2/<redacted>%g' \
        -e 's%([Hh][Tt][Tt][Pp][Ss]?|[Ww][Ss][Ss]?)://[^/?#[:space:]"'\''\\<>|]*@([^/?#[:space:]"'\''\\<>|@]+)([/?#][^[:space:]"'\''\\<>|]*)?%\1://\2/<redacted>%g' \
        -e 's%([A-Za-z][A-Za-z0-9+.-]*)://[^/?#[:space:]"'\''\\<>|]*@%\1://<redacted>@%g' \
        -e 's%(([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])=["'\'']?)[A-Za-z0-9._~+/-]{16,}=*%\1<redacted>%g' \
        -e 's%(([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn])["'\'']?[[:space:]]*:[[:space:]]*["'\''])[A-Za-z0-9._~+/-]{16,}=*%\1<redacted>%g' \
        -e 's%([Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+)[A-Za-z0-9._~+/-]{16,}=*%\1<redacted>%g' \
        -e 's%eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}%<redacted-jwt>%g'
}

# hex2dec HEX → decimal
hex2dec() { python3 -c "import sys; print(int(sys.argv[1],16))" "$1" 2>/dev/null; }

# wei_to_eth WEI → string with 6 decimal places
wei_to_eth() { python3 -c "import sys; print(f'{int(sys.argv[1])/1e18:.6f}')" "$1" 2>/dev/null; }

# Check whether a tcp port is listening locally.
# Prefer `ss` because `lsof -i` can silently miss listening sockets when the
# binding process is in a different cgroup/namespace or was started long ago;
# we observed this on a live arbiter where `lsof -nP -iTCP:3000` returned
# empty while `ss -tln` and `curl http://localhost:3000` both worked fine.
# Fall back to lsof only if ss is unavailable.
port_listening() {
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$" && return 0
        # ss returned but didn't show the port: trust it (don't fall through).
        return 1
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
        return $?
    fi
    return 1
}

# pg query: run a SQL statement against cl-postgres / postgres / postgres
pg_query() {
    local sql="$1"
    docker exec cl-postgres psql -U postgres -d postgres -At -c "$sql" 2>/dev/null
}

pg_available() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -q '^cl-postgres$' || return 1
    docker exec cl-postgres pg_isready -q 2>/dev/null
}

# safe_grep_count PATTERN FILE → integer (0 if file missing or no matches)
safe_grep_count() {
    [ -f "$2" ] || { echo 0; return; }
    # `grep -c` prints "0" with exit 1 when no matches; suppress the exit but keep output.
    grep -cE "$1" "$2" 2>/dev/null || true
}

# is_addr_lowercase_match A B → 0 if equal ignoring case and 0x
is_addr_lowercase_match() {
    local a="${1#0x}" b="${2#0x}"
    [ "${a,,}" = "${b,,}" ]
}

# Hash-encoded function selector (first 4 bytes of keccak256)
SEL_OWNER='0x8da5cb5b'                                           # owner()
SEL_GET_AUTH_SENDERS='0x2408afaa'                                # getAuthorizedSenders()
# isAuthorizedSender(address) = 0xfa00763a, then 32-byte padded address
sel_is_auth_sender_data() {
    local a="${1#0x}"
    printf '0xfa00763a000000000000000000000000%s' "${a,,}"
}

############################################
# Section checks
############################################

# July 2026 incident: without these two settings a stalled Base finalized tag
# marks every RPC out of sync (0 live RPC nodes, nothing can be broadcast). The
# template has them; configs written before July do not, and upgrades did not
# add them on their own until apply-chainlink-finality-tolerance.sh. Sets
# CL_FINALITY_RC (its --check exit code, empty when the tool is missing) for the
# txm.no_live_rpc_nodes hint and --fix.
check_chainlink_finality() {
    local finality_tool="$INSTALL_DIR/apply-chainlink-finality-tolerance.sh"
    CL_FINALITY_RC=""
    if [ ! -x "$finality_tool" ]; then
        emit INFO cfg.chainlink_finality "apply-chainlink-finality-tolerance.sh not installed" \
             "Upgrade the arbiter to get it (installer/bin/upgrade-arbiter.sh)."
        return
    fi
    CL_FINALITY_RC=0
    "$finality_tool" --check >/dev/null 2>&1 || CL_FINALITY_RC=$?
    case "$CL_FINALITY_RC" in
        0) emit PASS cfg.chainlink_finality "NoNewFinalizedHeadsThreshold='0s', EnforceRepeatableRead=false" "" ;;
        1) emit WARN cfg.chainlink_finality "Chainlink config.toml lacks the July 2026 finality settings" \
                "A stalled Base finalized tag would leave 0 live RPC nodes. Fix: $finality_tool --apply (backs up config.toml, restarts Chainlink)" ;;
        *) emit WARN cfg.chainlink_finality "could not read the Chainlink config.toml" \
                "Details: $finality_tool --check" ;;
    esac
}

# Every setting in chainlink-node/config_template.toml is meant to reach every
# node; upgrades apply it by default since 2026-11, but a node that declined, or
# has not upgraded since, keeps its old file. Counts the settings the template
# would add, change or retire (the node's own extra settings are not counted).
check_chainlink_template() {
    local tool="$INSTALL_DIR/regenerate-chainlink-config.sh" out rc=0 n
    if [ ! -x "$tool" ]; then
        emit INFO cfg.chainlink_template "regenerate-chainlink-config.sh not installed" \
             "Upgrade the arbiter to get it (installer/bin/upgrade-arbiter.sh)."
        return
    fi
    out=$("$tool" --check 2>&1) || rc=$?
    case "$rc" in
        0) emit PASS cfg.chainlink_template "config.toml has every template setting" "" ;;
        1) n=$(printf '%s\n' "$out" | grep -cE '^  \[.*: (added|removed|.* -> )')
           emit WARN cfg.chainlink_template "${n:-some} template setting(s) not applied to config.toml" \
                "List them: $tool --check ; apply: $tool --apply (validated by Chainlink, backup kept, restarts Chainlink)" ;;
        *) emit INFO cfg.chainlink_template "could not compare config.toml with the template" \
                "Details: $tool --check" ;;
    esac
}

# The Chainlink credential files: secrets.toml (keystore and database passwords) and .api (the
# node's login) in ~/.chainlink-<net>. Private means 0600 plus an ACL entry for the container's
# uid (installer/lib/private-files.sh). Three things can be wrong, and an operator sees none of
# them until it costs something: the 0644 fallback (no setfacl, no ACLs on the file system, a
# rootless or user-namespaced Docker), which every local user can read; an entry whose effective
# right a later `chmod 600` zeroed through the mask, so the container cannot start again; and a
# file closed to others with no entry at all.
check_credential_files() {
    local lib="$INSTALL_DIR/installer/lib/private-files.sh"
    local dir="${VERDIKTA_CHAINLINK_DIR:-$HOME/.chainlink-${NETWORK_TYPE:-}}" name state fix
    if [ ! -f "$lib" ]; then
        emit INFO sec.credential_files "installer/lib/private-files.sh not installed" \
             "Upgrade the arbiter to get it (installer/bin/upgrade-arbiter.sh)."
        return
    fi
    if [ ! -d "$dir" ]; then
        emit INFO sec.credential_files "no Chainlink directory at $dir" ""
        return
    fi
    fix="bash $lib apply $dir"
    for name in secrets.toml .api; do
        state=$(bash -c '. "$1"; container_private_file_state "$2"' _ "$lib" "$dir/$name" 2>/dev/null)
        case "$state" in
            private) emit PASS sec.credential_files "$name: private (you and the Chainlink container)" "" ;;
            missing) emit INFO sec.credential_files "$name: not found in $dir" "" ;;
            world)   emit WARN sec.credential_files "$name is readable by every user of this host" \
                          "It holds $( [ "$name" = .api ] && echo "the Chainlink node's login" || echo "the keystore and database passwords" ). It could not be made private (no setfacl, a file system without ACLs, or a rootless / user-namespaced Docker), or this node has not been upgraded since. Try: $fix ; otherwise keep other users off this host." ;;
            masked)  emit FAIL sec.credential_files "$name: the Chainlink container's ACL entry no longer grants read (a chmod cleared the mask)" \
                          "The container (uid ${CHAINLINK_CONTAINER_UID:-14933}) cannot read it and Chainlink will not start the next time. Fix: $fix" ;;
            closed)  emit WARN sec.credential_files "$name: closed to other users, and no ACL entry for the Chainlink container" \
                          "Unless this Docker maps container users to other host users, the container (uid ${CHAINLINK_CONTAINER_UID:-14933}) cannot read it and Chainlink will not start the next time. Fix: $fix" ;;
            *)       emit INFO sec.credential_files "$name: could not be checked" "Details: bash $lib check $dir" ;;
        esac
    done
}

# Health calls (v2 keeper; verdikta-dispatcher TODO item 16): every registered job needs its hash-chain
# file (the adapter answers from it) and its Chainlink health job (which asks the adapter and sends the
# answer). Without either, the job cannot answer the keeper's health calls and is frozen: not selectable.
check_health_calls() {
    local dir="${HEALTH_CHAIN_DIR:-$INSTALL_DIR/health-chains}" problems n rc=0
    local tool="$INSTALL_DIR/apply-health-jobs.sh"
    if [ ! -f "$dir/registrations.json" ]; then
        emit INFO cfg.health_chains "no registered job recorded ($dir/registrations.json)" \
             "Registration (register-oracle.sh) records each job, creates its hash chain and its health job."
        return
    fi
    problems=$(python3 - "$dir" <<'PY' 2>&1
import json, os, sys
d = sys.argv[1]
try:
    jobs = json.load(open(os.path.join(d, "registrations.json"))).get("jobs") or {}
except (OSError, ValueError) as e:
    print(f"registrations.json unreadable: {e}"); sys.exit(0)
print(f"COUNT {len(jobs)}")
for job, key in jobs.items():
    f = os.path.join(d, f"{str(key).lower()}.json")
    if not os.path.isfile(f):
        print(f"job {job}: no hash-chain file"); continue
    if os.stat(f).st_mode & 0o077:
        print(f"job {job}: hash-chain file readable by others (want 0600)")
    try:
        chains = json.load(open(f)).get("chains") or []
        if not chains or not all(c.get("seed") and c.get("head") for c in chains):
            print(f"job {job}: hash-chain file holds no chain")
    except (OSError, ValueError):
        print(f"job {job}: hash-chain file unreadable")
PY
)
    n=$(printf '%s\n' "$problems" | sed -n 's/^COUNT //p')
    problems=$(printf '%s\n' "$problems" | grep -v '^COUNT ' || true)
    if [ -z "$problems" ]; then
        emit PASS cfg.health_chains "${n:-0} registered job(s), each with its hash-chain file" \
             "Back up $dir with the node's keys. A lost file is replaced by a re-sync onto a fresh chain at the job's next health call (frozen until its answers land)."
    else
        emit CRIT cfg.health_chains "$(printf '%s' "$problems" | tr '\n' ';' | sed 's/;$//')" \
             "A missing file is replaced automatically: at the job's next health call the adapter re-syncs onto a fresh chain, and the job is frozen until its next answers land. An unreadable file stops the adapter answering: restore it from a backup (chmod 600), or remove it so the adapter re-syncs. Check HEALTH_CHAIN_DIR if every file is missing."
    fi
    if [ ! -x "$tool" ]; then
        emit WARN svc.health_jobs "apply-health-jobs.sh not installed" \
             "Upgrade the arbiter (installer/bin/upgrade-arbiter.sh): it installs it and creates the health jobs."
        return
    fi
    "$tool" --check >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) emit PASS svc.health_jobs "every registered job has a current Chainlink health job" "" ;;
        1) emit CRIT svc.health_jobs "a registered job has no current health job: it cannot answer health calls and is frozen" \
                "Fix: $tool --apply (details: $tool --check)" ;;
        *) emit WARN svc.health_jobs "could not check the health jobs" "Details: $tool --check" ;;
    esac
}

# The node's live jobs against this release's job template, and which operator contract they
# are for (job-template.cjs check: reads the node's jobs and the chain, changes nothing). A
# job that is not this release's sends no credential the adapter accepts, or has no
# authorization gate: it answers nothing, so that is a FAIL, with the command that replaces
# it under its own job id. An operator contract from before request authorization is not a
# failure: its jobs ask the ReputationKeeper about each requester, and the WARN names the
# migration. Only fixed text and a count are printed: a job's tasks hold the credential.
check_job_template() {
    local tool="$INSTALL_DIR/job-template.cjs" out rc=0 n
    if [ ! -f "$tool" ]; then
        emit INFO job.template "job-template.cjs not installed" \
             "Upgrade the arbiter to get it (installer/bin/upgrade-arbiter.sh)."
        return
    fi
    # No Node.js is not "nothing to check": two checks did not run, and the finding says which.
    # Until 2026-12-30 this was an INFO that also covered the missing tool, so a doctor run from a
    # plain ssh shell (no nvm loaded) showed two checks fewer than one run where nvm was, in silence.
    if ! node --version >/dev/null 2>&1; then
        emit WARN job.template "not checked: Node.js is not available in this shell, so job.template and op.request_authorization did not run" \
             "Load Node.js and run the doctor again (with nvm: . ~/.nvm/nvm.sh)."
        return
    fi
    out=$(node "$tool" check --install-dir "$INSTALL_DIR" 2>&1) || rc=$?
    case "$rc" in
        0) emit PASS job.template "every job is this release's" "" ;;
        1) n=$(printf '%s\n' "$out" | grep -c '^  stale: ')
           emit FAIL job.template "${n:-some} job(s) are not this release's: such a job sends no credential the adapter accepts, or has no authorization gate, and answers nothing" \
                "List them: node $tool check ; replace them under their own job ids (nothing on chain): node $tool apply" ;;
        *) emit INFO job.template "could not measure the jobs against the job template" \
                "Details: node $tool check" ;;
    esac
    case "$out" in
        *"predates request authorization"*)
            emit WARN op.request_authorization "the operator contract predates request authorization: it admits any requester, and the jobs check each one with the ReputationKeeper" \
                 "To put the check into the contract: installer/bin/migrate-operator.sh --check in the checkout (reads only), then without --check. Each job starts again with a new job's reputation." ;;
        *"request authorization v1"*)
            emit PASS op.request_authorization "the operator contract checks each requester itself (v1)" "" ;;
    esac
}

# The txm.no_live_rpc_nodes hint: missing finality settings are the known cause
# (July 2026, and the host that stayed CRITICAL after upgrading on 2026-11-09).
no_live_rpc_hint() {
    local tool="$INSTALL_DIR/apply-chainlink-finality-tolerance.sh"
    case "${CL_FINALITY_RC:-}" in
        1) echo "TxManager cannot broadcast. config.toml lacks the July 2026 finality settings, so a stalled Base finalized tag takes every RPC out of the pool: run $tool --apply (adds NoNewFinalizedHeadsThreshold='0s' + EnforceRepeatableRead=false, restarts Chainlink)." ;;
        0) echo "TxManager cannot broadcast. The finality settings are in place, so the RPCs themselves are failing: docker logs chainlink --tail 20000 | grep -iE 'out of sync|unreachable|dial' ; replace or add endpoints with $INSTALL_DIR/update-rpc-endpoints.sh." ;;
        *) echo "TxManager cannot broadcast. Check the finality settings with $tool --check (--apply adds them); if they are in place, the RPCs themselves are failing ($INSTALL_DIR/update-rpc-endpoints.sh)." ;;
    esac
}

check_config() {
    section_header "CONFIGURATION"

    # contracts file
    if [ -f "$CONTRACTS_FILE" ]; then
        emit PASS cfg.contracts_file "installer/.contracts present" "$CONTRACTS_FILE"
    else
        emit CRIT cfg.contracts_file "installer/.contracts MISSING ($CONTRACTS_FILE)" \
             "Reinstall or restore from backup; required by every other check."
        return
    fi

    # env file
    if [ -f "$ENV_FILE" ]; then
        emit PASS cfg.env_file "installer/.env present" "$ENV_FILE"
    else
        emit FAIL cfg.env_file "installer/.env MISSING ($ENV_FILE)" \
             "Recreate from installer/setup-environment.sh"
    fi

    # operator addr
    if [[ "$OPERATOR_ADDR" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
        emit PASS cfg.operator_addr "$OPERATOR_ADDR" ""
    else
        emit CRIT cfg.operator_addr "invalid OPERATOR_ADDR=\"$OPERATOR_ADDR\"" \
             "Edit $CONTRACTS_FILE to set a valid address."
    fi

    # node addr
    if [[ "$NODE_ADDRESS" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
        emit PASS cfg.node_addr "$NODE_ADDRESS" ""
    else
        emit CRIT cfg.node_addr "invalid NODE_ADDRESS=\"$NODE_ADDRESS\"" \
             "Edit $CONTRACTS_FILE to set a valid address."
    fi

    # Node addr consistency between .contracts and KEY_1_ADDRESS
    if [ -n "$KEY_1_ADDRESS" ] && [ -n "$NODE_ADDRESS" ]; then
        if is_addr_lowercase_match "$NODE_ADDRESS" "$KEY_1_ADDRESS"; then
            emit PASS cfg.node_addr_keys "NODE_ADDRESS == KEY_1_ADDRESS" ""
        else
            emit CRIT cfg.node_addr_keys "NODE_ADDRESS ($NODE_ADDRESS) != KEY_1_ADDRESS ($KEY_1_ADDRESS)" \
                 "NODE_ADDRESS must name key 1 (the balance, nonce and authorization checks read it). Run with --fix to set it to KEY_1_ADDRESS; registration scripts do not change it."
        fi
    fi

    # Network
    case "$DEPLOYMENT_NETWORK" in
        base_mainnet|base_sepolia|sepolia)
            emit PASS cfg.network "$DEPLOYMENT_NETWORK" "chain_id=$CHAIN_ID"
            ;;
        "")
            emit CRIT cfg.network "DEPLOYMENT_NETWORK missing" "Set DEPLOYMENT_NETWORK in $ENV_FILE"
            ;;
        *)
            emit FAIL cfg.network "unsupported network: $DEPLOYMENT_NETWORK" \
                 "Use base_mainnet, base_sepolia, or sepolia"
            ;;
    esac

    # RPC URL
    if [ -n "$RPC_URL" ]; then
        local block
        block=$(rpc_call eth_blockNumber '[]')
        if [ -n "$block" ]; then
            emit PASS cfg.rpc_url "$RPC_URL_SHOWN  (block $(hex2dec "$block"))" ""
        else
            emit CRIT cfg.rpc_url "$RPC_URL_SHOWN  (no response to eth_blockNumber)" \
                 "Check $ENV_FILE; try $INSTALL_DIR/update-rpc-endpoints.sh"
        fi
    else
        emit CRIT cfg.rpc_url "RPC URL not set for $DEPLOYMENT_NETWORK" \
             "Set BASE_MAINNET_RPC_URL / BASE_SEPOLIA_RPC_URL in $ENV_FILE"
    fi

    check_chainlink_finality
    check_chainlink_template
    check_credential_files

    # Job spec consistency: fromAddress in job toml must match NODE_ADDRESS
    local job_toml="$INSTALL_DIR/chainlink-node/jobs/verdikta_job_spec_arbiter_1.toml"
    if [ -f "$job_toml" ]; then
        local jobfrom
        jobfrom=$(grep -E '^fromAddress' "$job_toml" | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
        if [ -n "$jobfrom" ] && is_addr_lowercase_match "$jobfrom" "$NODE_ADDRESS"; then
            emit PASS cfg.job_from_addr "job spec fromAddress matches NODE_ADDRESS" ""
        else
            emit CRIT cfg.job_from_addr "job spec fromAddress ($jobfrom) != NODE_ADDRESS ($NODE_ADDRESS)" \
                 "Re-run installer/util/create-chainlink-job.sh"
        fi
    else
        emit WARN cfg.job_from_addr "job spec not found ($job_toml)" \
             "Run installer/util/create-chainlink-job.sh"
    fi
}

# Are 5432 / 6688 / 3000 / 8080 closed to the internet? (2026-10-21 port audit:
# all four were reachable from the internet on the hosts it checked.) A host cannot truthfully test its
# own external reachability: a connect to its own public address is local
# delivery and never crosses the firewall's public interface. So this reports
# what the host CAN see -- the addresses the services are bound to, and whether
# the arbiter-firewall.sh rules are in place -- and says so.

# listen_addrs PORT -> local addresses of TCP listeners on PORT, one per line.
listen_addrs() {
    ss -ltnH 2>/dev/null | awk -v p=":$1" '{ n = length($4); if (substr($4, n - length(p) + 1) == p) print $4 }'
}
# addr_public ADDR -> 0 unless ADDR is a loopback address (127.x, ::1).
addr_public() {
    case "$1" in
        127.*|"[::1]"*|"::1"*) return 1 ;;
        *) return 0 ;;
    esac
}
# published_addrs CONTAINER PORT -> host addresses a Docker-published port is bound to.
published_addrs() {
    docker port "$1" "$2/tcp" 2>/dev/null
}

# doctor_can_read_rules -> 0 when this user can read iptables (root, or passwordless sudo).
doctor_can_read_rules() { [ "$(id -u)" = "0" ] || sudo -n true 2>/dev/null; }

check_public_ports() {
    local exposed="" a fw_rc=1 verify unread=""
    for a in $(published_addrs cl-postgres 5432); do
        addr_public "$a" && { exposed="$exposed 5432"; break; }
    done
    for a in $(published_addrs chainlink 6688); do
        addr_public "$a" && { exposed="$exposed 6688"; break; }
    done
    for a in $(listen_addrs 3000); do
        addr_public "$a" && { exposed="$exposed 3000"; break; }
    done
    for a in $(listen_addrs 8080); do
        addr_public "$a" && { exposed="$exposed 8080"; break; }
    done
    exposed="${exposed# }"

    if [ -x "$INSTALL_DIR/arbiter-firewall.sh" ]; then
        bash "$INSTALL_DIR/arbiter-firewall.sh" status --quiet >/dev/null 2>&1
        fw_rc=$?
    else
        fw_rc=99
    fi
    verify="(checked: bind addresses and the firewall rules; a host cannot test its own external reachability, so confirm from another machine: nc -z -w5 <public-ip> <port>)"

    doctor_can_read_rules || unread=" The rules themselves were not read (that needs root); the unit is enabled and active."
    case "$fw_rc" in
        0) emit PASS svc.public_ports "5432/6688/3000/8080 are dropped on the public interface (arbiter-firewall.sh)${exposed:+; still bound on public addresses: ${exposed// /, }}.${unread} $verify" "" ;;
        2) emit WARN svc.public_ports "the port rules are active now but nothing re-applies them after a reboot (no systemd). $verify"                 "Run $INSTALL_DIR/arbiter-firewall.sh enable from your init system at boot" ;;
        4) if [ -n "$exposed" ]; then
               emit WARN svc.public_ports "port(s) ${exposed// /, } listen on public addresses and iptables is not installed. $verify"                     "Close them with your provider's firewall (allow SSH only); the Chainlink UI then needs: ssh -L 6688:127.0.0.1:6688 <host>"
           else
               emit PASS svc.public_ports "no service listens on a public address. $verify" ""
           fi ;;
        *) if [ -z "$exposed" ]; then
               emit PASS svc.public_ports "no service listens on a public address. $verify" ""
           elif [ "$fw_rc" = "99" ]; then
               emit WARN svc.public_ports "port(s) ${exposed// /, } listen on public addresses and arbiter-firewall.sh is not installed. $verify"                     "Run upgrade-arbiter.sh (it installs arbiter-firewall.sh and offers to close the ports)"
           else
               emit WARN svc.public_ports "port(s) ${exposed// /, } listen on public addresses and no firewall rule closes them. $verify"                     "Run (as root): $INSTALL_DIR/arbiter-firewall.sh enable   (Chainlink UI afterwards: ssh -L 6688:127.0.0.1:6688 <host>)"
           fi ;;
    esac
}

check_services() {
    section_header "SERVICES"

    # AI Node :3000 — probe /api/health directly. The HTTP response is the
    # most reliable signal: if curl gets through, the service is up regardless
    # of whether port-detection helpers can enumerate the socket.
    local ai_health ai_dir="$INSTALL_DIR/ai-node" ai_build_pid ai_run_mode
    ai_health=$(curl -fsS --max-time 5 http://localhost:3000/api/health 2>/dev/null)
    ai_build_pid=$(cat "$ai_dir/.build-in-progress" 2>/dev/null)
    if [ -n "$ai_health" ]; then
        local ok mode
        ok=$(printf '%s' "$ai_health" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("status","")=="ok")' 2>/dev/null)
        mode=$(printf '%s' "$ai_health" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("ai_gateway",{}).get("mode",""))' 2>/dev/null)
        if [ "$ok" = "True" ]; then
            emit PASS svc.ai_node "responding on :3000  (health=ok, gateway=$mode)" ""
        else
            emit WARN svc.ai_node "responding on :3000  (health endpoint reachable but not 'ok')" ""
        fi
    elif [ -n "$ai_build_pid" ] && kill -0 "$ai_build_pid" 2>/dev/null; then
        # start.sh rebuilds before serving when the code changed; restarting
        # now would only start the build over.
        emit WARN svc.ai_node "not answering yet: building its production bundle (pid $ai_build_pid)" \
             "Wait for the build; start.sh serves it when done (progress in the newest $ai_dir/logs/ai-node_*.log)"
    elif port_listening 3000; then
        emit FAIL svc.ai_node "port :3000 has a listener but /api/health did not respond" \
             "Restart with $INSTALL_DIR/ai-node/stop.sh && $INSTALL_DIR/ai-node/start.sh"
    else
        emit FAIL svc.ai_node "not listening on :3000" \
             "Start with $INSTALL_DIR/start-arbiter.sh or $INSTALL_DIR/ai-node/start.sh"
    fi

    # How ai-node/start.sh last launched it (it writes ai-node/.run-mode).
    ai_run_mode=$(cat "$ai_dir/.run-mode" 2>/dev/null)
    case "$ai_run_mode" in
        production)
            emit PASS svc.ai_node_mode "production build (next start)" "" ;;
        dev)
            emit INFO svc.ai_node_mode "next dev (AI_NODE_MODE=dev or ai-node/.use-next-dev)" "" ;;
        dev-fallback)
            emit WARN svc.ai_node_mode "next dev: the production build failed, start.sh fell back" \
                 "Build output is in the newest $ai_dir/logs/ai-node_*.log; after fixing (e.g. adding swap): $ai_dir/stop.sh && $ai_dir/start.sh" ;;
        *)
            if [ -n "$ai_health" ]; then
                emit INFO svc.ai_node_mode "next dev (no ai-node/.run-mode: started by a pre-production start.sh)" \
                     "upgrade-arbiter.sh builds it and switches to next start"
            fi ;;
    esac

    # EA :8080
    if port_listening 8080; then
        emit PASS svc.adapter "listening on :8080" ""
    else
        emit FAIL svc.adapter "not listening on :8080" \
             "Start with $INSTALL_DIR/external-adapter/start.sh"
    fi

    # Chainlink container
    local cl_status
    cl_status=$(docker inspect --format '{{.State.Health.Status}}' chainlink 2>/dev/null)
    if [ -z "$cl_status" ]; then
        if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^chainlink$'; then
            emit FAIL svc.chainlink "chainlink container exists but not running" \
                 "docker start chainlink  (or $INSTALL_DIR/util/start-chainlink.sh)"
        else
            emit CRIT svc.chainlink "chainlink container missing" \
                 "Reinstall the chainlink node component"
        fi
    elif [ "$cl_status" = "healthy" ]; then
        local uptime
        uptime=$(docker inspect --format '{{.State.StartedAt}}' chainlink 2>/dev/null)
        emit PASS svc.chainlink "container healthy (started $uptime)" ""
    else
        emit FAIL svc.chainlink "container state: $cl_status" \
             "Check docker logs chainlink --tail 50"
    fi

    # Postgres container
    if pg_available; then
        emit PASS svc.postgres "cl-postgres healthy" ""
    elif docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q '^cl-postgres$'; then
        emit FAIL svc.postgres "cl-postgres exists but not ready" "docker start cl-postgres"
    else
        emit CRIT svc.postgres "cl-postgres container missing" "Reinstall chainlink component"
    fi

    # Comes back after a host reboot? (2026-10-18: six provider reboots, every
    # arbiter down until started by hand.) arbiter-boot-service.sh status checks
    # the containers' restart policy and the verdikta-arbiter.service unit.
    if [ -x "$INSTALL_DIR/arbiter-boot-service.sh" ]; then
        local boot_rc
        bash "$INSTALL_DIR/arbiter-boot-service.sh" status --quiet >/dev/null 2>&1
        boot_rc=$?
        case "$boot_rc" in
            0) emit PASS svc.boot_start "starts at boot (verdikta-arbiter.service + --restart unless-stopped)" "" ;;
            2) emit INFO svc.boot_start "systemd is not managing this host; containers restart on their own" \
                    "Run $INSTALL_DIR/start-arbiter.sh from your init system at boot" ;;
            *) emit WARN svc.boot_start "the node will NOT come back after a host reboot" \
                    "Run (as root): $INSTALL_DIR/arbiter-boot-service.sh enable" ;;
        esac
    fi
    check_public_ports
    if [ -f "$INSTALL_DIR/.arbiter-stopped" ]; then
        emit INFO svc.stopped_by_operator "stop-arbiter.sh ran at $(cat "$INSTALL_DIR/.arbiter-stopped" 2>/dev/null); the watchdog does not self-heal while this marker exists" \
             "$INSTALL_DIR/start-arbiter.sh clears it"
    fi

    # Disk space
    local free_gb
    free_gb=$(df -BG "$INSTALL_DIR" 2>/dev/null | awk 'NR==2 {sub(/G/,"",$4); print $4+0}')
    if [ -n "$free_gb" ]; then
        if [ "$free_gb" -lt 2 ]; then
            emit FAIL svc.disk_space "${free_gb} GB free in $INSTALL_DIR" \
                 "Free up disk space; chainlink + logs will run out otherwise."
        elif [ "$free_gb" -lt 5 ]; then
            emit WARN svc.disk_space "${free_gb} GB free in $INSTALL_DIR" \
                 "Consider log rotation or pruning chainlink heads table."
        else
            emit PASS svc.disk_space "${free_gb} GB free in $INSTALL_DIR" ""
        fi
    fi

    # Install backups left by upgrade-arbiter.sh (<install>_backup_YYYYMMDD-HHMMSS,
    # ~1.8 GB each). It keeps the newest 3 by default since #47; more than 5 means
    # older upgrades left theirs behind and the disk is leaking.
    local backup_entry backup_count=0 backup_size=""
    for backup_entry in "${INSTALL_DIR%/}_backup_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do
        if [ -d "$backup_entry" ] && [ ! -L "$backup_entry" ]; then
            backup_count=$((backup_count + 1))
        fi
    done
    if [ "$backup_count" -gt 0 ]; then
        if command -v timeout >/dev/null 2>&1; then
            backup_size=$(timeout 15 du -sch "${INSTALL_DIR%/}_backup_"[0-9]*-[0-9]* 2>/dev/null | tail -1 | cut -f1 || true)
        fi
        if [ "$backup_count" -gt 5 ]; then
            emit WARN svc.install_backups "$backup_count install backups${backup_size:+ ($backup_size)} next to $INSTALL_DIR" \
                 "upgrade-arbiter.sh keeps the newest 3 (--keep-backups N / VA_UPGRADE_BACKUP_KEEP): the next upgrade removes the rest, or delete old ${INSTALL_DIR%/}_backup_* directories yourself."
        else
            emit INFO svc.install_backups "$backup_count install backup(s)${backup_size:+ ($backup_size)} next to $INSTALL_DIR" ""
        fi
    fi

    # Log file sizes
    local biggest
    biggest=$(find "$INSTALL_DIR" -name "*.log" -printf '%s %p\n' 2>/dev/null \
              | sort -rn | head -1)
    if [ -n "$biggest" ]; then
        local bytes path mb
        bytes=$(echo "$biggest" | awk '{print $1}')
        path=$(echo "$biggest" | awk '{$1=""; sub(/^ /,""); print}')
        mb=$((bytes / 1024 / 1024))
        if [ "$mb" -ge 1024 ]; then
            emit WARN svc.log_size "largest log: $((mb / 1024)) GB  ($path)" \
                 "Rotate or truncate; runaway log accumulation often signals a real problem."
        elif [ "$mb" -ge 200 ]; then
            emit INFO svc.log_size "largest log: ${mb} MB  ($path)" ""
        else
            emit PASS svc.log_size "largest log: ${mb} MB" ""
        fi
    fi
}

check_onchain() {
    section_header "ON-CHAIN STATE"

    if [ -z "$RPC_URL" ]; then
        emit WARN chain "RPC unavailable — skipping on-chain checks" ""
        return
    fi
    if ! [[ "$NODE_ADDRESS" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
        emit WARN chain "NODE_ADDRESS invalid — skipping on-chain checks" ""
        return
    fi

    # Balance
    local bal_hex bal_wei bal_eth
    bal_hex=$(rpc_call eth_getBalance "[\"$NODE_ADDRESS\",\"latest\"]")
    if [ -n "$bal_hex" ]; then
        bal_wei=$(hex2dec "$bal_hex")
        bal_eth=$(wei_to_eth "$bal_wei")
        if [ "$bal_wei" = "0" ]; then
            emit CRIT chain.node_balance_zero "node EOA balance = 0 ETH" \
                 "run: $INSTALL_DIR/fund-chainlink-keys.sh --amount 0.001"
        else
            # Base gas: a fulfilment costs ~1e-6 ETH, so 0.001 ETH (1e15 wei) is
            # ~1,000 fulfilments = PASS; below 0.0002 (2e14) = FAIL (#58).
            if python3 -c "import sys; sys.exit(0 if int(sys.argv[1])>=2*10**14 else 1)" "$bal_wei"; then
                if python3 -c "import sys; sys.exit(0 if int(sys.argv[1])>=10**15 else 1)" "$bal_wei"; then
                    emit PASS chain.node_balance "$bal_eth ETH" ""
                else
                    emit WARN chain.node_balance "$bal_eth ETH  (low)" \
                         "Top up with $INSTALL_DIR/fund-chainlink-keys.sh"
                fi
            else
                emit FAIL chain.node_balance "$bal_eth ETH  (below 0.0002 threshold)" \
                     "Top up with $INSTALL_DIR/fund-chainlink-keys.sh"
            fi
        fi
    else
        emit FAIL chain.node_balance "RPC could not return balance" "Check $RPC_URL_SHOWN availability"
    fi

    # Nonce
    local nonce_hex nonce
    nonce_hex=$(rpc_call eth_getTransactionCount "[\"$NODE_ADDRESS\",\"latest\"]")
    if [ -n "$nonce_hex" ]; then
        nonce=$(hex2dec "$nonce_hex")
        emit INFO chain.node_nonce "on-chain nonce = $nonce" ""
        # Combined with container uptime: if nonce==0 and chainlink has been up >1d, that's a CRIT.
        local uptime_seconds=0
        local started
        started=$(docker inspect --format '{{.State.StartedAt}}' chainlink 2>/dev/null)
        if [ -n "$started" ]; then
            uptime_seconds=$(python3 -c "
import sys, datetime, re
s=sys.argv[1]
s=re.sub(r'\.[0-9]+', '', s).replace('Z','+00:00')
t=datetime.datetime.fromisoformat(s).astimezone(datetime.timezone.utc)
print(int((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds()))
" "$started" 2>/dev/null)
        fi
        if [ "$nonce" = "0" ] && [ "${uptime_seconds:-0}" -gt 86400 ]; then
            local days=$((uptime_seconds / 86400))
            emit CRIT chain.node_nonce_vs_age \
                 "nonce==0 but chainlink container has been up $days day(s) — fulfillment is broken" \
                 "Almost certainly the funding step never landed; check chain.node_balance and txm.* checks"
        fi
    fi

    # Operator code exists
    local code
    code=$(rpc_call eth_getCode "[\"$OPERATOR_ADDR\",\"latest\"]")
    if [ -z "$code" ] || [ "$code" = "0x" ]; then
        emit FAIL chain.operator_code "operator $OPERATOR_ADDR has no code" \
             "Wrong network or stale .contracts. Re-deploy with installer/bin/deploy-contracts.sh"
    else
        local size=$(( (${#code} - 2) / 2 ))
        emit PASS chain.operator_code "operator deployed ($size bytes)" ""
    fi

    # Operator owner
    local owner_raw owner
    owner_raw=$(rpc_call eth_call "[{\"to\":\"$OPERATOR_ADDR\",\"data\":\"$SEL_OWNER\"},\"latest\"]")
    if [ -n "$owner_raw" ] && [ "$owner_raw" != "0x" ]; then
        owner="0x${owner_raw: -40}"
        emit INFO chain.operator_owner "owner() = $owner" ""
    else
        emit WARN chain.operator_owner "could not read owner() from operator" ""
    fi

    # Authorized senders
    local auth_data auth_raw is_auth
    auth_data=$(sel_is_auth_sender_data "$NODE_ADDRESS")
    is_auth=$(rpc_call eth_call "[{\"to\":\"$OPERATOR_ADDR\",\"data\":\"$auth_data\"},\"latest\"]")
    if [ -z "$is_auth" ]; then
        emit FAIL chain.is_authorized "could not call isAuthorizedSender" \
             "Operator contract may be wrong/missing; see chain.operator_code"
    elif [ "$(hex2dec "$is_auth" 2>/dev/null)" = "1" ]; then
        emit PASS chain.is_authorized "isAuthorizedSender($NODE_ADDRESS) = true" ""
    else
        emit CRIT chain.is_authorized "node key NOT authorized on operator" \
             "run: $INSTALL_DIR/arbiter-operator/setAuthorizedSenders-dynamic.sh"
    fi

    # Authorized senders LIST (sanity check that list isn't empty)
    auth_raw=$(rpc_call eth_call "[{\"to\":\"$OPERATOR_ADDR\",\"data\":\"$SEL_GET_AUTH_SENDERS\"},\"latest\"]")
    if [ -n "$auth_raw" ]; then
        # Layout: offset(32) + length(32) + length × 32-byte words
        # Length is at bytes 64..96 of the hex string (chars 66..130 of the 0x... blob).
        local len_hex len
        len_hex=${auth_raw:66:64}
        len=$(hex2dec "$len_hex" 2>/dev/null || echo 0)
        if [ "$len" = "0" ]; then
            emit CRIT chain.authorized_senders_list "operator has NO authorized senders" \
                 "run: $INSTALL_DIR/arbiter-operator/setAuthorizedSenders-dynamic.sh"
        else
            emit PASS chain.authorized_senders_list "operator has $len authorized sender(s)" ""
        fi
    fi
}

check_chainlink_txm() {
    section_header "CHAINLINK TXM"

    if ! pg_available; then
        emit WARN txm "postgres unreachable — skipping TXM checks" ""
        return
    fi

    # Key registered + chain id + disabled
    local key_row chain_id_pg disabled_pg
    key_row=$(pg_query "SELECT evm_chain_id || '|' || disabled FROM evm.key_states WHERE encode(address,'hex')=lower('${NODE_ADDRESS#0x}');")
    if [ -z "$key_row" ]; then
        emit CRIT txm.key_registered "node key NOT in chainlink keystore" \
             "Re-import the key via chainlink CLI or run installer/util/key-management.sh"
    else
        chain_id_pg="${key_row%%|*}"
        disabled_pg="${key_row##*|}"
        # Postgres renders boolean text form as "true"/"false" via ||; accept either
        if [ "$chain_id_pg" = "$CHAIN_ID" ] && { [ "$disabled_pg" = "f" ] || [ "$disabled_pg" = "false" ]; }; then
            emit PASS txm.key_registered "key on chain $chain_id_pg, enabled" ""
        else
            emit CRIT txm.key_registered "key chain=$chain_id_pg disabled=$disabled_pg" \
                 "Re-import key on the correct chain"
        fi
    fi

    # Queue snapshot
    local q_unconfirmed q_in_progress q_unstarted q_fatal q_finalized
    q_unconfirmed=$(pg_query "SELECT count(*) FROM evm.txes WHERE state='unconfirmed';")
    q_in_progress=$(pg_query "SELECT count(*) FROM evm.txes WHERE state='in_progress';")
    q_unstarted=$(  pg_query "SELECT count(*) FROM evm.txes WHERE state='unstarted';")
    q_fatal=$(      pg_query "SELECT count(*) FROM evm.txes WHERE state='fatal_error';")
    q_finalized=$(  pg_query "SELECT count(*) FROM evm.txes WHERE state='finalized';")

    emit INFO txm.queue_summary "unconfirmed=${q_unconfirmed:-?} in_progress=${q_in_progress:-?} unstarted=${q_unstarted:-?} fatal_error=${q_fatal:-?} finalized=${q_finalized:-?}" ""

    # Old unconfirmed
    local old_unconfirmed
    old_unconfirmed=$(pg_query "SELECT count(*) FROM evm.txes WHERE state='unconfirmed' AND created_at < now() - interval '30 minutes';")
    if [ "${old_unconfirmed:-0}" = "0" ]; then
        emit PASS txm.stuck_unconfirmed "no unconfirmed tx older than 30 min" ""
    else
        local oldest
        oldest=$(pg_query "SELECT now() - min(created_at) FROM evm.txes WHERE state='unconfirmed';")
        emit FAIL txm.stuck_unconfirmed "$old_unconfirmed unconfirmed tx older than 30 min  (oldest: $oldest)" \
             "Probably stuck due to insufficient gas, missing auth, or RPC issues. Run with --fix to wipe."
    fi

    # In-progress hangs
    local old_in_prog
    old_in_prog=$(pg_query "SELECT count(*) FROM evm.txes WHERE state='in_progress' AND created_at < now() - interval '2 minutes';")
    if [ "${old_in_prog:-0}" = "0" ]; then
        emit PASS txm.stuck_in_progress "no in_progress tx hanging" ""
    else
        emit FAIL txm.stuck_in_progress "$old_in_prog in_progress tx > 2 min" \
             "TXM broadcaster stuck. Restart chainlink container or wipe queue via --fix."
    fi

    # Recent fatal errors
    local recent_fatal
    recent_fatal=$(pg_query "SELECT count(*) FROM evm.txes WHERE state='fatal_error' AND created_at > now() - interval '1 hour';")
    if [ "${recent_fatal:-0}" = "0" ]; then
        emit PASS txm.fatal_errors_recent "no fatal_error tx in last hour" ""
    else
        local err_sample
        # A transaction's error can quote the RPC URL it was sent to.
        err_sample=$(pg_query "SELECT DISTINCT error FROM evm.txes WHERE state='fatal_error' AND created_at > now() - interval '1 hour';" | redact_log | head -3 | tr '\n' ';')
        emit FAIL txm.fatal_errors_recent "$recent_fatal fatal_error tx in last hour  ($err_sample)" \
             "If 'could not get receipt': stale signed txes won nonce races. Restart chainlink + retest."
    fi

    # Local vs chain nonce
    local max_local on_chain
    max_local=$(pg_query "SELECT COALESCE(max(nonce), -1) FROM evm.txes WHERE nonce IS NOT NULL;")
    local nonce_hex on_chain_dec
    nonce_hex=$(rpc_call eth_getTransactionCount "[\"$NODE_ADDRESS\",\"latest\"]")
    if [ -n "$nonce_hex" ] && [ "$max_local" != "" ]; then
        on_chain_dec=$(hex2dec "$nonce_hex")
        local next_chain=$on_chain_dec
        local next_local=$((max_local + 1))
        if [ "$max_local" = "-1" ]; then
            emit INFO txm.local_nonce_vs_chain "no local nonces yet; chain=$on_chain_dec" ""
        elif [ "$next_local" = "$next_chain" ]; then
            emit PASS txm.local_nonce_vs_chain "local=$next_local chain=$next_chain (in sync)" ""
        elif [ "$next_local" -lt "$next_chain" ]; then
            local diff=$((next_chain - next_local))
            if [ "$diff" -ge 5 ]; then
                emit FAIL txm.local_nonce_vs_chain "chainlink lagging chain by $diff nonces (local=$next_local chain=$next_chain)" \
                     "Foreign signing detected. Restart chainlink so it re-queries on-chain nonce."
            else
                emit WARN txm.local_nonce_vs_chain "chainlink lagging chain by $diff (local=$next_local chain=$next_chain)" ""
            fi
        else
            emit WARN txm.local_nonce_vs_chain "local nonce ($next_local) > chain ($next_chain) — unexpected" \
                 "Likely chainlink-internal accounting drift. Restart chainlink container."
        fi
    fi

    # Recent CRIT lines in chainlink container logs.
    # `--since` forces a linear scan of the json log file which is unbearably
    # slow on installs with many GB of log; `--tail N` uses seek-to-end and
    # returns in milliseconds. 20000 lines typically covers minutes-to-hours
    # of recent activity depending on log volume.
    #
    # We attribute findings by RECENCY: a line is "recent" if its ISO-8601
    # timestamp is within `RECENCY_HOURS` of now. Total counts that are all
    # stale just downgrade to INFO (they'll scroll out of the rolling window
    # on their own), while recent occurrences are FAIL.
    #
    # Both streams go to the file, through redact_log: Chainlink logs to stderr, with its
    # RPC URLs (and the provider keys in them) whole. This read `2>&1 > file`, which sent
    # stderr, every line of it, to the doctor's own output: the 2026-11-07 canary upgrade
    # printed RPC keys into its terminal and its log that way (#126).
    local cl_log_tmp
    cl_log_tmp=$(mktemp)
    if timeout 15 docker logs chainlink --tail 20000 2>&1 | redact_log > "$cl_log_tmp"; then
        local line_count first_ts last_ts
        line_count=$(wc -l < "$cl_log_tmp" 2>/dev/null || echo 0)
        first_ts=$(grep -oE '^2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z' "$cl_log_tmp" | head -1)
        last_ts=$(grep -oE '^2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z'  "$cl_log_tmp" | tail -1)
        local window="last $line_count lines"
        [ -n "$first_ts" ] && [ -n "$last_ts" ] && window="$window ($first_ts → $last_ts)"

        local recency_hours=1
        local cutoff
        cutoff=$(date -u -d "$recency_hours hour ago" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null)

        # Helper: classify a chainlink-log pattern by recency, emit appropriately.
        # Args: pattern_id, grep_pattern, severity_when_recent, hint
        _classify_chainlink_pattern() {
            local pid="$1" pat="$2" sev_when_recent="$3" hint="$4"
            local total recent
            total=$(grep -cE "$pat" "$cl_log_tmp" 2>/dev/null || true)
            total=${total:-0}
            if [ "$total" = "0" ]; then
                emit PASS "$pid" "no occurrences in $window"
                return
            fi
            # Count occurrences whose ISO-8601 timestamp is >= cutoff (string comparison works on ISO-8601).
            # Pre-filter with grep -F when the pattern is fixed-string (avoids
            # awk warnings about backslashed regex chars in shell-supplied vars).
            if [ -n "$cutoff" ]; then
                recent=$(grep -E "$pat" "$cl_log_tmp" 2>/dev/null \
                         | awk -v c="$cutoff" '
                            $0 ~ /^2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z/ {
                                if (substr($0,1,20) >= c) n++
                            }
                            END { print n+0 }
                        ')
            else
                recent="$total"
            fi
            if [ "${recent:-0}" -gt 0 ]; then
                emit "$sev_when_recent" "$pid" "$recent occurrence(s) in last ${recency_hours}h  ($total total in $window)" "$hint"
            else
                emit INFO "$pid" "$total stale occurrence(s) in $window; none in last ${recency_hours}h" \
                     "Will scroll out of the rolling window over time. No action needed unless they recur."
            fi
        }

        _classify_chainlink_pattern txm.crit_lines_recent '\[CRIT\]' FAIL \
            "Inspect: docker logs chainlink --tail 20000 | grep CRIT | tail -10"
        _classify_chainlink_pattern txm.invalid_params_recent 'Invalid params' FAIL \
            "Usually means tx has insufficient gas budget OR sender has 0 ETH. Check chain.node_balance."
        _classify_chainlink_pattern txm.rpc_out_of_sync 'RPC endpoint detected out of sync' WARN \
            "Infura's WebSocket dropped behind. If recurrent, add a second RPC endpoint for failover."
        # July 2026 incident: RPC pool at 0 live nodes disables tx broadcast entirely
        # (commit txs miss their round deadline). CRIT because fulfillment is dead
        # while this condition holds, even though every service looks 'up'.
        _classify_chainlink_pattern txm.no_live_rpc_nodes 'No live RPC nodes available' CRIT "$(no_live_rpc_hint)"
    else
        emit WARN txm.log_scrape "could not read chainlink logs within 15s" \
             "Container may be busy or log volume excessive. Check svc.log_size."
    fi
    rm -f "$cl_log_tmp"
}

check_external_adapter() {
    section_header "EXTERNAL ADAPTER"

    # Self-reported version (GET /version). The same block is embedded in every
    # justification the EA uploads to IPFS, so this is what remote observers see.
    local ver_json
    ver_json=$(curl -fsS --max-time 5 http://localhost:8080/version 2>/dev/null)
    if [ -n "$ver_json" ]; then
        local ver_line
        ver_line=$(printf '%s' "$ver_json" | python3 -c '
import sys, json
v = json.load(sys.stdin)
# %-formatting, not an f-string: backslash-escaped quotes inside an f-string
# expression are a SyntaxError before Python 3.12, and nodes ship 3.8 / 3.10.
print("release=%s adapter=%s ai-node=%s verdikta-common=%s" % (v.get("release") or "unstamped", v.get("adapter"), v.get("aiNode"), v.get("verdiktaCommon")))' 2>/dev/null)
        if [ -n "$ver_line" ]; then
            emit INFO ea.version "$ver_line" ""
        else
            emit WARN ea.version "/version responded but could not be parsed" ""
        fi
    else
        emit INFO ea.version "/version endpoint not available (EA not running, or pre-versioning build)" \
             "Upgrade with installer/bin/upgrade-arbiter.sh to enable version self-reporting."
    fi

    # Release stamp written by install/upgrade scripts
    if [ -f "$INSTALL_DIR/VERSION" ]; then
        emit INFO ea.release_stamp "$(cat "$INSTALL_DIR/VERSION")" "$INSTALL_DIR/VERSION"
    else
        emit INFO ea.release_stamp "no VERSION stamp (pre-versioning install)" \
             "Created automatically by the next install.sh / upgrade-arbiter.sh run."
    fi

    # commitStore mode.
    # A v2 commit can only be revealed with the salt and result kept at commit
    # time; an adapter that loses them (restart, upgrade) fails every pending
    # reveal, and the keeper blocks, then bans, for failed reveals. Current code
    # keeps one file per commit in COMMIT_STORE_DIR (default
    # <install>/commit-store). Older code had a USE_FILE flag, false by default
    # (RAM only): upgrade.
    local cs_file="$INSTALL_DIR/external-adapter/src/services/commitStore.js"
    local cs_dir
    cs_dir=$(grep -E '^COMMIT_STORE_DIR=' "$INSTALL_DIR/external-adapter/.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d "\"'")
    cs_dir="${cs_dir:-$INSTALL_DIR/commit-store}"
    if [ -f "$cs_file" ]; then
        if grep -q 'COMMIT_STORE_DIR' "$cs_file"; then
            emit PASS ea.commit_store_mode "commits are kept on disk (one file per commit) across EA restarts" "$cs_dir"
        elif grep -qE '^const[[:space:]]+USE_FILE[[:space:]]*=[[:space:]]*false' "$cs_file"; then
            emit WARN ea.commit_store_mode "commits are RAM-only (USE_FILE=false): an EA restart between a commit and its reveal loses the reveal" \
                 "With the v2 dispatcher each lost reveal is a failed reveal (a 24-hour block, a ban on repeats). Upgrade the arbiter (upgrade-arbiter.sh): current code keeps commits in $cs_dir."
        else
            emit WARN ea.commit_store_mode "older commitStore.js (single JSON file): upgrade for the per-commit, fsynced store" "$cs_file"
        fi
    else
        emit WARN ea.commit_store_mode "commitStore.js not found at expected path" "$cs_file"
    fi

    # commit store state
    if [ -d "$cs_dir" ]; then
        local entries stale_count cs_mode
        read -r entries stale_count < <(python3 -c '
import json, os, sys, time
d = sys.argv[1]; now = time.time() * 1000; n = stale = 0
for name in os.listdir(d):
    if not name.endswith(".json"): continue
    n += 1
    try:
        e = json.load(open(os.path.join(d, name)))
        exp = e.get("expiresAt")
        if not isinstance(exp, (int, float)): stale += 1
        elif exp <= now: stale += 1
    except Exception:
        stale += 1
print(n, stale)' "$cs_dir" 2>/dev/null || echo "? 0")
        emit INFO ea.commit_db "$entries commit record(s)" "$cs_dir"
        cs_mode=$(stat -c %a "$cs_dir" 2>/dev/null || echo "?")
        if [ "$cs_mode" != "700" ]; then
            emit WARN ea.commit_db_mode "commit store directory is mode $cs_mode (expected 700): unrevealed salts and results are secret" \
                 "chmod 700 $cs_dir; chmod 600 $cs_dir/*.json"
        fi
        if [ "$stale_count" != "0" ]; then
            emit WARN ea.commit_db_stale "$stale_count expired or unreadable commit record(s)" \
                 "Expired records are removed by the EA every 15 minutes; one that stays is unreadable: inspect, then remove it."
        fi
    else
        emit INFO ea.commit_db "commit store not created yet" "$cs_dir (created when the EA starts)"
    fi

    # Pinata IPFS pinning key sanity.
    # The EA loads IPFS_PINNING_KEY via dotenv from external-adapter/.env at
    # startup, then uses it as a Bearer token against api.pinata.cloud — so
    # the value MUST be a JWT (3 dot-separated segments, starts with `eyJ`).
    # Validate format here; a live Pinata round-trip is reserved for the
    # rotation tool (it's an external dependency we don't want to depend on
    # in the read-only doctor pass).
    local ea_env="$INSTALL_DIR/external-adapter/.env"
    if [ -f "$ea_env" ]; then
        local pinata_key
        pinata_key=$(grep -E '^IPFS_PINNING_KEY=' "$ea_env" | head -1 | cut -d= -f2-)
        # Strip optional surrounding quotes
        pinata_key="${pinata_key%\"}"
        pinata_key="${pinata_key#\"}"
        pinata_key="${pinata_key%\'}"
        pinata_key="${pinata_key#\'}"
        if [ -z "$pinata_key" ]; then
            emit FAIL ea.pinata_key_format "IPFS_PINNING_KEY not set in external-adapter/.env" \
                 "Run $INSTALL_DIR/update-pinata-key.sh to provision the Pinata JWT (IPFS uploads will 401 until this is set)."
        else
            local segs="${pinata_key//[^.]/}"
            segs=${#segs}
            segs=$((segs + 1))
            local prefix3="${pinata_key:0:3}"
            local klen=${#pinata_key}
            if [ "$prefix3" = "eyJ" ] && [ "$segs" = "3" ] && [ "$klen" -ge 200 ]; then
                emit PASS ea.pinata_key_format "JWT-shaped (len=$klen, 3 segments, eyJ prefix)"
            elif [ "$prefix3" = "eyJ" ] && [ "$segs" = "3" ]; then
                emit WARN ea.pinata_key_format "JWT-shaped but suspiciously short (len=$klen)" \
                     "Real Pinata JWTs are usually 400-800 chars; verify you copied the entire token."
            else
                emit FAIL ea.pinata_key_format "value in IPFS_PINNING_KEY is not a JWT (len=$klen, segments=$segs, prefix=$prefix3...)" \
                     "Replace with the JWT from https://app.pinata.cloud/developers/api-keys (NOT the 'API Key' field — that's a different shorter value). Use $INSTALL_DIR/update-pinata-key.sh to apply."
            fi
        fi
    else
        emit WARN ea.pinata_key "external-adapter/.env not found" "$ea_env"
    fi

    # Recent EA activity
    local latest_ea_log
    latest_ea_log=$(ls -t "$INSTALL_DIR/external-adapter/logs/"adapter_*.log 2>/dev/null | head -1)
    if [ -n "$latest_ea_log" ]; then
        local commits reveals_hit reveals_miss errs
        commits=$(safe_grep_count 'COMMIT saved hash=' "$latest_ea_log")
        reveals_hit=$(safe_grep_count 'REVEAL hit' "$latest_ea_log")
        reveals_miss=$(safe_grep_count 'REVEAL miss' "$latest_ea_log")
        errs=$(safe_grep_count '"level":"error"' "$latest_ea_log")
        emit INFO ea.recent_activity "current log: commits=$commits reveals_hit=$reveals_hit reveals_miss=$reveals_miss errors=$errs" "$(basename "$latest_ea_log")"
        # #69: one dispatcher request fans out to several jobs; the EA shares one
        # download per CID and reuses it briefly. Non-zero counts mean it is working.
        local fetch_inflight fetch_hits
        fetch_inflight=$(safe_grep_count 'IPFS fetch reused in-flight' "$latest_ea_log")
        fetch_hits=$(safe_grep_count 'IPFS fetch cache hit' "$latest_ea_log")
        emit INFO ea.fetch_reuse "current log: in_flight_reuses=$fetch_inflight cache_hits=$fetch_hits" "$(basename "$latest_ea_log")"
        if [ "${reveals_miss:-0}" -gt 0 ]; then
            emit WARN ea.recent_reveal_miss "$reveals_miss REVEAL miss(es) in current EA log" \
                 "Usually means the commit was lost (an older RAM-only commitStore and an EA restart) or is past its 3-day retention; see ea.commit_store_mode."
        else
            emit PASS ea.recent_reveal_miss "no REVEAL misses in current log" ""
        fi
        # Pinata upload failures — symptom of bad/missing JWT or unreachable Pinata.
        local pinata_auth_fail pinata_other_fail
        pinata_auth_fail=$(safe_grep_count 'INVALID_CREDENTIALS|"status":401' "$latest_ea_log")
        pinata_other_fail=$(safe_grep_count 'Upload failed: Authentication|Upload failed: Server error|Upload failed: Bad request' "$latest_ea_log")
        if [ "${pinata_auth_fail:-0}" = "0" ] && [ "${pinata_other_fail:-0}" = "0" ]; then
            emit PASS ea.recent_pinata_errors "no Pinata upload failures in current log" ""
        elif [ "${pinata_auth_fail:-0}" -gt 0 ]; then
            emit FAIL ea.recent_pinata_errors "$pinata_auth_fail Pinata 401/INVALID_CREDENTIALS line(s) in current EA log" \
                 "Run $INSTALL_DIR/update-pinata-key.sh to rotate the JWT, then restart the EA."
        else
            emit WARN ea.recent_pinata_errors "$pinata_other_fail Pinata upload failure(s) (non-auth) in current EA log" \
                 "Inspect: grep -E 'Upload failed|status\":[45]' $latest_ea_log | tail -5"
        fi
    else
        emit WARN ea.recent_activity "no EA log files found in $INSTALL_DIR/external-adapter/logs" \
             "Verify EA was started via start.sh (which redirects to logs/)"
    fi
}

# A model provider that refuses this node's key (HTTP 401 / 403) fails its juror on every
# request, while the node keeps answering with the rest of the panel: with a two-model
# panel that is one model's verdict under the arbiter's name. One arbiter judged bounty
# 398 that way (OpenAI 401, 2026-11-20) with every other check green. The AI Node writes
# one fixed line per refusal, PROVIDER_AUTH_FAILED: provider=... (rank-and-justify/route.ts);
# this reads the log, calls no provider and prints none of the log's own text.
# A provider that answered after its last refusal (the key was replaced) is not reported.
check_ai_provider_auth() {
    local ai_log="$1" lines=5000 failing
    [ -n "$ai_log" ] && [ -r "$ai_log" ] || return 0
    failing=$(tail -"$lines" "$ai_log" 2>/dev/null | awk '
        /PROVIDER_AUTH_FAILED: / {
            p = ""; st = "unknown"
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^provider=/)    p  = tolower(substr($i, 10))
                if ($i ~ /^http_status=/) st = substr($i, 13)
            }
            if (p ~ /^[a-z0-9._-]+$/ && st ~ /^[a-z0-9]+$/) { last[p] = NR; count[p]++; status[p] = st }
            next
        }
        /MODEL_SUCCESS: |JUSTIFIER_API_RESPONSE: / { okn++; okline[okn] = tolower($0); oknr[okn] = NR }
        END {
            for (p in last) {
                answered = 0
                for (i = okn; i >= 1 && oknr[i] > last[p]; i--) {
                    if (index(okline[i], "model_success: " p "-") || index(okline[i], "justifier_api_response: " p "-")) { answered = 1; break }
                }
                if (!answered) printf "%s %d %s\n", p, count[p], status[p]
            }
        }' | sort)
    if [ -z "$failing" ]; then
        emit PASS ai.provider_auth "no model provider refused this node's API key in the last $lines log lines" ""
        return 0
    fi
    local provider count status
    while read -r provider count status; do
        [ -n "$provider" ] || continue
        emit FAIL ai.provider_auth "$provider refused this node's API key (HTTP $status) $count time(s) in the last $lines log lines and has not answered since" \
             "Its jurors fail on every request and the node answers with the rest of the panel. Check that provider's key in $INSTALL_DIR/ai-node/.env.local (revoked, rotated, or the account stopped), then restart the AI Node."
    done <<< "$failing"
}

# _justifier_retired Provider:model -> 0 when this release knows the model as retired by its
# provider (justifier-models.json, in the install's root or installer/util), with
# JUSTIFIER_RETIRED_SINCE and JUSTIFIER_RETIRED_USE set. 1 when it does not, and when the list or
# python3 is not there: no list is no finding.
_justifier_retired() {
    local tool="" cand out
    JUSTIFIER_RETIRED_SINCE=""; JUSTIFIER_RETIRED_USE=""
    for cand in "$INSTALL_DIR/justifier-models.py" "$INSTALL_DIR/installer/util/justifier-models.py"; do
        if [ -f "$cand" ] && [ -f "${cand%.py}.json" ]; then tool="$cand"; break; fi
    done
    [ -n "$tool" ] || return 1
    out=$(python3 "$tool" retired "$1" 2>/dev/null) || return 1
    JUSTIFIER_RETIRED_SINCE=$(printf '%s' "$out" | cut -f1)
    JUSTIFIER_RETIRED_USE=$(printf '%s' "$out" | cut -f2)
    return 0
}

check_ai_node() {
    section_header "AI NODE"

    if ! port_listening 3000; then
        # Don't emit a duplicate WARN here — svc.ai_node above already FAILed.
        emit INFO ai.skipped "AI Node not running — see svc.ai_node above" ""
        return
    fi

    local health
    health=$(curl -fsS --max-time 5 http://localhost:3000/api/health 2>/dev/null)
    if [ -z "$health" ]; then
        emit FAIL ai.health "/api/health did not respond" "Restart ai-node"
        return
    fi
    local ok mode openrouter
    ok=$(printf '%s' "$health" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("status",""))' 2>/dev/null)
    mode=$(printf '%s' "$health" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("ai_gateway",{}).get("mode",""))' 2>/dev/null)
    openrouter=$(printf '%s' "$health" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("ai_gateway",{}).get("openrouterConfigured",""))' 2>/dev/null)

    if [ "$ok" = "ok" ]; then
        emit PASS ai.health "/api/health = ok  (gateway=$mode, openrouter=$openrouter)" ""
    else
        emit WARN ai.health "/api/health returned status='$ok'" ""
    fi

    # JUSTIFIER_MODEL sanity. Format is Provider:model-name; common foot-gun
    # is picking an Ollama model on a host where Ollama isn't running (every
    # reveal then fails to produce a final justification).
    local ai_env_local="$INSTALL_DIR/ai-node/.env.local"
    if [ -f "$ai_env_local" ]; then
        local justifier
        justifier=$(grep -E '^JUSTIFIER_MODEL=' "$ai_env_local" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
        if [ -z "$justifier" ]; then
            emit FAIL ai.justifier_model "JUSTIFIER_MODEL not set in ai-node/.env.local" \
                 "Run $INSTALL_DIR/update-justifier-model.sh to set it (it lists the models this release offers)."
        elif [[ "$justifier" != *:* ]]; then
            emit FAIL ai.justifier_model "JUSTIFIER_MODEL='$justifier' is malformed (missing ':')" \
                 "Format must be Provider:model-name. Run $INSTALL_DIR/update-justifier-model.sh."
        elif _justifier_retired "$justifier"; then
            # Known to this release as retired by its provider (justifier-models.json). No model is
            # called: whether a provider answers for any other model is justifier-check.sh's question.
            emit FAIL ai.justifier_model "JUSTIFIER_MODEL=$justifier was retired by its provider (since ${JUSTIFIER_RETIRED_SINCE:-?}): no justification is written and every code-review claim fails" \
                 "Run $INSTALL_DIR/update-justifier-model.sh --model \"${JUSTIFIER_RETIRED_USE:-Provider:model}\"${JUSTIFIER_RETIRED_USE:+ (the replacement this release offers)}."
        else
            local _prov_lc
            _prov_lc=$(printf '%s' "${justifier%%:*}" | tr '[:upper:]' '[:lower:]')
            case "$_prov_lc" in
                openai|anthropic|xai|grok|hyperbolic|"hyperbolic api")
                    emit PASS ai.justifier_model "JUSTIFIER_MODEL=$justifier  (routable via native key or OpenRouter; whether the provider answers for it: $INSTALL_DIR/justifier-check.sh)" ""
                    ;;
                ollama|open-source)
                    # Ollama is local-only; check the daemon
                    if curl -fsS --max-time 3 http://localhost:11434/api/tags >/dev/null 2>&1; then
                        local _model="${justifier#*:}"
                        if curl -fsS --max-time 3 http://localhost:11434/api/tags 2>/dev/null \
                            | grep -q "\"name\":\"$_model\""; then
                            emit PASS ai.justifier_model "JUSTIFIER_MODEL=$justifier  (Ollama up, model pulled)" ""
                        else
                            emit FAIL ai.justifier_model "JUSTIFIER_MODEL=$justifier  Ollama running but '$_model' is NOT pulled" \
                                 "Run 'ollama pull $_model' or switch class via $INSTALL_DIR/update-justifier-model.sh."
                        fi
                    else
                        emit FAIL ai.justifier_model "JUSTIFIER_MODEL=$justifier  but Ollama daemon NOT reachable at :11434" \
                             "Ollama is local-only — start it + pull the model, OR switch to a non-Ollama class via $INSTALL_DIR/update-justifier-model.sh (it lists the models this release offers)."
                    fi
                    ;;
                *)
                    emit FAIL ai.justifier_model "JUSTIFIER_MODEL=$justifier  unknown provider class '${justifier%%:*}'" \
                         "Accepted: OpenAI, Anthropic, xAI, Hyperbolic, Open-source/Ollama. Run $INSTALL_DIR/update-justifier-model.sh."
                    ;;
            esac
        fi
    fi

    # Recent error count.
    # Be conservative about what counts as a "real" AI Node error: Next.js logs
    # many bot-scanner-induced 404s as `Error: Failed to find Server Action`,
    # and we don't want those to obscure actual service failures. We match
    # only patterns that indicate genuine runtime trouble.
    local ai_log
    ai_log=$(ls -t "$INSTALL_DIR/ai-node/logs/"ai-node_*.log 2>/dev/null | head -1)
    if [ -n "$ai_log" ]; then
        # Real-error signals (each line is a separate regex alternative).
        # Tail the last 5000 lines first so 2-month-old log files don't
        # dominate the count.
        local errs
        errs=$(tail -5000 "$ai_log" 2>/dev/null \
               | grep -cE '"level":"error"|unhandledRejection|EADDRINUSE|OPENAI_API.*missing|ANTHROPIC_API.*missing|XAI_API.*missing|Cannot find module' \
               2>/dev/null || true)
        errs=${errs:-0}
        if [ "$errs" -lt 5 ]; then
            emit PASS ai.recent_errors "$errs real error line(s) in last 5000 log lines" ""
        elif [ "$errs" -lt 50 ]; then
            emit WARN ai.recent_errors "$errs real error line(s) in last 5000 log lines" \
                 "Inspect: tail $ai_log"
        else
            emit FAIL ai.recent_errors "$errs real error line(s) in last 5000 log lines" \
                 "Inspect: tail $ai_log"
        fi
        check_ai_provider_auth "$ai_log"
    fi
}

############################################
# Fix mode
############################################
# The code-review sandbox (node A8; design §16): svc.code_runner, sandbox.runsc, sandbox.disk,
# sandbox.conformance, sandbox.trust, sandbox.registry. code-review-check.js reads the JSON and
# the token (never in argv), and says what it found, one finding a line.
# And on a code-class node, ai.code_jurors (node A14): whether the AI Node can serve every juror
# of the code-standard panels its installed @verdikta/common names, with a native key or the
# OpenRouter route its gateway would use (Gemini has no native class: OpenRouter only). It reads
# the AI Node's env files, as Next does, and the panels, and nothing else: no model call, no key
# tried, no log read.
check_code_review() {
    section_header "Code review sandbox and jurors"
    local helper="$INSTALL_DIR/code-review-check.js" out sev id msg hint
    if [ ! -f "$helper" ]; then
        emit INFO sandbox.skipped "code-review-check.js is not installed (upgrade-arbiter.sh deploys it)" ""
        return 0
    fi
    # Node.js was loaded once, before the first check (load_doctor_node).
    if ! node --version >/dev/null 2>&1; then
        emit WARN sandbox.skipped "not checked: Node.js is not available in this shell, so svc.code_runner, sandbox.runsc, sandbox.disk, sandbox.conformance, sandbox.trust, sandbox.registry and ai.code_jurors did not run" \
             "Load Node.js and run the doctor again (with nvm: . ~/.nvm/nvm.sh)."
        return 0
    fi
    out=$(node "$helper" doctor --install-dir "$INSTALL_DIR" 2>/dev/null)
    while IFS=$'\t' read -r sev id msg hint; do
        [ -n "$id" ] && emit "$sev" "$id" "$msg" "$hint"
    done <<< "$out"
}

prompt_yes_no() {
    local prompt="$1"
    if [ "$ASSUME_YES" = "1" ]; then
        echo "  ${prompt} [y/N]: y  (auto-confirmed via --yes)"
        return 0
    fi
    [ -t 0 ] || { echo "  (no TTY — refusing material action; re-run with --yes to auto-confirm)"; return 1; }
    local ans
    read -r -p "  ${prompt} [y/N]: " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

run_fix_mode() {
    section_header "FIX MODE — interactive remediation"
    echo "  Each material command requires y/N confirmation."

    # Walk findings file
    if [ ! -s "$FINDINGS_FILE" ]; then
        echo "  Nothing to fix."
        return
    fi

    while IFS=$'\t' read -r sev id label detail hint; do
        case "$sev" in
            FAIL|CRIT) ;;
            *) continue ;;
        esac
        echo
        echo -e "  ${C_YELLOW}${sev}${C_NC}  ${C_BOLD}${id}${C_NC}  ${detail}"
        [ -n "$hint" ] && echo -e "        ${C_DIM}hint:${C_NC} ${hint}"

        case "$id" in
            chain.node_balance_zero|chain.node_balance)
                local fund_script="$INSTALL_DIR/fund-chainlink-keys.sh"
                if [ "${NO_SPEND:-0}" = "1" ]; then
                    # --yes would otherwise send 0.01 ETH from the deployment wallet (#45).
                    echo "  (skipped: this repair spends ETH from the deployment wallet and --no-spend is set — fund the node keys yourself: $fund_script --amount <eth>)"
                elif [ -x "$fund_script" ]; then
                    if prompt_yes_no "Run '$fund_script --amount 0.001' to fund node key?"; then
                        "$fund_script" --amount 0.001
                    fi
                else
                    echo "  (no fund-chainlink-keys.sh found at $fund_script — manual step required)"
                fi
                ;;
            chain.is_authorized|chain.authorized_senders_list)
                local setauth="$INSTALL_DIR/arbiter-operator/setAuthorizedSenders-dynamic.sh"
                if [ -x "$setauth" ]; then
                    if prompt_yes_no "Run '$setauth' to authorize the node key on the operator?"; then
                        (cd "$INSTALL_DIR/arbiter-operator" && ./setAuthorizedSenders-dynamic.sh)
                    fi
                else
                    echo "  (no setAuthorizedSenders-dynamic.sh found — manual step required)"
                fi
                ;;
            cfg.node_addr_keys)
                # The jobs run on the KEY_n keys; NODE_ADDRESS is only the pointer the
                # on-chain checks read. Older reconfigures re-numbered the keys and left
                # it behind (#43). No funds or registrations move.
                if [[ "${KEY_1_ADDRESS:-}" =~ ^0x[0-9a-fA-F]{40}$ ]] && [ -f "$CONTRACTS_FILE" ]; then
                    if prompt_yes_no "Set NODE_ADDRESS to KEY_1_ADDRESS ($KEY_1_ADDRESS) in $CONTRACTS_FILE? (a backup copy is kept)"; then
                        local contracts_backup="${CONTRACTS_FILE}.backup.$(date +%Y%m%d-%H%M%S)"
                        local contracts_tmp
                        cp -p "$CONTRACTS_FILE" "$contracts_backup" && contracts_tmp=$(mktemp) \
                            && grep -vE '^NODE_ADDRESS=' "$CONTRACTS_FILE" > "$contracts_tmp" \
                            && echo "NODE_ADDRESS=\"$KEY_1_ADDRESS\"" >> "$contracts_tmp" \
                            && cat "$contracts_tmp" > "$CONTRACTS_FILE" \
                            && echo "  NODE_ADDRESS set to $KEY_1_ADDRESS (backup: $contracts_backup)." \
                            || echo "  could not rewrite $CONTRACTS_FILE — manual step required"
                        rm -f "${contracts_tmp:-}"
                    fi
                else
                    echo "  (KEY_1_ADDRESS is not a valid address — manual step required)"
                fi
                ;;
            ea.commit_store_mode)
                echo "  Upgrade the arbiter (upgrade-arbiter.sh): current code keeps commits on disk."
                ;;
            txm.no_live_rpc_nodes)
                local finality_tool="$INSTALL_DIR/apply-chainlink-finality-tolerance.sh"
                if [ "${CL_FINALITY_RC:-}" = "1" ] && [ -x "$finality_tool" ]; then
                    if prompt_yes_no "Run '$finality_tool --apply' (adds the two finality settings, backs up config.toml, restarts Chainlink)?"; then
                        "$finality_tool" --apply
                    fi
                elif [ "${CL_FINALITY_RC:-}" = "0" ]; then
                    echo "  (finality settings are in place — the RPC endpoints need attention: $INSTALL_DIR/update-rpc-endpoints.sh)"
                else
                    echo "  (finality settings could not be checked — see cfg.chainlink_finality above)"
                fi
                ;;
            txm.stuck_unconfirmed|txm.stuck_in_progress|txm.local_nonce_vs_chain)
                cat <<'PROMPT'
  Recommended remediation:
    1) docker stop chainlink
    2) wipe ALL non-final state from evm.txes / evm.tx_attempts
    3) docker start chainlink
  This abandons stale fulfillment attempts (their on-chain requests are
  likely expired already). Final/confirmed txes are preserved.
PROMPT
                if prompt_yes_no "Proceed with stop → wipe → start?"; then
                    docker stop chainlink
                    docker exec cl-postgres psql -U postgres -d postgres -v ON_ERROR_STOP=1 -c "
                      BEGIN;
                      DELETE FROM evm.tx_attempts
                       WHERE eth_tx_id IN (SELECT id FROM evm.txes
                                           WHERE state IN ('unconfirmed','in_progress','unstarted','fatal_error'));
                      DELETE FROM evm.txes
                       WHERE state IN ('unconfirmed','in_progress','unstarted','fatal_error');
                      COMMIT;"
                    docker start chainlink
                    echo "  Wipe complete. chainlink will re-sync nonce on startup."
                fi
                ;;
            *)
                echo "  (no automated fix available; address manually using hint above)"
                ;;
        esac
    done < "$FINDINGS_FILE"
}

############################################
# Collect mode
############################################
run_collect_mode() {
    section_header "COLLECT MODE"
    local stage
    stage=$(mktemp -d)
    trap 'rm -rf "$stage"' RETURN
    mkdir -p "$stage/arbiter-diag"
    local out="$stage/arbiter-diag"
    # Every file below is written through redact_log: the bundle is made to be shared.

    # 1) Doctor report (this run's findings, as text and JSON)
    {
        echo "Verdikta Arbiter Doctor — collected at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "INSTALL_DIR=$INSTALL_DIR"
        echo "NETWORK=$DEPLOYMENT_NETWORK"
        echo ""
        echo "=== Findings ==="
        column -t -s $'\t' < "$FINDINGS_FILE" 2>/dev/null || cat "$FINDINGS_FILE"
    } | redact_log > "$out/doctor-report.txt"

    # 2) Sanitized configuration: .contracts holds addresses and job ids, no secrets;
    #    .env holds PRIVATE_KEY, API keys and the RPC URLs with their providers' keys.
    [ -f "$CONTRACTS_FILE" ] && redact_log < "$CONTRACTS_FILE" > "$out/contracts.snapshot"
    if [ -f "$ENV_FILE" ]; then
        sed -E '
            s/^(PRIVATE_KEY=).*/\1<REDACTED>/i;
            s/^(.*API_KEY=).*/\1<REDACTED>/i;
            s/^(.*SECRET.*=).*/\1<REDACTED>/i;
            s/^(IPFS_PINNING_KEY=).*/\1<REDACTED>/i
        ' "$ENV_FILE" | redact_log > "$out/env.sanitized"
    fi

    # 3) Component logs (tail N lines of latest). Chainlink's go to stderr: both streams.
    mkdir -p "$out/logs"
    local ea_log ai_log
    ea_log=$(ls -t "$INSTALL_DIR/external-adapter/logs/"adapter_*.log 2>/dev/null | head -1)
    ai_log=$(ls -t "$INSTALL_DIR/ai-node/logs/"ai-node_*.log 2>/dev/null | head -1)
    [ -n "$ea_log" ] && tail -5000 "$ea_log" | redact_log > "$out/logs/adapter.log.tail"
    [ -n "$ai_log" ] && tail -5000 "$ai_log" | redact_log > "$out/logs/ai-node.log.tail"
    timeout 20 docker logs chainlink --tail 5000 2>&1 | redact_log > "$out/logs/chainlink.log.tail" || true

    # 4) chainlink DB snapshot (sanitized — drop bodies of signed tx blobs; a tx's error
    #    can quote the RPC URL it was sent to)
    mkdir -p "$out/db"
    if pg_available; then
        pg_query "SELECT id, nonce, state, error, created_at FROM evm.txes ORDER BY id;" \
            | redact_log > "$out/db/evm_txes.tsv"
        pg_query "SELECT eth_tx_id, state, broadcast_before_block_num, encode(hash,'hex') AS hash FROM evm.tx_attempts ORDER BY eth_tx_id;" \
            | redact_log > "$out/db/evm_tx_attempts.tsv"
        pg_query "SELECT encode(address,'hex'), evm_chain_id, disabled FROM evm.key_states;" \
            | redact_log > "$out/db/evm_key_states.tsv"
    fi

    # 5) On-chain snapshot
    if [ -n "$RPC_URL" ] && [ -n "$NODE_ADDRESS" ]; then
        {
            echo "block=$(hex2dec "$(rpc_call eth_blockNumber '[]')")"
            echo "balance=$(rpc_call eth_getBalance "[\"$NODE_ADDRESS\",\"latest\"]")"
            echo "nonce_latest=$(rpc_call eth_getTransactionCount "[\"$NODE_ADDRESS\",\"latest\"]")"
            echo "nonce_pending=$(rpc_call eth_getTransactionCount "[\"$NODE_ADDRESS\",\"pending\"]")"
            echo "operator_code_size=$(echo "$(rpc_call eth_getCode "[\"$OPERATOR_ADDR\",\"latest\"]")" | awk '{print (length($0)-2)/2}')"
        } | redact_log > "$out/onchain.txt"
    fi

    # 6) Package
    tar -czf "$COLLECT_OUT" -C "$stage" arbiter-diag
    echo "  bundle written to $COLLECT_OUT  ($(du -h "$COLLECT_OUT" | awk '{print $1}'))"
}

############################################
# Summary
############################################
print_summary() {
    [ "$OUTPUT" = "json" ] && return 0

    local total=$((PASS_COUNT + WARN_COUNT + FAIL_COUNT + CRIT_COUNT))
    local color label
    if   [ "$CRIT_COUNT" -gt 0 ]; then color="$C_RED$C_BOLD"; label="CRITICAL"
    elif [ "$FAIL_COUNT" -gt 0 ]; then color="$C_RED";        label="UNHEALTHY"
    elif [ "$WARN_COUNT" -gt 0 ]; then color="$C_YELLOW";     label="HEALTHY (with warnings)"
    else                                color="$C_GREEN";     label="HEALTHY"
    fi

    if [ "$OUTPUT" = "quiet" ] && [ "$WARN_COUNT" = "0" ] && [ "$FAIL_COUNT" = "0" ] && [ "$CRIT_COUNT" = "0" ]; then
        # quiet + nothing wrong: stay silent
        return 0
    fi

    echo
    echo -e "${color}OVERALL: ${label}${C_NC}  (pass=$PASS_COUNT  warn=$WARN_COUNT  fail=$FAIL_COUNT  crit=$CRIT_COUNT  / $total checks)"
}

############################################
# Main
############################################
FINDINGS_FILE=$(mktemp)

discover_config

# Node.js for the checks that need it: job.template and op.request_authorization
# (job-template.cjs), and the code-review sandbox and juror checks (code-review-check.js). nvm
# puts it on PATH only in a shell that loads it, and a plain ssh session, cron and a boot unit do
# not. Until 2026-12-30 the doctor loaded it late, before the code-review checks only, so the
# job-template check before them found none: the same node showed 48 checks in one shell and 50
# in another, and nothing said why. Loaded here, once, for every check (installer/lib/node-env.sh;
# an install from before that library gets what the code-review check always did). A check that
# still has no Node.js says which checks did not run.
load_doctor_node() {
    local lib="$INSTALL_DIR/installer/lib/node-env.sh"
    if [ -f "$lib" ]; then
        # shellcheck disable=SC1090
        . "$lib"
        load_node_env
        return
    fi
    if ! node --version >/dev/null 2>&1 && [ -s "$HOME/.nvm/nvm.sh" ]; then
        # nvm.sh is written for neither set -e nor set -u; the doctor runs with -u by now.
        set +u
        # shellcheck disable=SC1091
        . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1
        nvm use 20.18.1 >/dev/null 2>&1 || nvm use default >/dev/null 2>&1
        set -u
    fi
    node --version >/dev/null 2>&1 || return 1
}
load_doctor_node || true

# Print run banner (skip when --quiet/--json keeps stdout sparse)
if [ "$OUTPUT" = "human" ]; then
    echo -e "${C_BOLD}========================================${C_NC}"
    echo -e "${C_BOLD}Verdikta Arbiter Doctor${C_NC}"
    echo -e "${C_BOLD}========================================${C_NC}"
    echo "host:     $(hostname)"
    echo "install:  $INSTALL_DIR"
    echo "network:  ${DEPLOYMENT_NETWORK:-?}  (chain $CHAIN_ID)"
    echo "rpc:      ${RPC_URL_SHOWN:-?}"
    echo "node key: ${NODE_ADDRESS:-?}"
    echo "operator: ${OPERATOR_ADDR:-?}"
    echo "time:     $(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi

check_config
check_services
check_onchain
check_chainlink_txm
check_job_template
check_external_adapter
check_ai_node
check_code_review
check_health_calls

print_summary

# Mode-specific tail action
case "$MODE" in
    fix)     run_fix_mode ;;
    collect) run_collect_mode ;;
esac

# Exit code reflects worst severity seen
if   [ "$CRIT_COUNT" -gt 0 ]; then exit 3
elif [ "$FAIL_COUNT" -gt 0 ]; then exit 2
elif [ "$WARN_COUNT" -gt 0 ]; then exit 1
else exit 0
fi
