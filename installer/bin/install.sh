#!/bin/bash

# Verdikta Arbiter Node Installation Script
# Main orchestrator for the installation process

set -e  # Exit on any error

# Script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
INSTALLER_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_DIR="$INSTALLER_DIR/config"
UTIL_DIR="$INSTALLER_DIR/util"

# Color definitions
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Default values
SKIP_TESTS=true
RESUME_REGISTRATION=false
INSTALL_FLAGS="--skip-tests"
ANSWERS_FILE=""
UNATTENDED_REQUESTED=false

# Shared prompt helpers (interactive by default; unattended when VERDIKTA_UNATTENDED=1)
if [ ! -f "$INSTALLER_DIR/lib/prompts.sh" ]; then
    echo "Error: prompts library not found at $INSTALLER_DIR/lib/prompts.sh"
    exit 1
fi
source "$INSTALLER_DIR/lib/prompts.sh"

# Node.js on PATH for this shell and every step it starts (installer/lib/node-env.sh).
if [ ! -f "$INSTALLER_DIR/lib/node-env.sh" ]; then
    echo "Error: Node.js loader not found at $INSTALLER_DIR/lib/node-env.sh"
    exit 1
fi
source "$INSTALLER_DIR/lib/node-env.sh"

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --run-tests|-t)
            SKIP_TESTS=false
            INSTALL_FLAGS=""
            shift
            ;;
        --resume-registration|-r)
            RESUME_REGISTRATION=true
            shift
            ;;
        --answers|-a)
            shift
            [ -z "${1:-}" ] && { echo "--answers requires a file argument"; exit 1; }
            ANSWERS_FILE="$1"
            shift
            ;;
        --unattended)
            UNATTENDED_REQUESTED=true
            shift
            ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo "Main installation script for Verdikta Arbiter Node"
            echo ""
            echo "Options:"
            echo "  --run-tests, -t            Run unit tests during installation (skipped by default)"
            echo "  --resume-registration, -r  Skip all installation steps and resume from oracle registration"
            echo "  --answers, -a FILE         Unattended install: answer every prompt from FILE"
            echo "                             (KEY=value lines; template: installer/config/unattended.env.example)"
            echo "  --unattended               Unattended install answered from VA_* environment variables"
            echo "  --help, -h                 Show this help message"
            echo ""
            echo "Environment Variables:"
            echo "  RUN_TESTS=true      Run unit tests (alternative to --run-tests)"
            echo "  VERDIKTA_UNATTENDED=1  Same as --unattended (VA_* variables answer the prompts)"
            echo ""
            echo "This script orchestrates the complete installation process including:"
            echo "  1. Prerequisites check"
            echo "  2. Environment setup"
            echo "  3. AI Node installation with ClassID Model Pool integration"
            echo "  4. External Adapter installation"
            echo "  5. Docker and PostgreSQL setup"
            echo "  6. Chainlink Node setup"
            echo "  7. Smart Contract deployment"
            echo "  8. Node Jobs and Bridges configuration"
            echo "  9. Oracle registration (optional)"
            echo "  10. Automatic Chainlink key funding (optional)"
            echo ""
            echo "Recovery Options:"
            echo "  If oracle registration failed due to insufficient wVDKA tokens:"
            echo "  1. Acquire sufficient wVDKA tokens in your wallet"
            echo "  2. Run: $0 --resume-registration"
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage information"
            exit 1
            ;;
    esac
done

# Check environment variable as well
if [ "$RUN_TESTS" = "true" ]; then
    SKIP_TESTS=false
    INSTALL_FLAGS=""
fi

# Unattended mode: load the answers file (exported to every sub-script) and
# validate the answers up front so a typo fails here, not 20 minutes in.
if [ -n "$ANSWERS_FILE" ]; then
    load_answers_file "$ANSWERS_FILE"
elif [ "$UNATTENDED_REQUESTED" = "true" ]; then
    export VERDIKTA_UNATTENDED=1
    VERDIKTA_UNATTENDED=1
fi
if unattended_mode; then
    if [ ! -f "$SCRIPT_DIR/validate-answers.sh" ]; then
        echo "Error: validate-answers.sh not found in $SCRIPT_DIR"
        exit 1
    fi
    if ! bash "$SCRIPT_DIR/validate-answers.sh" install; then
        echo -e "${RED}Unattended answers are incomplete or invalid. Nothing was installed.${NC}"
        exit "$UNATTENDED_EXIT_CODE"
    fi
    echo -e "${BLUE}Unattended mode: prompts are answered from VA_* variables.${NC}"
    echo ""
fi

# Banner
echo -e "${BLUE}"
echo "===================================================="
echo "  Verdikta Arbiter Node Installation"
echo "===================================================="
echo -e "${NC}"

if [ "$SKIP_TESTS" = "false" ]; then
    echo -e "${YELLOW}Note: Unit tests will be run during installation${NC}"
    echo ""
fi

# Handle resume registration mode
if [ "$RESUME_REGISTRATION" = "true" ]; then
    echo -e "${YELLOW}Resume Registration Mode: Skipping to oracle registration step...${NC}"
    echo ""
    
    # Verify that installation was previously completed
    if [ ! -f "$INSTALLER_DIR/.env" ] || [ ! -f "$INSTALLER_DIR/.contracts" ]; then
        echo -e "${RED}Error: Cannot resume registration - installation appears incomplete.${NC}"
        echo -e "${RED}Missing required files: .env and/or .contracts${NC}"
        echo -e "${YELLOW}Please run the full installation first without --resume-registration flag.${NC}"
        exit 1
    fi
    
    # Detect if this is recovery from old installer (missing post-installation artifacts)
    if [ ! -d "$INSTALL_DIR" ] || [ ! -f "$INSTALL_DIR/start-arbiter.sh" ]; then
        echo -e "${BLUE}Detected incomplete installation from previous installer version.${NC}"
        echo -e "${BLUE}Will complete all missing post-installation steps after registration.${NC}"
        NEED_POST_INSTALLATION=true
    else
        echo -e "${BLUE}Post-installation artifacts found - will skip redundant steps.${NC}"
        NEED_POST_INSTALLATION=false
    fi
    
    # Skip to registration section
    echo -e "${BLUE}Resuming from oracle registration step...${NC}"
    SKIP_TO_REGISTRATION=true
else
    SKIP_TO_REGISTRATION=false
    NEED_POST_INSTALLATION=true  # Always need post-installation for fresh installs
    
    # Clean up any existing contract information for fresh install
    if [ -f "$INSTALLER_DIR/.contracts" ]; then
        echo -e "${BLUE}Removing existing contract information for fresh installation...${NC}"
        rm -f "$INSTALLER_DIR/.contracts"
    fi
fi

# Function to check if a command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# ask_yes_no / prompt_value / prompt_secret come from installer/lib/prompts.sh

# Skip installation steps if resuming registration
if [ "$SKIP_TO_REGISTRATION" = "false" ]; then

# Check prerequisites
echo -e "${YELLOW}[1/9]${NC} Checking prerequisites..."
if [ ! -f "$UTIL_DIR/check-prerequisites.sh" ]; then
    echo -e "${RED}Error: check-prerequisites.sh not found in $UTIL_DIR${NC}"
    exit 1
fi

bash "$UTIL_DIR/check-prerequisites.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Prerequisites check failed. Please address the issues and try again.${NC}"
    exit 1
fi
echo -e "${GREEN}Prerequisites check passed.${NC}"

# Setup environment
echo -e "${YELLOW}[2/9]${NC} Setting up environment..."
if [ ! -f "$SCRIPT_DIR/setup-environment.sh" ]; then
    echo -e "${RED}Error: setup-environment.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

echo -e "${BLUE}Note: Configuring multiple RPC endpoints is recommended for robust performance,${NC}"
echo -e "${BLUE}especially for mainnet deployments.${NC}"
echo ""

bash "$SCRIPT_DIR/setup-environment.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Environment setup failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}Environment setup completed.${NC}"

# Step 2 installed Node.js (through nvm on a fresh server) into its own shell, which has ended.
# Load it here, once, so this script's own node calls and every later step find it: a step is a
# child `bash`, and it inherits this PATH. Until 2026-12-29 nothing did this, and an install of a
# server that had never had nvm ended at step 8 with "node: command not found" (exit 127).
if ! require_node_env "the rest of the installation"; then
    exit 1
fi
echo -e "${GREEN}Node.js $(node --version) is on PATH for the remaining steps.${NC}"

# Preflight RPC connectivity check
echo -e "${YELLOW}Preflight: Checking RPC endpoint connectivity...${NC}"
if [ -f "$INSTALLER_DIR/.env" ]; then
    source "$INSTALLER_DIR/.env"
else
    echo -e "${RED}Error: Environment file not found after setup. Cannot verify RPCs.${NC}"
    exit 1
fi

normalize_rpc_list() {
    local raw="$1"
    raw="$(echo "$raw" | tr -d ' ' | sed 's/;*$//')"
    echo "$raw"
}

check_rpc_url() {
    local url="$1"
    local type="$2"
    python3 - "$url" "$type" << 'PY'
import json
import sys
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

RPC_HTTP_URLS=""
RPC_WS_URLS=""
if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
    RPC_HTTP_URLS="$(normalize_rpc_list "$BASE_MAINNET_RPC_HTTP_URLS")"
    RPC_WS_URLS="$(normalize_rpc_list "$BASE_MAINNET_RPC_WS_URLS")"
else
    RPC_HTTP_URLS="$(normalize_rpc_list "$BASE_SEPOLIA_RPC_HTTP_URLS")"
    RPC_WS_URLS="$(normalize_rpc_list "$BASE_SEPOLIA_RPC_WS_URLS")"
fi

if [ -z "$RPC_HTTP_URLS" ] || [ -z "$RPC_WS_URLS" ]; then
    echo -e "${RED}Error: RPC URL lists are required for installation.${NC}"
    exit 1
fi

IFS=';' read -r -a HTTP_URL_ARRAY <<< "$RPC_HTTP_URLS"
IFS=';' read -r -a WS_URL_ARRAY <<< "$RPC_WS_URLS"

# An address that failed is named by its host in an unattended run: the whole of it, with the
# provider's key, would be in the job log (log_url, installer/lib/prompts.sh).
FAILED_RPC_CHECKS=""
for url in "${HTTP_URL_ARRAY[@]}"; do
    if ! check_rpc_url "$url" "http"; then
        FAILED_RPC_CHECKS="${FAILED_RPC_CHECKS}\n  HTTP: $(log_url "$url")"
    fi
done

for url in "${WS_URL_ARRAY[@]}"; do
    if ! check_rpc_url "$url" "ws"; then
        FAILED_RPC_CHECKS="${FAILED_RPC_CHECKS}\n  WS:   $(log_url "$url")"
    fi
done

if [ -n "$FAILED_RPC_CHECKS" ]; then
    echo -e "${RED}RPC connectivity check failed for:${NC}${FAILED_RPC_CHECKS}"
    if ! ask_yes_no "Continue installation anyway?" "" VA_CONTINUE_ON_RPC_FAILURE n; then
        exit 1
    fi
else
    echo -e "${GREEN}RPC connectivity check passed.${NC}"
fi

# Install AI Node
echo -e "${YELLOW}[3/9]${NC} Installing AI Node..."
if [ ! -f "$SCRIPT_DIR/install-ai-node.sh" ]; then
    echo -e "${RED}Error: install-ai-node.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/install-ai-node.sh" $INSTALL_FLAGS
if [ $? -ne 0 ]; then
    echo -e "${RED}AI Node installation failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}AI Node installation completed.${NC}"

# Note: @verdikta/common library updates will be handled after both AI Node and External Adapter are installed

# Install External Adapter
echo -e "${YELLOW}[4/9]${NC} Installing External Adapter..."
if [ ! -f "$SCRIPT_DIR/install-adapter.sh" ]; then
    echo -e "${RED}Error: install-adapter.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/install-adapter.sh" $INSTALL_FLAGS
if [ $? -ne 0 ]; then
    echo -e "${RED}External Adapter installation failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}External Adapter installation completed.${NC}"

# Update @verdikta/common library and display ClassID information
echo -e "${BLUE}Updating @verdikta/common library for latest ClassID model pools...${NC}"
AI_NODE_SRC_DIR="$(dirname "$INSTALLER_DIR")/ai-node"
EXTERNAL_ADAPTER_SRC_DIR="$(dirname "$INSTALLER_DIR")/external-adapter"

# Load environment to get Verdikta Common version preference
if [ -f "$INSTALLER_DIR/.env" ]; then
    source "$INSTALLER_DIR/.env"
fi
VERDIKTA_VERSION="${VERDIKTA_COMMON_VERSION:-latest}"

if [ -f "$UTIL_DIR/update-verdikta-common.js" ] && [ -d "$AI_NODE_SRC_DIR" ] && [ -d "$EXTERNAL_ADAPTER_SRC_DIR" ]; then
    echo -e "${BLUE}Checking for @verdikta/common updates (version: $VERDIKTA_VERSION)...${NC}"
    echo -e "${BLUE}This will ensure both AI Node and External Adapter have the latest ClassID model pool data.${NC}"
    
    if node "$UTIL_DIR/update-verdikta-common.js" "$AI_NODE_SRC_DIR" "$EXTERNAL_ADAPTER_SRC_DIR" "$VERDIKTA_VERSION"; then
        echo -e "${GREEN}@verdikta/common library update completed successfully.${NC}"
        
        # Verify both components have the same version
        echo -e "${BLUE}Verifying @verdikta/common versions across components...${NC}"
        AI_NODE_VERSION=""
        ADAPTER_VERSION=""
        
        if [ -d "$AI_NODE_SRC_DIR" ]; then
            AI_NODE_VERSION=$(cd "$AI_NODE_SRC_DIR" && npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}' || echo "not found")
        fi
        
        if [ -d "$EXTERNAL_ADAPTER_SRC_DIR" ]; then
            ADAPTER_VERSION=$(cd "$EXTERNAL_ADAPTER_SRC_DIR" && npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}' || echo "not found")
        fi
        
        echo -e "${BLUE}AI Node @verdikta/common version: $AI_NODE_VERSION${NC}"
        echo -e "${BLUE}External Adapter @verdikta/common version: $ADAPTER_VERSION${NC}"
        
        if [ "$AI_NODE_VERSION" = "$ADAPTER_VERSION" ] && [ "$AI_NODE_VERSION" != "not found" ]; then
            echo -e "${GREEN}✅ Both components have matching @verdikta/common versions ($AI_NODE_VERSION)${NC}"
        else
            echo -e "${YELLOW}⚠️  Version mismatch detected between components${NC}"
            echo -e "${YELLOW}   This may cause compatibility issues. Consider running the update again.${NC}"
        fi
    else
        echo -e "${YELLOW}Warning: Could not update @verdikta/common library.${NC}"
        echo -e "${YELLOW}Proceeding with existing versions...${NC}"
    fi
    echo ""
    
    # Show actual ClassID information now that @verdikta/common is available
    echo -e "${BLUE}Displaying actual ClassID Model Pool information...${NC}"
    if [ -d "$AI_NODE_SRC_DIR" ]; then
        cd "$AI_NODE_SRC_DIR"
        if [ -f "src/scripts/display-classids.js" ]; then
            if node "src/scripts/display-classids.js" 2>/dev/null; then
                echo -e "${GREEN}ClassID information displayed successfully.${NC}"
                echo ""
                echo -e "${BLUE}💡 Based on this information, you can now make informed decisions about:${NC}"
                echo -e "${BLUE}   • Which ClassIDs to support in your deployment${NC}"
                echo -e "${BLUE}   • Whether your API key configuration matches your intended usage${NC}"
                echo -e "${BLUE}   • Model availability for your chosen providers${NC}"
                echo -e "${BLUE}   • All active ClassIDs are automatically detected and displayed${NC}"
                echo ""
            else
                echo -e "${YELLOW}ClassID information could not be displayed at this time.${NC}"
                echo -e "${GREEN}✅ All active ClassID model pools have been integrated into your AI Node configuration.${NC}"
                echo -e "${BLUE}📋 Models are now available for use in arbitration and justification generation.${NC}"
            fi
        else
            echo -e "${YELLOW}ClassID display utility not found. Skipping detailed information.${NC}"
        fi
        cd - > /dev/null
    else
        echo -e "${YELLOW}AI Node directory not found. Skipping ClassID display.${NC}"
    fi
else
    echo -e "${YELLOW}Warning: @verdikta/common update utility or required directories not found.${NC}"
    echo -e "${YELLOW}AI Node: $AI_NODE_SRC_DIR${NC}"
    echo -e "${YELLOW}External Adapter: $EXTERNAL_ADAPTER_SRC_DIR${NC}"
    echo -e "${YELLOW}Update utility: $UTIL_DIR/update-verdikta-common.js${NC}"
fi

# Setup Docker and PostgreSQL
echo -e "${YELLOW}[5/9]${NC} Setting up Docker and PostgreSQL..."
if [ ! -f "$SCRIPT_DIR/setup-docker.sh" ]; then
    echo -e "${RED}Error: setup-docker.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/setup-docker.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Docker and PostgreSQL setup failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}Docker and PostgreSQL setup completed.${NC}"

# Setup Chainlink Node
echo -e "${YELLOW}[6/9]${NC} Setting up Chainlink Node..."
if [ ! -f "$SCRIPT_DIR/setup-chainlink.sh" ]; then
    echo -e "${RED}Error: setup-chainlink.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/setup-chainlink.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Chainlink Node setup failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}Chainlink Node setup completed.${NC}"

# Brief delay to ensure Chainlink node is fully operational before contract deployment
echo -e "${BLUE}Allowing Chainlink node to fully initialize...${NC}"
sleep 5

# Deploy Smart Contracts
echo -e "${YELLOW}[7/9]${NC} Deploying Smart Contracts..."
if [ ! -f "$SCRIPT_DIR/deploy-contracts.sh" ]; then
    echo -e "${RED}Error: deploy-contracts.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/deploy-contracts.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Smart Contract deployment failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}Smart Contract deployment completed.${NC}"

# Configure Node Jobs and Bridges
echo -e "${YELLOW}[8/9]${NC} Configuring Node Jobs and Bridges..."
if [ ! -f "$SCRIPT_DIR/configure-node.sh" ]; then
    echo -e "${RED}Error: configure-node.sh not found in $SCRIPT_DIR${NC}"
    exit 1
fi

bash "$SCRIPT_DIR/configure-node.sh"
if [ $? -ne 0 ]; then
    echo -e "${RED}Node Jobs and Bridges configuration failed. Please check the logs for details.${NC}"
    exit 1
fi
echo -e "${GREEN}Node Jobs and Bridges configuration completed.${NC}"

fi  # End of SKIP_TO_REGISTRATION conditional block

# --resume-registration skipped step 2 and the load after it: the registration script loads
# Node.js itself, the post-installation steps below call it from this shell.
if ! require_node_env "oracle registration and the post-installation steps"; then
    exit 1
fi

# Register Oracle with Dispatcher (Optional)
echo -e "${YELLOW}[9/9]${NC} Registering Oracle with Dispatcher (Optional)..."
if [ ! -f "$SCRIPT_DIR/register-oracle-dispatcher.sh" ]; then
    echo -e "${RED}Error: register-oracle-dispatcher.sh not found in $SCRIPT_DIR${NC}"
    # Decide if this should be a fatal error or just a warning if the script is optional.
    # For now, let's make it non-fatal for the main install if script is missing,
    # but the new script itself will handle its own errors.
    echo -e "${YELLOW}Skipping optional Oracle registration as script is missing.${NC}"
else
    # Save registration attempt state
    echo "REGISTRATION_ATTEMPTED=true" > "$INSTALLER_DIR/.registration_state"
    
    # This script runs under `set -e`; a failed registration must NOT abort
    # the install (issue #28) — the handler below is what continues it, and
    # everything after this step (contracts file into the install dir, cron,
    # status page, funding, services) is what a node needs even unregistered.
    set +e
    bash "$SCRIPT_DIR/register-oracle-dispatcher.sh"
    REGISTRATION_EXIT_CODE=$?
    set -e
    
    if [ $REGISTRATION_EXIT_CODE -ne 0 ]; then
        echo -e "${RED}Oracle registration failed with exit code: $REGISTRATION_EXIT_CODE${NC}"
        echo -e "${YELLOW}This is commonly due to insufficient wVDKA tokens in your wallet.${NC}"
        echo ""
        echo -e "${BLUE}To recover from this error:${NC}"
        echo -e "${BLUE}1. Ensure you have sufficient wVDKA tokens in your wallet${NC}"
        echo -e "${BLUE}2. Run the following command to resume registration:${NC}"
        echo -e "${GREEN}   $0 --resume-registration${NC}"
        echo ""
        echo -e "${BLUE}Alternatively, you can register later using the standalone script:${NC}"
        echo -e "${GREEN}   $INSTALL_DIR/register-oracle.sh${NC}"
        echo ""
        
        # Mark registration as failed but don't exit - continue with installation
        echo "REGISTRATION_FAILED=true" >> "$INSTALLER_DIR/.registration_state"
        echo -e "${YELLOW}Installation will continue, but oracle registration is incomplete.${NC}"
    else
        echo -e "${GREEN}Oracle registration step completed.${NC}"
        echo "REGISTRATION_SUCCESS=true" >> "$INSTALLER_DIR/.registration_state"
    fi
fi

# Run post-installation steps if needed
if [ "$NEED_POST_INSTALLATION" = "true" ]; then

# Verify installation
echo -e "${YELLOW}Verifying installation...${NC}"
if [ ! -f "$UTIL_DIR/verify-installation.sh" ]; then
    echo -e "${RED}Error: verify-installation.sh not found in $UTIL_DIR${NC}"
    exit 1
fi

bash "$UTIL_DIR/verify-installation.sh"
if [ $? -ne 0 ]; then
    echo -e "${YELLOW}Some verification checks failed. Please check the logs for details.${NC}"
else
    echo -e "${GREEN}All verification checks passed.${NC}"
fi

# Create arbiter management scripts
echo -e "${YELLOW}Creating arbiter management scripts...${NC}"

# Load environment variables (if not already loaded)
if [ -f "$INSTALLER_DIR/.env" ]; then
    source "$INSTALLER_DIR/.env"
fi

# Copy the management scripts from util directory
if [ ! -f "$UTIL_DIR/start-arbiter.sh" ] || [ ! -f "$UTIL_DIR/stop-arbiter.sh" ] || [ ! -f "$UTIL_DIR/arbiter-status.sh" ]; then
    echo -e "${RED}Error: Arbiter management scripts not found in $UTIL_DIR${NC}"
    exit 1
fi

cp "$UTIL_DIR/start-arbiter.sh" "$INSTALL_DIR/start-arbiter.sh"
cp "$UTIL_DIR/stop-arbiter.sh" "$INSTALL_DIR/stop-arbiter.sh"
cp "$UTIL_DIR/arbiter-status.sh" "$INSTALL_DIR/arbiter-status.sh"

# Diagnostic tools (doctor + remote-doctor). Best-effort: continue install if
# missing, since they're non-critical for runtime.
if [ -f "$UTIL_DIR/arbiter-doctor.sh" ]; then
    cp "$UTIL_DIR/arbiter-doctor.sh" "$INSTALL_DIR/arbiter-doctor.sh"
    chmod +x "$INSTALL_DIR/arbiter-doctor.sh"
fi
if [ -f "$UTIL_DIR/remote-doctor.sh" ]; then
    cp "$UTIL_DIR/remote-doctor.sh" "$INSTALL_DIR/remote-doctor.sh"
    chmod +x "$INSTALL_DIR/remote-doctor.sh"
fi
# Operator rotation tool for the Pinata JWT.
if [ -f "$UTIL_DIR/update-pinata-key.sh" ]; then
    cp "$UTIL_DIR/update-pinata-key.sh" "$INSTALL_DIR/update-pinata-key.sh"
    chmod +x "$INSTALL_DIR/update-pinata-key.sh"
fi
# Operator rotation tool for the AI Node justifier model.
if [ -f "$UTIL_DIR/update-justifier-model.sh" ]; then
    cp "$UTIL_DIR/update-justifier-model.sh" "$INSTALL_DIR/update-justifier-model.sh"
    chmod +x "$INSTALL_DIR/update-justifier-model.sh"
fi
# Chainlink health watchdog (cron alerting on 0-live-RPC / failing health checks).
if [ -f "$UTIL_DIR/chainlink-health-watchdog.sh" ]; then
    cp "$UTIL_DIR/chainlink-health-watchdog.sh" "$INSTALL_DIR/chainlink-health-watchdog.sh"
    chmod +x "$INSTALL_DIR/chainlink-health-watchdog.sh"
fi
# Chainlink config tools: the template applied to this node's config.toml, and the
# July 2026 finality settings on their own (doctor hints, upgrade).
for _clcfg in regenerate-chainlink-config.sh apply-chainlink-finality-tolerance.sh; do
    if [ -f "$UTIL_DIR/$_clcfg" ]; then
        cp "$UTIL_DIR/$_clcfg" "$INSTALL_DIR/$_clcfg"
        chmod +x "$INSTALL_DIR/$_clcfg"
    fi
done
# Application log rotation (ai-node/logs, external-adapter/logs).
if [ -f "$UTIL_DIR/rotate-logs.sh" ]; then
    cp "$UTIL_DIR/rotate-logs.sh" "$INSTALL_DIR/rotate-logs.sh"
    chmod +x "$INSTALL_DIR/rotate-logs.sh"
fi
# Start at boot (systemd unit + container restart policies; 2026-10-18 reboot wave).
if [ -f "$UTIL_DIR/arbiter-boot-service.sh" ]; then
    cp "$UTIL_DIR/arbiter-boot-service.sh" "$INSTALL_DIR/arbiter-boot-service.sh"
    chmod +x "$INSTALL_DIR/arbiter-boot-service.sh"
fi
# Port hardening (2026-10-21 port audit): firewall rules for 5432/6688/3000/8080 on
# the public interface, and the optional recreate that publishes 6688 on loopback.
# And the tool that measures a live node's job limits (design §11).
for _hardening in arbiter-firewall.sh apply-chainlink-loopback.sh apply-job-timeouts.sh apply-health-jobs.sh job-template.cjs check-request-authorization.cjs common-pin.js code-review-sandbox.sh code-review-check.js host-check.sh class-listing.js class-listing.json justifier-models.py justifier-models.json justifier-check.sh; do
    if [ -f "$UTIL_DIR/$_hardening" ]; then
        cp "$UTIL_DIR/$_hardening" "$INSTALL_DIR/$_hardening"
        chmod +x "$INSTALL_DIR/$_hardening"
    fi
done
# A fresh install never exposes the AI Node: ai-node/start.sh reads this marker and
# binds 127.0.0.1 (only the External Adapter, http://127.0.0.1:3000, talks to it).
# Delete the file to listen on every interface again.
echo "AI Node binds 127.0.0.1 (fresh install default; delete this file to listen on all interfaces)" > "$INSTALL_DIR/.ai-node-loopback"

# Make scripts executable in the correct destination directory
chmod +x "$INSTALL_DIR/start-arbiter.sh"
chmod +x "$INSTALL_DIR/stop-arbiter.sh"
chmod +x "$INSTALL_DIR/arbiter-status.sh"

# Copy configured components to target installation directory
echo -e "${BLUE}Copying configured components to installation directory...${NC}"

# Define source component directories
AI_NODE_SRC_DIR="$(dirname "$INSTALLER_DIR")/ai-node"
EXTERNAL_ADAPTER_SRC_DIR="$(dirname "$INSTALLER_DIR")/external-adapter"
CHAINLINK_NODE_SRC_DIR="$(dirname "$INSTALLER_DIR")/chainlink-node"
CODE_RUNNER_SRC_DIR="$(dirname "$INSTALLER_DIR")/code-runner"

# copy_component SRC DST LIVE_ENV: the checkout's configured component into the install.
#
# On a resume (--resume-registration) the install is already there, and its own env file is the
# node's live one: its justifier model, keys and log level may have been changed there since the
# install (update-justifier-model.sh, update-pinata-key.sh, by hand), and the checkout's copy is
# what they were on the day of the install. Until 2026-12-30 a resume copied the checkout's over
# it, which brought a retired justifier back on a node where it had been replaced. So on a resume
# every entry of the component is copied but that one file, which is never touched: a copy that
# fails or is interrupted leaves the node's settings where the node reads them. (A first version
# renamed the file away for the length of the copy and back; a copy that stopped in between left
# the node without its settings, under a name nothing else knew. Review, 2026-12-30.)
# The caller has dotglob on, so "$src"/* holds the hidden entries too.
copy_component() {
    local src="$1" dst="$2" env_name="$3" entry
    if [ "$SKIP_TO_REGISTRATION" != "true" ] || [ ! -f "$dst/$env_name" ]; then
        cp -r "$src/." "$dst/"
        return
    fi
    for entry in "$src"/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        [ "$(basename "$entry")" = "$env_name" ] && continue
        cp -r "$entry" "$dst/"
    done
    echo -e "${BLUE}Kept this node's own $(basename "$dst")/$env_name: a resume does not replace a live configuration with the checkout's.${NC}"
}

# service_token_note SRC_ENV DST_ENV: after a resume kept the install's adapter settings. The
# adapter's token (EA_API_TOKEN) is what every Chainlink job must send. Jobs made from this
# checkout by hand (configure-node.sh) carry the CHECKOUT's token; where that is another one than
# the node's own (a node whose tokens an upgrade created has it in the install only), the adapter
# refuses those jobs. Compared here without printing either, and said with the command that puts
# the adapter's own token into the live jobs under their own ids.
service_token_note() {
    local src_env="$1" dst_env="$2" a b
    [ "$SKIP_TO_REGISTRATION" = "true" ] && [ -f "$src_env" ] && [ -f "$dst_env" ] || return 0
    a="$(grep -E '^EA_API_TOKEN=' "$src_env" | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
    b="$(grep -E '^EA_API_TOKEN=' "$dst_env" | tail -n 1 | cut -d= -f2- | tr -d "\"'")"
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ] || return 0
    echo -e "${YELLOW}Note: this node's adapter token is not the one in the checkout ($src_env).${NC}"
    echo -e "${YELLOW}Chainlink jobs made from this checkout by hand (configure-node.sh) send the checkout's token, and the adapter refuses them.${NC}"
    echo -e "${YELLOW}If jobs were made that way, give the live jobs the adapter's own token, under their own ids:${NC}"
    echo -e "${YELLOW}  node $INSTALL_DIR/job-template.cjs check --install-dir $INSTALL_DIR   (and 'apply' where it reports a stale job)${NC}"
}

# Copy AI Node (including .env.local and other configurations)
if [ -d "$AI_NODE_SRC_DIR" ]; then
    echo -e "${BLUE}Copying configured AI Node...${NC}"
    # Enable dotglob to ensure hidden files like .env.local are copied
    shopt -s dotglob
    # Copy contents of source directory, not the directory itself (fixes double nesting)
    mkdir -p "$INSTALL_DIR/ai-node"
    copy_component "$AI_NODE_SRC_DIR" "$INSTALL_DIR/ai-node" .env.local
    shopt -u dotglob
    echo -e "${GREEN}AI Node copied to $INSTALL_DIR/ai-node${NC}"
    
    # Verify .env.local was copied
    if [ -f "$INSTALL_DIR/ai-node/.env.local" ]; then
        echo -e "${GREEN}AI Node .env.local file successfully copied${NC}"
    else
        echo -e "${YELLOW}Warning: .env.local file not found in copied AI Node${NC}"
    fi

    # The production build made in phase 3 came along with the copy. Rebuild
    # only if the @verdikta/common update above changed what it was built from.
    # Until 2026-12-30 this read `if !"$INSTALL_DIR/…/build.sh"`, with no space after the `!`:
    # bash looked for a command of that name, printed "No such file or directory", and neither
    # the rebuild nor the warning below ever ran. The stale build was not served (start.sh runs
    # the same `build.sh --if-needed` before it serves anything), but the rebuild then happened
    # inside the first start, and a build that failed was found there and not said here.
    if [ -x "$INSTALL_DIR/ai-node/build.sh" ]; then
        if ! "$INSTALL_DIR/ai-node/build.sh" --if-needed; then
            echo -e "${YELLOW}Warning: AI Node production build failed in $INSTALL_DIR/ai-node.${NC}"
            echo -e "${YELLOW}start.sh will retry it, and serve 'next dev' until a build succeeds.${NC}"
        fi
    fi
else
    echo -e "${YELLOW}Warning: AI Node source directory not found at $AI_NODE_SRC_DIR${NC}"
fi

# Copy External Adapter (including .env and other configurations)
if [ -d "$EXTERNAL_ADAPTER_SRC_DIR" ]; then
    echo -e "${BLUE}Copying configured External Adapter...${NC}"
    # Enable dotglob to ensure hidden files like .env are copied
    shopt -s dotglob
    mkdir -p "$INSTALL_DIR/external-adapter"
    copy_component "$EXTERNAL_ADAPTER_SRC_DIR" "$INSTALL_DIR/external-adapter" .env
    service_token_note "$EXTERNAL_ADAPTER_SRC_DIR/.env" "$INSTALL_DIR/external-adapter/.env"
    shopt -u dotglob
    echo -e "${GREEN}External Adapter copied to $INSTALL_DIR/external-adapter${NC}"
    
    # Verify .env was copied
    if [ -f "$INSTALL_DIR/external-adapter/.env" ]; then
        echo -e "${GREEN}External Adapter .env file successfully copied${NC}"
    else
        echo -e "${YELLOW}Warning: .env file not found in copied External Adapter${NC}"
    fi
else
    echo -e "${YELLOW}Warning: External Adapter source directory not found at $EXTERNAL_ADAPTER_SRC_DIR${NC}"
fi

# Copy Chainlink Node configurations
if [ -d "$CHAINLINK_NODE_SRC_DIR" ]; then
    echo -e "${BLUE}Copying Chainlink Node configurations...${NC}"
    # Enable dotglob for consistency (ensures any hidden config files are copied)
    shopt -s dotglob
    mkdir -p "$INSTALL_DIR/chainlink-node"
    cp -r "$CHAINLINK_NODE_SRC_DIR/." "$INSTALL_DIR/chainlink-node/"
    if [ -d "$INSTALL_DIR/chainlink-node/jobs" ]; then
        find "$INSTALL_DIR/chainlink-node/jobs" -type f -name '*.toml' -exec chmod 600 {} +
    fi
    shopt -u dotglob
    echo -e "${GREEN}Chainlink Node copied to $INSTALL_DIR/chainlink-node${NC}"
else
    echo -e "${YELLOW}Warning: Chainlink Node source directory not found at $CHAINLINK_NODE_SRC_DIR${NC}"
fi

# Copy the Code Runner. Its files reach every node: the optional sandbox phase below runs it.
if [ -d "$CODE_RUNNER_SRC_DIR" ]; then
    echo -e "${BLUE}Copying Code Runner...${NC}"
    mkdir -p "$INSTALL_DIR/code-runner"
    cp -r "$CODE_RUNNER_SRC_DIR/." "$INSTALL_DIR/code-runner/"
    rm -rf "$INSTALL_DIR/code-runner/.state" "$INSTALL_DIR/code-runner/logs"  # a development run's
    chmod +x "$INSTALL_DIR/code-runner/start.sh" "$INSTALL_DIR/code-runner/stop.sh"
else
    echo -e "${YELLOW}Warning: Code Runner source directory not found at $CODE_RUNNER_SRC_DIR${NC}"
fi

# Copy contracts and environment information
echo -e "${BLUE}Copying contract and environment information...${NC}"
mkdir -p "$INSTALL_DIR/installer"

if [ -f "$INSTALLER_DIR/.contracts" ]; then
    cp "$INSTALLER_DIR/.contracts" "$INSTALL_DIR/installer/.contracts"
    echo -e "${GREEN}Contract information copied to $INSTALL_DIR/installer/.contracts${NC}"
fi

if [ -f "$INSTALLER_DIR/.env" ]; then
    cp "$INSTALLER_DIR/.env" "$INSTALL_DIR/installer/.env"
    chmod 600 "$INSTALL_DIR/installer/.env"
    echo -e "${GREEN}Environment information copied to $INSTALL_DIR/installer/.env${NC}"
fi

if [ -f "$INSTALLER_DIR/.api_keys" ]; then
    cp "$INSTALLER_DIR/.api_keys" "$INSTALL_DIR/installer/.api_keys"
    chmod 600 "$INSTALL_DIR/installer/.api_keys"
    echo -e "${GREEN}API keys copied to $INSTALL_DIR/installer/.api_keys${NC}"
fi

# Stamp the installed release version. The External Adapter reads this file
# (GET /version and the justification uploads) so deployed arbiters can be
# identified remotely. Format: "<git describe> <ISO timestamp>".
REPO_GIT_VERSION="$(cd "$(dirname "$INSTALLER_DIR")" && git describe --tags --always 2>/dev/null || echo "unknown")"
echo "$REPO_GIT_VERSION $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$INSTALL_DIR/VERSION"
echo -e "${GREEN}Release version stamped: $(cat "$INSTALL_DIR/VERSION")${NC}"

# Copy the shared prompt library (the util/root scripts source it at runtime)
if [ -d "$INSTALLER_DIR/lib" ]; then
    mkdir -p "$INSTALL_DIR/installer/lib"
    cp "$INSTALLER_DIR/lib/"*.sh "$INSTALL_DIR/installer/lib/"
    echo -e "${GREEN}Prompt library copied to $INSTALL_DIR/installer/lib${NC}"
fi
if [ -f "$SCRIPT_DIR/validate-answers.sh" ]; then
    mkdir -p "$INSTALL_DIR/installer/bin"
    cp "$SCRIPT_DIR/validate-answers.sh" "$INSTALL_DIR/installer/bin/validate-answers.sh"
    chmod +x "$INSTALL_DIR/installer/bin/validate-answers.sh"
fi

# Verify copied service credentials and protect overwritten destination files.
node "$UTIL_DIR/configure-service-auth.cjs" configure "$INSTALL_DIR"

# Copy all utility scripts to installer directory (excluding management scripts which are placed at install root)
echo -e "${BLUE}Copying all utility scripts...${NC}"
if [ -d "$UTIL_DIR" ]; then
    mkdir -p "$INSTALL_DIR/installer/util"
    # Enable dotglob to ensure all files including hidden ones are copied
    shopt -s dotglob
    for item in "$UTIL_DIR"/*; do
        base_name="$(basename "$item")"
        case "$base_name" in
            start-arbiter.sh|stop-arbiter.sh|arbiter-status.sh)
                # Skip management scripts; they are copied to install root separately
                continue
                ;;
            *)
                cp -r "$item" "$INSTALL_DIR/installer/util/"
                ;;
        esac
    done
    shopt -u dotglob
    # Make all shell scripts executable
    find "$INSTALL_DIR/installer/util" -name "*.sh" -type f -exec chmod +x {} \;
    echo -e "${GREEN}All utility scripts copied to $INSTALL_DIR/installer/util${NC}"
else
    echo -e "${YELLOW}Warning: Utility directory not found at $UTIL_DIR${NC}"
fi

# Copy arbiter-operator to target directory for standalone registration
echo -e "${BLUE}Copying arbiter-operator for standalone registration...${NC}"
ARBITER_OPERATOR_SRC_DIR="$(dirname "$INSTALLER_DIR")/arbiter-operator"
if [ -d "$ARBITER_OPERATOR_SRC_DIR" ]; then
    # Enable dotglob for consistency (ensures any hidden config files are copied)
    shopt -s dotglob
    cp -r "$ARBITER_OPERATOR_SRC_DIR" "$INSTALL_DIR/arbiter-operator"
    shopt -u dotglob
    echo -e "${GREEN}Arbiter-operator copied to $INSTALL_DIR/arbiter-operator${NC}"
else
    echo -e "${YELLOW}Warning: arbiter-operator directory not found at $ARBITER_OPERATOR_SRC_DIR${NC}"
fi

# Copy the standalone registration script
if [ -f "$UTIL_DIR/register-oracle.sh" ]; then
    cp "$UTIL_DIR/register-oracle.sh" "$INSTALL_DIR/register-oracle.sh"
    chmod +x "$INSTALL_DIR/register-oracle.sh"
    echo -e "${GREEN}Standalone registration script copied to $INSTALL_DIR/register-oracle.sh${NC}"
else
    echo -e "${YELLOW}Warning: Standalone registration script not found at $UTIL_DIR/register-oracle.sh${NC}"
fi

# Copy the standalone unregistration script
if [ -f "$UTIL_DIR/unregister-oracle.sh" ]; then
    cp "$UTIL_DIR/unregister-oracle.sh" "$INSTALL_DIR/unregister-oracle.sh"
    chmod +x "$INSTALL_DIR/unregister-oracle.sh"
    echo -e "${GREEN}Standalone unregistration script copied to $INSTALL_DIR/unregister-oracle.sh${NC}"
else
    echo -e "${YELLOW}Warning: Standalone unregistration script not found at $UTIL_DIR/unregister-oracle.sh${NC}"
fi

# Health jobs for the jobs registered in step 9 (v2 keeper; verdikta-dispatcher TODO item 16): one
# Chainlink cron job per registered job answers the keeper's health calls. They need the adapter's
# service credential and the job templates, which are in the install only now. Not fatal: the node runs
# without them, but a registered job without one cannot answer and stays frozen, so say how to retry.
if [ "${REGISTRATION_EXIT_CODE:-1}" = "0" ] && [ -x "$INSTALL_DIR/apply-health-jobs.sh" ]; then
    echo -e "${BLUE}Creating the health jobs for the registered jobs...${NC}"
    HEALTH_JOBS_RC=0
    bash "$INSTALL_DIR/apply-health-jobs.sh" --apply --wait 60 || HEALTH_JOBS_RC=$?
    if [ "$HEALTH_JOBS_RC" -ne 0 ]; then
        echo -e "${RED}The health jobs were not all created (exit $HEALTH_JOBS_RC). Until they are, the registered jobs cannot answer health calls and are frozen. Run: $INSTALL_DIR/apply-health-jobs.sh --apply${NC}"
    fi
fi

# Copy the automatic funding script
if [ -f "$SCRIPT_DIR/fund-chainlink-keys.sh" ]; then
    cp "$SCRIPT_DIR/fund-chainlink-keys.sh" "$INSTALL_DIR/fund-chainlink-keys.sh"
    chmod +x "$INSTALL_DIR/fund-chainlink-keys.sh"
    echo -e "${GREEN}Automatic funding script copied to $INSTALL_DIR/fund-chainlink-keys.sh${NC}"
else
    echo -e "${YELLOW}Warning: Automatic funding script not found at $SCRIPT_DIR/fund-chainlink-keys.sh${NC}"
fi

# Copy the fund recovery script
if [ -f "$SCRIPT_DIR/recover-chainlink-funds.sh" ]; then
    cp "$SCRIPT_DIR/recover-chainlink-funds.sh" "$INSTALL_DIR/recover-chainlink-funds.sh"
    chmod +x "$INSTALL_DIR/recover-chainlink-funds.sh"
    echo -e "${GREEN}Fund recovery script copied to $INSTALL_DIR/recover-chainlink-funds.sh${NC}"
else
    echo -e "${YELLOW}Warning: Fund recovery script not found at $SCRIPT_DIR/recover-chainlink-funds.sh${NC}"
fi

# Copy the key management script (required by fund-chainlink-keys.sh and recover-chainlink-funds.sh)
if [ -f "$SCRIPT_DIR/key-management.sh" ]; then
    cp "$SCRIPT_DIR/key-management.sh" "$INSTALL_DIR/key-management.sh"
    chmod +x "$INSTALL_DIR/key-management.sh"
    echo -e "${GREEN}Key management script copied to $INSTALL_DIR/key-management.sh${NC}"
else
    echo -e "${YELLOW}Warning: Key management script not found at $SCRIPT_DIR/key-management.sh${NC}"
fi

# Copy the RPC endpoint update utility
if [ -f "$UTIL_DIR/update-rpc-endpoints.sh" ]; then
    cp "$UTIL_DIR/update-rpc-endpoints.sh" "$INSTALL_DIR/update-rpc-endpoints.sh"
    chmod +x "$INSTALL_DIR/update-rpc-endpoints.sh"
    echo -e "${GREEN}RPC endpoint update utility copied to $INSTALL_DIR/update-rpc-endpoints.sh${NC}"
else
    echo -e "${YELLOW}Warning: RPC endpoint update utility not found at $UTIL_DIR/update-rpc-endpoints.sh${NC}"
fi

echo -e "${GREEN}Arbiter management scripts created:${NC}"
echo -e "  - To start all services: $INSTALL_DIR/start-arbiter.sh"
echo -e "  - To stop all services:  $INSTALL_DIR/stop-arbiter.sh"
echo -e "  - To check status:       $INSTALL_DIR/arbiter-status.sh"
echo -e "  - To register with dispatcher: $INSTALL_DIR/register-oracle.sh"
echo -e "  - To unregister from dispatcher: $INSTALL_DIR/unregister-oracle.sh"
echo -e "  - To fund Chainlink keys: $INSTALL_DIR/fund-chainlink-keys.sh"
echo -e "  - To recover funds from keys: $INSTALL_DIR/recover-chainlink-funds.sh"
echo -e "  - To update RPC endpoints: $INSTALL_DIR/update-rpc-endpoints.sh"
echo -e "  - Chainlink health watchdog: $INSTALL_DIR/chainlink-health-watchdog.sh"
echo -e "  - Application log rotation: $INSTALL_DIR/rotate-logs.sh"
echo -e "  - Start at boot (on/off):   $INSTALL_DIR/arbiter-boot-service.sh"
echo -e "  - Close ports to the internet (on/off): $INSTALL_DIR/arbiter-firewall.sh"

# Start at boot (2026-10-18 Contabo reboot wave: six VMs rebooted, every arbiter
# stayed down until an operator ran start-arbiter.sh by hand). The containers
# get --restart unless-stopped at creation; the systemd unit runs
# start-arbiter.sh for the AI Node and External Adapter after docker is up.
echo
echo -e "${BLUE}Start at boot:${NC}"
echo -e "  A hosting-provider reboot otherwise leaves the node down until someone runs"
echo -e "  start-arbiter.sh. The installer can enable a systemd unit (verdikta-arbiter.service,"
echo -e "  needs sudo) that starts the arbiter after Docker and the network are up."
echo -e "  stop-arbiter.sh keeps working; turn it off with: $INSTALL_DIR/arbiter-boot-service.sh disable"
if [ -x "$INSTALL_DIR/arbiter-boot-service.sh" ]; then
    if ask_yes_no "Start the arbiter automatically at boot (systemd unit verdikta-arbiter.service)?" "" VA_INSTALL_BOOT_SERVICE y; then
        set +e
        bash "$INSTALL_DIR/arbiter-boot-service.sh" enable
        BOOT_SERVICE_RC=$?
        set -e
        case "$BOOT_SERVICE_RC" in
            0) ;;
            2) echo -e "${YELLOW}No systemd on this host: the containers will restart on their own, but you need${NC}"
               echo -e "${YELLOW}your init system to run $INSTALL_DIR/start-arbiter.sh at boot.${NC}" ;;
            *) echo -e "${YELLOW}Warning: could not enable start-at-boot (exit $BOOT_SERVICE_RC). Run later, as root:${NC}"
               echo -e "${YELLOW}  $INSTALL_DIR/arbiter-boot-service.sh enable${NC}" ;;
        esac
    else
        echo -e "${BLUE}Skipped. Enable later with: $INSTALL_DIR/arbiter-boot-service.sh enable${NC}"
    fi
fi

# Close the database / UI / AI ports to the internet (2026-10-21 port review: all four
# were reachable from the internet on the hosts it checked). This install already keeps 5432
# unpublished (Chainlink reaches the database by container name), publishes 6688
# on 127.0.0.1 and binds the AI Node to loopback. What is left is the External
# Adapter (8080): the Chainlink bridge reaches it through this host's own address,
# so it cannot be loopback-only; the firewall drops 8080 (and 5432/6688/3000, as a
# second layer) on the public interface only, which leaves the arbiter's own
# traffic alone. Unattended default: yes (a new machine; VA_INSTALL_FIREWALL=n skips).
echo
echo -e "${BLUE}Ports 5432 / 6688 / 3000 / 8080:${NC}"
echo -e "  The database is not published, the Chainlink UI listens on 127.0.0.1 and the AI Node"
echo -e "  on 127.0.0.1. The External Adapter (8080) must stay reachable by the Chainlink container"
echo -e "  through this host's address, so the installer can add iptables rules (kept across reboots"
echo -e "  by a systemd unit, needs sudo) that drop 8080 and the other three on the public network"
echo -e "  interface only. Reach the Chainlink UI from your machine with:"
echo -e "      ssh -L 6688:127.0.0.1:6688 <user>@<this-host>   then open http://localhost:6688"
echo -e "  Undo any time with: $INSTALL_DIR/arbiter-firewall.sh disable"
if [ -x "$INSTALL_DIR/arbiter-firewall.sh" ]; then
    if ask_yes_no "Close these ports on the public interface (iptables rules + systemd unit)?" "" VA_INSTALL_FIREWALL y; then
        FIREWALL_RC=0
        bash "$INSTALL_DIR/arbiter-firewall.sh" enable || FIREWALL_RC=$?
        case "$FIREWALL_RC" in
            0) ;;
            2) echo -e "${YELLOW}No systemd on this host: the rules are active now, but a reboot removes them.${NC}"
               echo -e "${YELLOW}Run $INSTALL_DIR/arbiter-firewall.sh enable from your init system at boot.${NC}" ;;
            *) echo -e "${YELLOW}Warning: could not close the ports (exit $FIREWALL_RC). Run later, as root:${NC}"
               echo -e "${YELLOW}  $INSTALL_DIR/arbiter-firewall.sh enable${NC}" ;;
        esac
    else
        echo -e "${BLUE}Skipped. Close them later with: $INSTALL_DIR/arbiter-firewall.sh enable${NC}"
    fi
fi

# Offer cron-based monitoring + log rotation (P1-B / P2-A, July 2026 incident).
# The watchdog pages the operator within minutes when the Chainlink node's RPC
# pool hits 0 live nodes (the failure mode behind the silent commit-stage
# outages); the rotation job bounds ai-node/ and external-adapter/ logs.
echo
echo -e "${BLUE}Cron-based monitoring and log rotation:${NC}"
echo -e "  - watchdog: every 2 min, checks that all four components are running (containers,"
echo -e "    AI Node, External Adapter), the Chainlink health endpoint, and recent 'No live"
echo -e "    RPC nodes available' log lines; alerts via syslog (plus WATCHDOG_ALERT_WEBHOOK /"
echo -e "    WATCHDOG_ALERT_COMMAND if configured); --self-heal can start what is down"
echo -e "  - log rotation: daily, compresses/prunes ai-node and external-adapter logs"
if ask_yes_no "Install cron entries for the health watchdog and log rotation?" "" VA_INSTALL_CRON y; then
    bash "$INSTALL_DIR/chainlink-health-watchdog.sh" --install-cron 2 || \
        echo -e "${YELLOW}Warning: could not install watchdog cron entry${NC}"
    bash "$INSTALL_DIR/rotate-logs.sh" --install-cron || \
        echo -e "${YELLOW}Warning: could not install log-rotation cron entry${NC}"

    # Optional: report health to the Verdikta arbiter status page. The watchdog
    # then POSTs one JSON event per run (OK heartbeat / ALERT / RECOVERED,
    # keyed by this node's operator address) so the site can show live alerts
    # and flag arbiters whose heartbeats stop. Events are signed locally with
    # the operator owner key (EIP-191 personal message — no transaction, no
    # gas) and verified against owner() on-chain — no shared secret exists.
    echo
    echo -e "${BLUE}The watchdog can also report to the Verdikta arbiter status page"
    echo -e "(https://arbiters.verdikta.org/analytics), where your node shows up with"
    echo -e "live health alerts and heartbeat monitoring. Reports are authenticated"
    echo -e "by signing with your operator owner key — free (no gas), nothing to"
    echo -e "obtain or configure beyond the URL.${NC}"
    if ask_yes_no "Report this arbiter's health to the arbiter status page?" "" VA_STATUS_PAGE_REPORTING y; then
        DEFAULT_WEBHOOK="https://arbiters.verdikta.org/api/alerts"
        prompt_value "Alerts webhook URL [$DEFAULT_WEBHOOK]: " WATCHDOG_WEBHOOK_INPUT VA_STATUS_PAGE_WEBHOOK
        WATCHDOG_WEBHOOK_INPUT="${WATCHDOG_WEBHOOK_INPUT:-$DEFAULT_WEBHOOK}"
        # Write to the install-dir .env (what the watchdog reads at runtime)
        # and the source installer/.env so re-installs keep the setting.
        for _envf in "$INSTALL_DIR/installer/.env" "$INSTALLER_DIR/.env"; do
            [ -f "$_envf" ] || continue
            sed -i.bak '/^WATCHDOG_ALERT_WEBHOOK=/d' "$_envf" && rm -f "${_envf}.bak"
            printf 'WATCHDOG_ALERT_WEBHOOK="%s"\n' "$WATCHDOG_WEBHOOK_INPUT" >> "$_envf"
        done
        echo -e "${GREEN}Status page reporting configured. Your node will appear on the"
        echo -e "Arbiter Alerts card within ~2 minutes of the watchdog cron running"
        echo -e "(after the oracle is registered on-chain).${NC}"
    else
        echo -e "${BLUE}Skipped. To enable later, set WATCHDOG_ALERT_WEBHOOK in"
        echo -e "$INSTALL_DIR/installer/.env${NC}"
    fi
    echo -e "${YELLOW}For direct pages (email/SMS/etc.), you can also set"
    echo -e "WATCHDOG_ALERT_COMMAND in $INSTALL_DIR/installer/.env${NC}"
else
    echo -e "${BLUE}Skipped. You can install them later with:${NC}"
    echo -e "  $INSTALL_DIR/chainlink-health-watchdog.sh --install-cron"
    echo -e "  $INSTALL_DIR/rotate-logs.sh --install-cron"
fi

# Configure logging level
echo -e "${YELLOW}Configuring logging level...${NC}"
echo -e "${BLUE}Choose a logging level for your Verdikta Arbiter services:${NC}"
echo -e "  1) error   - Only error messages"
echo -e "  2) warn    - Warnings and errors (recommended for production)"
echo -e "  3) info    - General information, warnings, and errors (recommended for monitoring)"
echo -e "  4) debug   - Detailed debugging information (recommended for troubleshooting)"
echo

# Function to get log level choice (unattended: VA_LOG_LEVEL accepts 1-4 or the level name)
get_log_level() {
    local log_level="info"  # Default
    local choice
    
    while true; do
        prompt_value "Enter your choice (1-4) [3 for info]: " choice VA_LOG_LEVEL
        case "$choice" in
            1|error) log_level="error"; break;;
            2|warn|warning) log_level="warn"; break;;
            3|""|info) log_level="info"; break;;
            4|debug) log_level="debug"; break;;
            *) echo "Please enter a number between 1-4.";;
        esac
    done
    
    echo "$log_level"
}

LOG_LEVEL=$(get_log_level)
echo -e "${GREEN}Selected log level: $LOG_LEVEL${NC}"

# Update AI Node .env.local file
AI_NODE_ENV_FILE="$INSTALL_DIR/ai-node/.env.local"
if [ -f "$AI_NODE_ENV_FILE" ]; then
    echo -e "${BLUE}Updating AI Node logging configuration...${NC}"
    if grep -q "^LOG_LEVEL=" "$AI_NODE_ENV_FILE"; then
        sed -i.bak "s/^LOG_LEVEL=.*/LOG_LEVEL=$LOG_LEVEL/" "$AI_NODE_ENV_FILE"
    else
        echo "LOG_LEVEL=$LOG_LEVEL" >> "$AI_NODE_ENV_FILE"
    fi
    echo -e "${GREEN}AI Node log level set to: $LOG_LEVEL${NC}"
else
    echo -e "${YELLOW}Warning: AI Node .env.local file not found at $AI_NODE_ENV_FILE${NC}"
fi

# Update External Adapter .env file
ADAPTER_ENV_FILE="$INSTALL_DIR/external-adapter/.env"
if [ -f "$ADAPTER_ENV_FILE" ]; then
    echo -e "${BLUE}Updating External Adapter logging configuration...${NC}"
    if grep -q "^LOG_LEVEL=" "$ADAPTER_ENV_FILE"; then
        sed -i.bak "s/^LOG_LEVEL=.*/LOG_LEVEL=$LOG_LEVEL/" "$ADAPTER_ENV_FILE"
    else
        echo "LOG_LEVEL=$LOG_LEVEL" >> "$ADAPTER_ENV_FILE"
    fi
    echo -e "${GREEN}External Adapter log level set to: $LOG_LEVEL${NC}"
else
    echo -e "${YELLOW}Warning: External Adapter .env file not found at $ADAPTER_ENV_FILE${NC}"
fi

# Final verification of @verdikta/common versions in installed components
echo -e "${BLUE}Final verification of @verdikta/common versions in installed components...${NC}"
INSTALLED_AI_NODE_VERSION=""
INSTALLED_ADAPTER_VERSION=""

if [ -d "$INSTALL_DIR/ai-node" ]; then
    INSTALLED_AI_NODE_VERSION=$(cd "$INSTALL_DIR/ai-node" && npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}' || echo "not found")
fi

if [ -d "$INSTALL_DIR/external-adapter" ]; then
    INSTALLED_ADAPTER_VERSION=$(cd "$INSTALL_DIR/external-adapter" && npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}' || echo "not found")
fi

echo -e "${BLUE}Installed AI Node @verdikta/common version: $INSTALLED_AI_NODE_VERSION${NC}"
echo -e "${BLUE}Installed External Adapter @verdikta/common version: $INSTALLED_ADAPTER_VERSION${NC}"

if [ "$INSTALLED_AI_NODE_VERSION" = "$INSTALLED_ADAPTER_VERSION" ] && [ "$INSTALLED_AI_NODE_VERSION" != "not found" ]; then
    echo -e "${GREEN}✅ Installation verification passed: Both components have matching @verdikta/common versions ($INSTALLED_AI_NODE_VERSION)${NC}"
    echo -e "${GREEN}✅ Latest ClassID model pool data is available in both components${NC}"
else
    echo -e "${YELLOW}⚠️  Installation verification warning: Version mismatch detected${NC}"
    echo -e "${YELLOW}   AI Node: $INSTALLED_AI_NODE_VERSION${NC}"
    echo -e "${YELLOW}   External Adapter: $INSTALLED_ADAPTER_VERSION${NC}"
    echo -e "${YELLOW}   This may cause compatibility issues. Consider running the update utility manually.${NC}"
fi

# The same-version check over all three that judge a claim, the Code Runner with them.
if ! node "$UTIL_DIR/common-pin.js" --agree "$INSTALL_DIR"; then
    echo -e "${YELLOW}⚠️  The components do not pin one @verdikta/common release: code review stays refused until they do.${NC}"
fi

fi  # End of NEED_POST_INSTALLATION conditional block

# Optional: Fund Chainlink keys automatically
if [ "$SKIP_TO_REGISTRATION" = "false" ]; then
    # Only offer funding during fresh installation, not during registration resume
    echo
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}  Optional: Automatic Chainlink Key Funding${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo
    echo -e "${BLUE}Your Chainlink keys need native ETH to pay for gas fees.${NC}"
    echo -e "${BLUE}Without funding, your oracle cannot process arbitration requests.${NC}"
    echo
    
    # Determine recommended amount based on network
    if [ "$NETWORK_TYPE" = "testnet" ]; then
        RECOMMENDED_AMOUNT="0.005"
        CURRENCY_NAME="Base Sepolia ETH"
        FUNDING_INFO="This is free testnet currency from faucets."
    else
        RECOMMENDED_AMOUNT="0.001"   # ~1,000 fulfilments at Base gas; fees accrue to the owner, keys only spend (#58)
        CURRENCY_NAME="Base ETH"
        FUNDING_INFO="This will use real ETH from your wallet."
    fi
    
    echo -e "${BLUE}Recommended funding: $RECOMMENDED_AMOUNT $CURRENCY_NAME per key${NC}"
    echo -e "${BLUE}Your installation has keys that need funding.${NC}"
    echo -e "${YELLOW}Note: $FUNDING_INFO${NC}"
    echo
    
    if ask_yes_no "Would you like to automatically fund your Chainlink keys now?" "" VA_FUND_KEYS n; then
        echo
        echo -e "${BLUE}Automatic Funding Configuration${NC}"
        echo -e "${BLUE}Recommended amount: $RECOMMENDED_AMOUNT $CURRENCY_NAME per key${NC}"
        echo -e "${BLUE}This amount provides approximately 50 arbitration queries worth of gas.${NC}"
        echo
        
        # Ask if user wants to use recommended amount or custom amount
        echo -e "${BLUE}Funding options:${NC}"
        echo -e "${BLUE}  1) Use recommended amount ($RECOMMENDED_AMOUNT $CURRENCY_NAME per key)${NC}"
        echo -e "${BLUE}  2) Specify custom amount${NC}"
        echo -e "${BLUE}  3) Skip automatic funding${NC}"
        echo
        
        # Unattended: VA_FUND_AMOUNT set -> custom amount; unset -> recommended amount.
        if unattended_mode && [ -n "${VA_FUND_AMOUNT:-}" ]; then
            UNATTENDED_FUNDING_CHOICE=2
        else
            UNATTENDED_FUNDING_CHOICE=1
        fi
        while true; do
            prompt_value "Choose option (1-3) [1]: " funding_choice "" "$UNATTENDED_FUNDING_CHOICE"
            
            # Default to option 1 if empty
            if [ -z "$funding_choice" ]; then
                funding_choice=1
            fi
            
            case "$funding_choice" in
                1)
                    FUNDING_AMOUNT="$RECOMMENDED_AMOUNT"
                    echo -e "${GREEN}Using recommended amount: $FUNDING_AMOUNT $CURRENCY_NAME per key${NC}"
                    break
                    ;;
                2)
                    while true; do
                        prompt_value "Enter custom amount per key (in $CURRENCY_NAME): " custom_amount VA_FUND_AMOUNT
                        
                        if [[ "$custom_amount" =~ ^[0-9]+\.?[0-9]*$ ]] && (( $(echo "$custom_amount > 0" | bc -l) )); then
                            FUNDING_AMOUNT="$custom_amount"
                            echo -e "${GREEN}Using custom amount: $FUNDING_AMOUNT $CURRENCY_NAME per key${NC}"
                            break 2
                        else
                            echo -e "${RED}Please enter a valid positive number${NC}"
                        fi
                    done
                    ;;
                3)
                    echo -e "${BLUE}Skipping automatic funding.${NC}"
                    FUNDING_AMOUNT=""
                    break
                    ;;
                *)
                    echo -e "${RED}Invalid choice. Please enter 1, 2, or 3.${NC}"
                    ;;
            esac
        done
        
        if [ -n "$FUNDING_AMOUNT" ]; then
            echo
            echo -e "${YELLOW}⚠ IMPORTANT: This will transfer $CURRENCY_NAME from your deployment wallet.${NC}"
            echo -e "${YELLOW}⚠ Your wallet will be charged for both the funding amount and gas fees.${NC}"
            echo
            
            if ask_yes_no "Proceed with automatic funding?" "" "" y; then
                echo -e "${BLUE}Starting automatic funding process...${NC}"
                echo
                
                # Run the funding script
                if bash "$SCRIPT_DIR/fund-chainlink-keys.sh" --amount "$FUNDING_AMOUNT" --force; then
                    echo
                    echo -e "${GREEN}✓ Automatic funding completed successfully!${NC}"
                    echo -e "${GREEN}✓ Your Chainlink keys are now funded and ready for operation.${NC}"
                    KEYS_FUNDED=true
                else
                    echo
                    echo -e "${YELLOW}⚠ Automatic funding encountered issues.${NC}"
                    echo -e "${BLUE}You can retry funding later using:${NC}"
                    echo -e "${GREEN}  $INSTALL_DIR/fund-chainlink-keys.sh${NC}"
                    KEYS_FUNDED=false
                fi
            else
                echo -e "${BLUE}Automatic funding cancelled.${NC}"
                KEYS_FUNDED=false
            fi
        else
            KEYS_FUNDED=false
        fi
    else
        echo -e "${BLUE}Skipping automatic funding.${NC}"
        KEYS_FUNDED=false
    fi
    
    if [ "$KEYS_FUNDED" = "false" ]; then
        echo
        echo -e "${YELLOW}📌 IMPORTANT: Manual Funding Required${NC}"
        echo -e "${YELLOW}Your Chainlink keys need $CURRENCY_NAME to operate.${NC}"
        echo
        echo -e "${BLUE}You can fund your keys later using:${NC}"
        echo -e "${GREEN}  $INSTALL_DIR/fund-chainlink-keys.sh${NC}"
        echo
        echo -e "${BLUE}Or manually send $CURRENCY_NAME to each key address listed in:${NC}"
        echo -e "${GREEN}  $INSTALL_DIR/installer/.contracts${NC}"
        echo
        echo -e "${BLUE}Recommended amount: $RECOMMENDED_AMOUNT $CURRENCY_NAME per key${NC}"
    fi
fi

# Optional phase: the code-review sandbox (design §16). Before the services start, so the adapter
# reads its settings at its first start. Needed only to judge stake claims; a node registers on a
# code class after this, with register-oracle.sh. It never restarts Docker. Read with `|| rc=$?`:
# this script runs under set -e, and a sandbox that does not finish does not end an install.
if [ -x "$INSTALL_DIR/code-review-sandbox.sh" ] && [ "$SKIP_TO_REGISTRATION" = "false" ]; then
    echo
    echo -e "${BLUE}Code-review sandbox (optional; needed only to judge stake claims): gVisor, a separate${NC}"
    echo -e "${BLUE}Docker daemon on a fixed-size ${VA_CODE_REVIEW_DISK_GB:-40} GB disk image, the code runner, and a conformance${NC}"
    echo -e "${BLUE}self-test. About +2 vCPU and +4 GB of RAM while judging. It needs sudo and a few minutes.${NC}"
    if ask_yes_no "Install the code-review sandbox?" "n" VA_INSTALL_CODE_REVIEW_SANDBOX n; then
        CODE_REVIEW_ENABLE_RC=0
        bash "$INSTALL_DIR/code-review-sandbox.sh" enable || CODE_REVIEW_ENABLE_RC=$?
        if [ "$CODE_REVIEW_ENABLE_RC" != "0" ]; then
            echo -e "${YELLOW}Warning: the code-review sandbox did not finish (exit $CODE_REVIEW_ENABLE_RC). The arbiter is not affected.${NC}"
            echo -e "${YELLOW}After fixing the cause, run: $INSTALL_DIR/code-review-sandbox.sh enable${NC}"
        fi
    else
        echo -e "${BLUE}Skipped. Install it later with: $INSTALL_DIR/code-review-sandbox.sh enable${NC}"
    fi
fi

# Ask if user wants to start services now (this should happen in both normal and resume modes)
echo
if [ "$SKIP_TO_REGISTRATION" = "true" ]; then
    # Check registration status for resume mode
    if [ -f "$INSTALLER_DIR/.registration_state" ]; then
        source "$INSTALLER_DIR/.registration_state"
        if [ "$REGISTRATION_SUCCESS" = "true" ]; then
            echo -e "${GREEN}Registration completed successfully!${NC}"
        else
            echo -e "${YELLOW}Registration step completed. Check the output above for status.${NC}"
        fi
    fi
    echo -e "${BLUE}Your Verdikta Arbiter services are ready.${NC}"
else
    echo -e "${YELLOW}Installation complete! Your services are now ready to start.${NC}"
fi
echo -e "${BLUE}Would you like to start the Verdikta Arbiter services now?${NC}"
echo -e "${BLUE}This will start the AI Node, External Adapter, and Chainlink Node.${NC}"
echo

# ask_yes_no function is now defined at the top of this script

SERVICES_STARTED_FOR_DOCTOR=0
if ask_yes_no "Start Verdikta Arbiter services?" "" VA_START_SERVICES y; then
    echo -e "${BLUE}Starting Verdikta Arbiter services...${NC}"
    echo -e "${BLUE}This may take a few minutes for all services to fully initialize.${NC}"
    
    # Start all services using the management script from target directory
    # (it waits, bounded, for the AI Node's /api/health before returning —
    # issue #23 — so the doctor run that follows sees a warmed-up node).
    "$INSTALL_DIR/start-arbiter.sh"
    
    echo -e "${GREEN}Verdikta Arbiter services have been started!${NC}"
    echo -e "${BLUE}You can check the status with: $INSTALL_DIR/arbiter-status.sh${NC}"
    SERVICES_STARTED_FOR_DOCTOR=1
else
    echo -e "${BLUE}Services are not running. You can start them later with:${NC}"
    echo -e "  $INSTALL_DIR/start-arbiter.sh"
fi

# Success!
echo -e "${GREEN}"
echo "===================================================="
if [ "$SKIP_TO_REGISTRATION" = "true" ]; then
    echo "  Verdikta Arbiter Oracle Registration Complete!"
else
    echo "  Verdikta Arbiter Node Installation Complete!"
fi
echo "===================================================="
echo -e "${NC}"
if [ "$SKIP_TO_REGISTRATION" = "true" ]; then
    echo "Oracle registration process completed."
    
    # Check final registration status
    if [ -f "$INSTALLER_DIR/.registration_state" ]; then
        source "$INSTALLER_DIR/.registration_state"
        if [ "$REGISTRATION_SUCCESS" = "true" ]; then
            echo -e "${GREEN}Your oracle has been successfully registered with the dispatcher!${NC}"
        else
            echo -e "${YELLOW}Registration may have encountered issues. Please check the output above.${NC}"
        fi
    fi
else
    echo "Congratulations! Your Verdikta Arbiter Node has been successfully installed."
fi
echo 
echo "Access your services at:"
echo "  - AI Node:         http://localhost:3000"
echo "  - External Adapter: http://localhost:8080 (with Verdikta Common Library)"
echo "  - Chainlink Node:   http://localhost:6688  (this host only; from your machine: ssh -L 6688:127.0.0.1:6688 <user>@<this-host>)"
echo
echo "All utility scripts are available in: $INSTALL_DIR/installer/util/"
echo "For troubleshooting, consult the documentation in the installer/docs directory."
echo "To back up your installation, run: bash $INSTALL_DIR/installer/util/backup-restore.sh backup"
echo "To check arbiter health: bash $INSTALL_DIR/arbiter-doctor.sh"

# The Chainlink credential files (secrets.toml, .api): where they could not be made private to
# the operator and the container, say so here, in the summary, not in one line that scrolled
# past during setup-chainlink.sh (second review 2026-12-09, item 3). The doctor repeats it.
if [ -f "$INSTALLER_DIR/lib/private-files.sh" ] && [ -n "${NETWORK_TYPE:-}" ] && [ -d "$HOME/.chainlink-${NETWORK_TYPE}" ]; then
    # shellcheck source=../lib/private-files.sh
    source "$INSTALLER_DIR/lib/private-files.sh"
    CREDENTIAL_FILES_NOTE="$(report_container_private_files "$HOME/.chainlink-${NETWORK_TYPE}")" || echo -e "\n${YELLOW}${CREDENTIAL_FILES_NOTE}${NC}"
fi

# Post-install invariants check — best-effort, advisory only.
# Only runs if services were actually started: otherwise every service check
# would FAIL purely because nothing is listening.
if [ -x "$INSTALL_DIR/arbiter-doctor.sh" ]; then
    if [ "${SERVICES_STARTED_FOR_DOCTOR:-0}" = "1" ]; then
        # Brief settling time for the services; start-arbiter.sh has already
        # waited for the AI Node's /api/health.
        echo ""
        echo -e "${BLUE}Letting services settle for 15s before health check...${NC}"
        sleep 15
        echo -e "${BLUE}Running post-install health check ($INSTALL_DIR/arbiter-doctor.sh --quiet)...${NC}"
        if "$INSTALL_DIR/arbiter-doctor.sh" --quiet; then
            echo -e "${GREEN}Post-install health check: HEALTHY${NC}"
        else
            cc=$?
            case "$cc" in
                1) echo -e "${YELLOW}Post-install health check: WARNINGS (exit 1). Review output above.${NC}" ;;
                2) echo -e "${RED}Post-install health check: FAILURES (exit 2). Install completed but the arbiter is not operational. Run: $INSTALL_DIR/arbiter-doctor.sh --fix${NC}" ;;
                3) echo -e "${RED}Post-install health check: CRITICAL (exit 3). Install completed but the arbiter cannot function. Run: $INSTALL_DIR/arbiter-doctor.sh --fix${NC}" ;;
                *) echo -e "${YELLOW}Post-install health check returned exit $cc${NC}" ;;
            esac
        fi
    else
        echo ""
        echo -e "${BLUE}Skipping post-install health check (services were not started).${NC}"
        echo -e "${BLUE}After you start the arbiter, run: $INSTALL_DIR/arbiter-doctor.sh${NC}"
    fi
fi
echo ""
echo "ClassID Model Pool Integration:"
echo "  - Your AI Node has been configured with ClassID model pools"
echo "  - To reconfigure model pools: cd $INSTALL_DIR/ai-node && npm run integrate-classid"
echo "  - To test ClassID integration: cd $INSTALL_DIR/ai-node && npm run test-classid"
echo ""
if [ "$KEYS_FUNDED" != "true" ]; then
    echo "NEXT STEPS:"
    echo "  1. Fund your Chainlink keys: $INSTALL_DIR/fund-chainlink-keys.sh"
    echo "  2. Start your services: $INSTALL_DIR/start-arbiter.sh"
    echo ""
fi
echo "Thank you for using Verdikta Arbiter Node!"
