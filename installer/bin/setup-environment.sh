#!/bin/bash

# Verdikta Validator Node - Environment Setup Script
# Installs and configures all necessary software prerequisites

set -e  # Exit on any error

# Script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
INSTALLER_DIR="$(dirname "$SCRIPT_DIR")"
CONFIG_DIR="$INSTALLER_DIR/config"

# Color definitions
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo -e "${BLUE}Setting up environment for Verdikta Validator Node...${NC}"

# Function to check if a command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# ask_yes_no / prompt_value / prompt_secret come from installer/lib/prompts.sh
if [ ! -f "$INSTALLER_DIR/lib/prompts.sh" ]; then
    echo -e "${RED}Error: prompts library not found at $INSTALLER_DIR/lib/prompts.sh${NC}"
    exit 1
fi
source "$INSTALLER_DIR/lib/prompts.sh"

# Function to detect OS
detect_os() {
    OS="$(uname -s)"
    case "$OS" in
        Linux)
            if [ -f /etc/os-release ]; then
                . /etc/os-release
                OS_ID="$ID"
                OS_VERSION="$VERSION_ID"
                OS_NAME="$PRETTY_NAME"
            else
                OS_ID="unknown"
                OS_VERSION="unknown"
                OS_NAME="Unknown Linux"
            fi
            ;;
        Darwin)
            OS_ID="macos"
            OS_VERSION=$(sw_vers -productVersion)
            OS_NAME="macOS $OS_VERSION"
            ;;
        MINGW*|MSYS*|CYGWIN*)
            OS_ID="windows"
            OS_VERSION="unknown"
            OS_NAME="Windows"
            ;;
        *)
            OS_ID="unknown"
            OS_VERSION="unknown"
            OS_NAME="Unknown OS"
            ;;
    esac
    
    echo -e "${BLUE}Detected OS: $OS_NAME${NC}"
}

# Function to install Node.js by downloading the official binary tarball
install_node_binary() {
    local version="$1"
    local arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64)  arch="x64" ;;
        aarch64) arch="arm64" ;;
        armv7l)  arch="armv7l" ;;
        *)
            echo -e "${RED}Unsupported architecture: $arch${NC}"
            return 1
            ;;
    esac

    local tarball="node-v${version}-linux-${arch}.tar.xz"
    local url="https://nodejs.org/dist/v${version}/${tarball}"
    local tmp_dir
    tmp_dir="$(mktemp -d)"

    echo -e "${BLUE}Downloading Node.js v${version} binary from nodejs.org...${NC}"
    if ! curl -fSL --retry 3 --retry-delay 3 --connect-timeout 15 --max-time 120 -o "${tmp_dir}/${tarball}" "$url"; then
        echo -e "${RED}Failed to download Node.js binary from ${url}${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    echo -e "${BLUE}Extracting and installing Node.js to /usr/local...${NC}"
    if ! sudo tar -xJf "${tmp_dir}/${tarball}" -C /usr/local --strip-components=1; then
        echo -e "${RED}Failed to extract Node.js binary.${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    rm -rf "$tmp_dir"
    hash -r 2>/dev/null || true
    echo -e "${GREEN}Node.js binary installed successfully.${NC}"
    return 0
}

# Function to install Node.js using nvm
install_node() {
    echo -e "${BLUE}Setting up Node.js...${NC}"
    
    # Try loading nvm first so node is on PATH if previously installed via nvm
    if [ -d "$HOME/.nvm" ]; then
        export NVM_DIR="$HOME/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    fi
    
    if command_exists node; then
        NODE_VERSION=$(node --version | cut -d 'v' -f 2)
        NODE_MAJOR=$(echo "$NODE_VERSION" | cut -d'.' -f1)
        NODE_MINOR=$(echo "$NODE_VERSION" | cut -d'.' -f2)
        
        if [ "$NODE_MAJOR" -ge 20 ] && [ "$NODE_MINOR" -ge 18 ]; then
            echo -e "${GREEN}Node.js v$NODE_VERSION is already installed and meets requirements.${NC}"
            return 0
        else
            echo -e "${YELLOW}Node.js v$NODE_VERSION is installed but does not meet requirements (v20.18.0+).${NC}"
            if ! ask_yes_no "Would you like to install Node.js v20.18.1?" "" VA_INSTALL_NODE y; then
                echo -e "${YELLOW}Skipping Node.js installation. This may cause issues later.${NC}"
                return 1
            fi
        fi
    else
        echo -e "${YELLOW}Node.js is not installed.${NC}"
        if ! ask_yes_no "Would you like to install Node.js v20.18.1?" "" VA_INSTALL_NODE y; then
            echo -e "${YELLOW}Skipping Node.js installation. This may cause issues later.${NC}"
            return 1
        fi
    fi
    
    local NODE_TARGET_VERSION="20.18.1"
    local NVM_INSTALLED=false

    # Install nvm if it doesn't exist
    if ! command_exists nvm && [ ! -d "$HOME/.nvm" ]; then
        echo -e "${BLUE}Installing nvm (Node Version Manager)...${NC}"

        local NVM_INSTALL_SUCCESS=false
        local NVM_URL="https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.3/install.sh"
        local MAX_RETRIES=3

        for attempt in $(seq 1 $MAX_RETRIES); do
            echo -e "${BLUE}nvm download attempt $attempt of $MAX_RETRIES...${NC}"
            if curl -o- --retry 2 --retry-delay 3 --connect-timeout 15 --max-time 60 "$NVM_URL" | bash; then
                NVM_INSTALL_SUCCESS=true
                break
            fi
            if [ "$attempt" -lt "$MAX_RETRIES" ]; then
                echo -e "${YELLOW}Attempt $attempt failed. Retrying in 5 seconds...${NC}"
                sleep 5
            fi
        done

        if [ "$NVM_INSTALL_SUCCESS" = "true" ]; then
            export NVM_DIR="$HOME/.nvm"
            [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
            [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

            if command_exists nvm; then
                NVM_INSTALLED=true
            fi
        fi

        if [ "$NVM_INSTALLED" = "false" ]; then
            echo -e "${YELLOW}nvm installation failed. Trying fallback methods...${NC}"
        fi
    else
        # Source nvm if it exists but command isn't available
        if ! command_exists nvm; then
            export NVM_DIR="$HOME/.nvm"
            [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
            [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"
        fi
        if command_exists nvm; then
            NVM_INSTALLED=true
        fi
    fi

    if [ "$NVM_INSTALLED" = "true" ]; then
        echo -e "${BLUE}Installing Node.js v${NODE_TARGET_VERSION} via nvm...${NC}"
        nvm install "$NODE_TARGET_VERSION"
        nvm use "$NODE_TARGET_VERSION"
        nvm alias default "$NODE_TARGET_VERSION"
    else
        # Fallback: install Node.js via NodeSource apt repository (Ubuntu/Debian)
        if [ "$OS_ID" = "ubuntu" ] || [ "$OS_ID" = "debian" ]; then
            echo -e "${BLUE}Attempting Node.js installation via NodeSource apt repository...${NC}"
            local NODESOURCE_SUCCESS=false

            if curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 15 https://deb.nodesource.com/setup_20.x | sudo -E bash - 2>/dev/null; then
                if sudo apt-get install -y nodejs 2>/dev/null; then
                    NODESOURCE_SUCCESS=true
                fi
            fi

            if [ "$NODESOURCE_SUCCESS" = "false" ]; then
                echo -e "${YELLOW}NodeSource apt method failed. Trying direct binary download...${NC}"
                install_node_binary "$NODE_TARGET_VERSION"
            fi
        else
            echo -e "${YELLOW}Trying direct binary download for Node.js...${NC}"
            install_node_binary "$NODE_TARGET_VERSION"
        fi
    fi

    # Verify installation
    if command_exists node; then
        NODE_VERSION=$(node --version)
        echo -e "${GREEN}Successfully installed Node.js $NODE_VERSION${NC}"
        return 0
    else
        echo -e "${RED}Failed to install Node.js. Please install manually.${NC}"
        return 1
    fi
}

# Function to install Docker
install_docker() {
    echo -e "${BLUE}Setting up Docker...${NC}"
    
    if command_exists docker; then
        echo -e "${GREEN}Docker is already installed.${NC}"
        
        # Check if Docker daemon is running
        if ! docker info > /dev/null 2>&1; then
            echo -e "${YELLOW}Docker daemon is not running.${NC}"
            case "$OS_ID" in
                ubuntu|debian)
                    echo -e "${BLUE}Starting Docker daemon...${NC}"
                    sudo systemctl start docker
                    sudo systemctl enable docker
                    ;;
                macos)
                    echo -e "${YELLOW}Please start Docker Desktop manually.${NC}"
                    ;;
                *)
                    echo -e "${YELLOW}Please start Docker daemon manually.${NC}"
                    ;;
            esac
        fi
    else
        echo -e "${YELLOW}Docker is not installed.${NC}"
        if ! ask_yes_no "Would you like to install Docker?" "" VA_INSTALL_DOCKER y; then
            echo -e "${YELLOW}Skipping Docker installation. This may cause issues later.${NC}"
            return 1
        fi
        
        case "$OS_ID" in
            ubuntu|debian)
                echo -e "${BLUE}Installing Docker on Ubuntu/Debian...${NC}"
                # Update package index
                sudo apt-get update
                
                # Install prerequisites. bzip2 is not Docker's: the code-review sandbox unpacks
                # gVisor with it, a minimal server image has none, and code-review-sandbox.sh
                # installs no package (apt can restart Docker). Here no Docker exists yet.
                sudo apt-get install -y \
                    apt-transport-https \
                    bzip2 \
                    ca-certificates \
                    curl \
                    gnupg \
                    lsb-release
                
                # Add Docker's official GPG key
                curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
                
                # Set up the stable repository
                echo \
                    "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu \
                    $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null
                
                # Install Docker Engine
                sudo apt-get update
                sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
                
                # Add user to docker group to run Docker without sudo
                sudo usermod -aG docker $USER
                echo -e "${YELLOW}You may need to log out and log back in for group changes to take effect.${NC}"
                
                # Start and enable Docker service
                sudo systemctl start docker
                sudo systemctl enable docker
                ;;
            macos)
                echo -e "${BLUE}Installing Docker on macOS...${NC}"
                echo -e "${YELLOW}Please download and install Docker Desktop from https://www.docker.com/products/docker-desktop/${NC}"
                echo -e "${YELLOW}After installation, please start Docker Desktop and run this script again.${NC}"
                return 1
                ;;
            *)
                echo -e "${RED}Unsupported OS for automatic Docker installation.${NC}"
                echo -e "${YELLOW}Please install Docker manually following the instructions at https://docs.docker.com/get-docker/${NC}"
                return 1
                ;;
        esac
    fi
    
    # Verify Docker installation
    if command_exists docker && docker info > /dev/null 2>&1; then
        DOCKER_VERSION=$(docker --version | awk '{print $3}' | sed 's/,//')
        echo -e "${GREEN}Successfully verified Docker $DOCKER_VERSION${NC}"
        return 0
    else
        echo -e "${RED}Docker installation could not be verified. Please install Docker manually.${NC}"
        return 1
    fi
}


# ask_yes_no / read_secret (= prompt_secret) come from installer/lib/prompts.sh

# Function to check if a directory contains a Verdikta arbiter installation
is_arbiter_installation() {
    local dir="$1"
    
    # Check for management scripts that indicate an existing installation
    if [ -f "$dir/start-arbiter.sh" ] && [ -f "$dir/stop-arbiter.sh" ] && [ -f "$dir/arbiter-status.sh" ]; then
        return 0
    fi
    
    # Check for component directories that indicate a partial installation
    if [ -d "$dir/ai-node" ] || [ -d "$dir/external-adapter" ] || [ -d "$dir/chainlink-node" ] || [ -d "$dir/arbiter-operator" ]; then
        return 0
    fi
    
    return 1
}

# Function to create installation directory
create_installation_directory() {
    echo -e "${BLUE}Setting up installation directory...${NC}"
    
    while true; do
        # Default installation directory
        INSTALL_DIR="$HOME/verdikta-arbiter-node"
        
        # Ask for custom installation directory
        prompt_value "Installation directory [$INSTALL_DIR]: " custom_dir VA_INSTALL_DIR
        if [ -n "$custom_dir" ]; then
            # A leading ~ or $HOME means the user's home, typed or unattended.
            # Taken literally, the checks below looked at a path that never
            # exists: an existing installation went undetected (never replaced)
            # and a stray 'installer/$HOME/…' directory was created (#57).
            case "$custom_dir" in
                '~')         custom_dir="$HOME" ;;
                '~/'*)       custom_dir="$HOME/${custom_dir#'~/'}" ;;
                '$HOME')     custom_dir="$HOME" ;;
                '$HOME/'*)   custom_dir="$HOME/${custom_dir#'$HOME/'}" ;;
                '${HOME}')   custom_dir="$HOME" ;;
                '${HOME}/'*) custom_dir="$HOME/${custom_dir#'${HOME}/'}" ;;
            esac
            INSTALL_DIR="$custom_dir"
        fi
        
        # Check if directory exists and what it contains
        if [ -d "$INSTALL_DIR" ]; then
            # Check if it's empty
            if [ -z "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]; then
                echo -e "${GREEN}Using empty directory: $INSTALL_DIR${NC}"
                break
            # Check if it contains an existing Verdikta arbiter installation
            elif is_arbiter_installation "$INSTALL_DIR"; then
                echo -e "${YELLOW}Directory $INSTALL_DIR contains an existing Verdikta arbiter installation.${NC}"
                echo -e "${YELLOW}This appears to be a fresh installation rather than an upgrade.${NC}"
                echo
                echo "Options:"
                echo "  1. Overwrite existing installation (all data will be lost)"
                echo "  2. Choose a different directory"
                echo "  3. Cancel installation"
                echo
                # Unattended: VA_EXISTING_INSTALL_ACTION=overwrite -> option 1, anything else -> cancel.
                UNATTENDED_EXISTING_CHOICE=3
                [ "${VA_EXISTING_INSTALL_ACTION:-}" = "overwrite" ] && UNATTENDED_EXISTING_CHOICE=1
                prompt_value "Please choose an option [1-3]: " choice "" "$UNATTENDED_EXISTING_CHOICE"
                
                case "$choice" in
                    1)
                        if ask_yes_no "Are you sure you want to delete $INSTALL_DIR and all its contents?" "" "" y; then
                            echo -e "${YELLOW}Removing existing installation...${NC}"
                            rm -rf "$INSTALL_DIR"
                            mkdir -p "$INSTALL_DIR"
                            echo -e "${GREEN}Created fresh installation directory: $INSTALL_DIR${NC}"
                            break
                        else
                            echo -e "${BLUE}Cancelled overwrite. Please choose a different option.${NC}"
                            continue
                        fi
                        ;;
                    2)
                        echo -e "${BLUE}Please choose a different directory.${NC}"
                        continue
                        ;;
                    3)
                        echo -e "${YELLOW}Installation cancelled by user.${NC}"
                        if unattended_mode; then
                            echo -e "${RED}$INSTALL_DIR already holds an arbiter installation; set VA_EXISTING_INSTALL_ACTION=overwrite to replace it, or choose another VA_INSTALL_DIR.${NC}"
                            exit 1
                        fi
                        exit 0
                        ;;
                    *)
                        echo -e "${RED}Invalid choice. Please enter 1, 2, or 3.${NC}"
                        continue
                        ;;
                esac
            # Directory exists but doesn't appear to be a Verdikta installation
            else
                echo -e "${YELLOW}Directory $INSTALL_DIR exists and contains other files.${NC}"
                if ask_yes_no "Do you want to use this directory anyway? (Existing files may conflict with the installation)" "" VA_USE_NONEMPTY_DIR n; then
                    echo -e "${GREEN}Using existing directory: $INSTALL_DIR${NC}"
                    break
                else
                    if unattended_mode; then
                        echo -e "${RED}$INSTALL_DIR exists and is not empty; set VA_USE_NONEMPTY_DIR=y to use it anyway, or choose another VA_INSTALL_DIR.${NC}"
                        exit 1
                    fi
                    echo -e "${BLUE}Please choose a different directory.${NC}"
                    continue
                fi
            fi
        else
            # Directory doesn't exist, create it
            mkdir -p "$INSTALL_DIR"
            echo -e "${GREEN}Created installation directory: $INSTALL_DIR${NC}"
            break
        fi
    done
    
    # Save installation directory to config file
    echo "INSTALL_DIR=\"$INSTALL_DIR\"" > "$INSTALLER_DIR/.env"
    
    # Create subdirectories (components will be copied later during installation)
    mkdir -p "$INSTALL_DIR/contracts"
    mkdir -p "$INSTALL_DIR/data"
    mkdir -p "$INSTALL_DIR/logs"
    
    echo -e "${GREEN}Installation directory structure created.${NC}"
}

# Function to display ClassID information and help users understand API key requirements
display_classid_info() {
    echo -e "${BLUE}Understanding ClassID Model Pools and API Key Requirements...${NC}"
    echo -e "${BLUE}ClassID Model Pools provide curated AI models for arbitration.${NC}"
    echo -e "${BLUE}Each ClassID requires specific API keys to function.${NC}"
    echo ""
    
    echo -e "${YELLOW}📋 ClassID Overview:${NC}"
    echo -e "${GREEN}• ClassID 128: Commercial Models (OpenAI + Anthropic)${NC}"
    echo -e "${BLUE}  - Requires: OpenAI API Key + Anthropic API Key${NC}"
    echo -e "${BLUE}  - Models: GPT-5, Claude Sonnet 4, and other premium models${NC}"
    echo ""
    echo -e "${GREEN}• ClassID 129: Open-Source Local (Ollama)${NC}"
    echo -e "${BLUE}  - Requires: No API keys (runs locally)${NC}"
    echo -e "${BLUE}  - Models: Llama, DeepSeek, Qwen, Gemma (downloaded locally)${NC}"
    echo ""
    echo -e "${GREEN}• ClassID 130: Open-Source via Hyperbolic API${NC}"
    echo -e "${BLUE}  - Requires: Hyperbolic API Key${NC}"
    echo -e "${BLUE}  - Models: Cost-effective access to open-source models${NC}"
    echo ""
    
    echo -e "${YELLOW}💡 Recommendations:${NC}"
    echo -e "${BLUE}• For open source only: Use ClassID 129 (no API keys needed)${NC}"
    echo -e "${BLUE}• For commercial models: Use ClassID 128 (requires OpenAI + Anthropic keys)${NC}"
    echo -e "${BLUE}• For Hyperbolic API: Use ClassID 130 (requires Hyperbolic API key)${NC}"
    echo -e "${BLUE}• For mixed usage: Multiple ClassIDs (requires respective API keys)${NC}"
    echo -e "${BLUE}• Leave API keys blank if you don't plan to use those providers${NC}"
    echo ""
    
    echo -e "${YELLOW}Note: Detailed model information will be shown after AI Node installation.${NC}"
    echo -e "${YELLOW}For now, configure API keys based on your intended usage above.${NC}"
}

# Function to configure API keys
configure_api_keys() {
    echo -e "${BLUE}Configuring API keys...${NC}"
    
    # Display ClassID information to help users understand what they need
    echo ""
    display_classid_info
    echo ""
    
    # Load existing keys if they exist
    CONFIG_FILE="$INSTALLER_DIR/.api_keys"
    if [ -f "$CONFIG_FILE" ]; then
        source "$CONFIG_FILE"
    fi
    
    # Load existing environment configuration if it exists
    if [ -f "$INSTALLER_DIR/.env" ]; then
        source "$INSTALLER_DIR/.env"
    fi
    # .env and .api_keys are private before the first secret is appended to them, not after
    # (a subshell's umask: the script's own is left alone, see tests/credential-file-modes.test.sh).
    ( umask 077; touch "$INSTALLER_DIR/.env" "$CONFIG_FILE" )
    chmod 600 "$INSTALLER_DIR/.env" "$CONFIG_FILE"
    
    # --- Native Provider Keys ---
    echo -e "${BLUE}Native Provider Keys${NC}"
    echo -e "${YELLOW}Enter API keys for the providers you have accounts with.${NC}"
    echo -e "${YELLOW}Native keys connect directly at each provider's standard rates.${NC}"
    echo -e "${GREEN}Native keys are ALWAYS preferred: whenever a provider has a working native${NC}"
    echo -e "${GREEN}key it is used directly. OpenRouter (entered later) is only a fallback for${NC}"
    echo -e "${GREEN}providers without a working native key.${NC}"
    echo -e "${YELLOW}Leave blank to skip any provider you don't use.${NC}"
    echo ""
    
    # OpenAI API Key
    if [ -z "$OPENAI_API_KEY" ]; then
        prompt_secret "Enter your OpenAI API Key (leave blank to skip): " OPENAI_API_KEY VA_OPENAI_API_KEY
    else
        prompt_secret "Enter your OpenAI API Key (leave blank to use existing key): " new_key VA_OPENAI_API_KEY
        if [ -n "$new_key" ]; then
            OPENAI_API_KEY="$new_key"
        fi
    fi

    # Anthropic API Key
    if [ -z "$ANTHROPIC_API_KEY" ]; then
        prompt_secret "Enter your Anthropic API Key (leave blank to skip): " ANTHROPIC_API_KEY VA_ANTHROPIC_API_KEY
    else
        prompt_secret "Enter your Anthropic API Key (leave blank to use existing key): " new_key VA_ANTHROPIC_API_KEY
        if [ -n "$new_key" ]; then
            ANTHROPIC_API_KEY="$new_key"
        fi
    fi

    # Hyperbolic API Key
    if [ -z "$HYPERBOLIC_API_KEY" ]; then
        prompt_secret "Enter your Hyperbolic API Key (leave blank to skip): " HYPERBOLIC_API_KEY VA_HYPERBOLIC_API_KEY
    else
        prompt_secret "Enter your Hyperbolic API Key (leave blank to use existing key): " new_key VA_HYPERBOLIC_API_KEY
        if [ -n "$new_key" ]; then
            HYPERBOLIC_API_KEY="$new_key"
        fi
    fi

    # xAI API Key (for Grok models)
    if [ -z "$XAI_API_KEY" ]; then
        echo -e "${BLUE}xAI provides access to Grok models (grok-4, grok-4.1, etc.) for advanced reasoning.${NC}"
        echo -e "${BLUE}Get your key at: https://console.x.ai${NC}"
        prompt_secret "Enter your xAI API Key (leave blank to skip): " XAI_API_KEY VA_XAI_API_KEY
    else
        prompt_secret "Enter your xAI API Key (leave blank to use existing key): " new_key VA_XAI_API_KEY
        if [ -n "$new_key" ]; then
            XAI_API_KEY="$new_key"
        fi
    fi

    # --- OpenRouter (optional gap-filler) ---
    echo ""
    echo -e "${BLUE}OpenRouter Gateway (optional)${NC}"
    echo -e "${YELLOW}OpenRouter provides access to any models you don't have native keys for.${NC}"
    echo -e "${YELLOW}This is useful to broaden ClassID coverage without signing up for every provider.${NC}"
    echo -e "${YELLOW}Note: OpenRouter adds a small fee (~5%) on top of standard token costs.${NC}"
    echo -e "${YELLOW}If you already have native keys for all providers above, you can skip this.${NC}"
    echo ""
    if [ -z "$OPENROUTER_API_KEY" ]; then
        prompt_secret "Enter your OpenRouter API Key (leave blank to skip): " OPENROUTER_API_KEY VA_OPENROUTER_API_KEY
    else
        prompt_secret "Enter your OpenRouter API Key (leave blank to use existing key): " new_key VA_OPENROUTER_API_KEY
        if [ -n "$new_key" ]; then
            OPENROUTER_API_KEY="$new_key"
        fi
    fi

    # --- Provider Routing Preference (native-first vs OpenRouter override) ---
    # By default native keys are always preferred; OpenRouter only fills gaps.
    # If the operator supplied BOTH native key(s) AND an OpenRouter key, offer
    # the explicit choice to override native-first and route everything via
    # OpenRouter instead.
    AI_GATEWAY_PREF="native"
    HAS_ANY_NATIVE=0
    if [ -n "$OPENAI_API_KEY" ] || [ -n "$ANTHROPIC_API_KEY" ] || \
       [ -n "$HYPERBOLIC_API_KEY" ] || [ -n "$XAI_API_KEY" ]; then
        HAS_ANY_NATIVE=1
    fi
    if [ "$HAS_ANY_NATIVE" = "1" ] && [ -n "$OPENROUTER_API_KEY" ]; then
        echo ""
        echo -e "${BLUE}Provider Routing Preference${NC}"
        echo -e "${GREEN}You provided native key(s) AND an OpenRouter key.${NC}"
        echo -e "${YELLOW}By default, native keys are ALWAYS used when available; OpenRouter only${NC}"
        echo -e "${YELLOW}covers providers without a working native key (and is typically pricier).${NC}"
        echo ""
        if ask_yes_no "Override native-first and route ALL providers through OpenRouter instead?" "" VA_ROUTE_ALL_VIA_OPENROUTER n; then
            AI_GATEWAY_PREF="openrouter"
            echo -e "${YELLOW}All providers will be routed through OpenRouter (override enabled).${NC}"
        else
            AI_GATEWAY_PREF="native"
            echo -e "${GREEN}Keeping native-first routing (recommended).${NC}"
        fi
    fi

    # --- Infrastructure Keys ---
    echo ""
    echo -e "${BLUE}Infrastructure Keys${NC}"

    # Pinata API Key
    if [ -z "$PINATA_API_KEY" ]; then
        prompt_secret "Enter your Pinata JWT (leave blank to skip): " PINATA_API_KEY VA_PINATA_JWT
    else
        prompt_secret "Enter your Pinata JWT (leave blank to use existing key): " new_key VA_PINATA_JWT
        if [ -n "$new_key" ]; then
            PINATA_API_KEY="$new_key"
        fi
    fi
    
    # Network Selection
    echo -e "${BLUE}Blockchain Network Configuration${NC}"
    echo -e "${YELLOW}Choose which Base network to deploy to:${NC}"
    echo -e "  1) Base Sepolia (Testnet) - Recommended for testing"
    echo -e "  2) Base Mainnet (Production) - Real ETH required"
    
    # Load existing network selection if available
    if [ -n "$DEPLOYMENT_NETWORK" ]; then
        if [ "$DEPLOYMENT_NETWORK" = "base_sepolia" ]; then
            echo -e "${GREEN}Current selection: Base Sepolia (Testnet)${NC}"
        elif [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
            echo -e "${GREEN}Current selection: Base Mainnet${NC}"
        fi
    fi
    
    # Unattended: VA_NETWORK names the network (base_sepolia | base_mainnet).
    UNATTENDED_NETWORK_CHOICE=""
    case "${VA_NETWORK:-}" in
        base_mainnet|mainnet|2) UNATTENDED_NETWORK_CHOICE=2 ;;
        base_sepolia|sepolia|testnet|1|"") UNATTENDED_NETWORK_CHOICE=1 ;;
        *)
            if unattended_mode; then
                unattended_fail VA_NETWORK "Select network" "VA_NETWORK='${VA_NETWORK}' must be base_sepolia or base_mainnet"
            fi
            ;;
    esac
    while true; do
        prompt_value "Select network (1 for Base Sepolia, 2 for Base Mainnet) [1]: " network_choice "" "$UNATTENDED_NETWORK_CHOICE"
        
        # Default to option 1 if empty
        if [ -z "$network_choice" ]; then
            network_choice=1
        fi
        
        case "$network_choice" in
            1)
                DEPLOYMENT_NETWORK="base_sepolia"
                NETWORK_NAME="Base Sepolia"
                NETWORK_CHAIN_ID="84532"
                NETWORK_TYPE="testnet"
                echo -e "${GREEN}Selected: Base Sepolia (Testnet)${NC}"
                break
                ;;
            2)
                DEPLOYMENT_NETWORK="base_mainnet"
                NETWORK_NAME="Base Mainnet"
                NETWORK_CHAIN_ID="8453"
                NETWORK_TYPE="mainnet"
                echo -e "${GREEN}Selected: Base Mainnet${NC}"
                
                # Warning for mainnet
                echo -e "${RED}WARNING: You selected Base Mainnet (production network)${NC}"
                echo -e "${RED}This will require real ETH for gas fees and contract deployment.${NC}"
                echo -e "${RED}Make sure you understand the costs involved.${NC}"
                
                if ! ask_yes_no "Are you sure you want to use Base Mainnet?" "" "" y; then
                    echo -e "${YELLOW}Switching back to network selection...${NC}"
                    continue
                fi
                break
                ;;
            *)
                echo -e "${RED}Invalid choice. Please enter 1 or 2.${NC}"
                ;;
        esac
    done

    # RPC Endpoint Configuration
    echo -e "${BLUE}RPC Endpoint Configuration${NC}"
    echo -e "${YELLOW}RPC endpoints are required for Chainlink and contract deployment.${NC}"
    echo -e "${YELLOW}For best reliability, configure multiple RPC endpoints.${NC}"
    echo ""
    echo -e "${BLUE}Choose how to configure your RPC endpoints:${NC}"
    echo -e "  1) Enter an Infura API Key (endpoints will be generated automatically)"
    echo -e "  2) Enter custom RPC URLs (Alchemy, QuickNode, your own Infura URLs, etc.)"
    echo ""

    normalize_rpc_list() {
        local raw="$1"
        # Trim spaces and remove trailing semicolons
        raw="$(echo "$raw" | tr -d ' ' | sed 's/;*$//')"
        echo "$raw"
    }

    # Try to extract an Infura API key from a list of URLs (for backward compat with scripts that use it)
    extract_infura_key_from_urls() {
        local urls="$1"
        local key=""
        IFS=';' read -r -a url_array <<< "$urls"
        for url in "${url_array[@]}"; do
            if echo "$url" | grep -q "infura.io/v3/"; then
                key="$(echo "$url" | sed 's|.*infura.io/v3/||' | sed 's|[/?].*||')"
                if [ -n "$key" ]; then
                    echo "$key"
                    return 0
                fi
            fi
            if echo "$url" | grep -q "infura.io/ws/v3/"; then
                key="$(echo "$url" | sed 's|.*infura.io/ws/v3/||' | sed 's|[/?].*||')"
                if [ -n "$key" ]; then
                    echo "$key"
                    return 0
                fi
            fi
        done
        echo ""
    }

    # Unattended: VA_RPC_HTTP_URLS/VA_RPC_WS_URLS -> option 2, else VA_INFURA_API_KEY -> option 1.
    UNATTENDED_RPC_CHOICE=2
    if [ -z "${VA_RPC_HTTP_URLS:-}" ] && [ -n "${VA_INFURA_API_KEY:-}" ]; then
        UNATTENDED_RPC_CHOICE=1
    fi
    while true; do
        prompt_value "Select option (1 or 2) [2]: " rpc_method_choice "" "$UNATTENDED_RPC_CHOICE"
        if [ -z "$rpc_method_choice" ]; then
            rpc_method_choice=2
        fi

        case "$rpc_method_choice" in
            1)
                # Infura key path: auto-generate endpoints
                echo ""
                echo -e "${BLUE}Infura will provide HTTP and WebSocket RPC endpoints for your selected network.${NC}"
                echo -e "${YELLOW}Get your key at: https://app.infura.io${NC}"
                if [ -z "$INFURA_API_KEY" ]; then
                    prompt_secret "Enter your Infura API Key: " INFURA_API_KEY VA_INFURA_API_KEY
                else
                    prompt_secret "Enter your Infura API Key (leave blank to use existing key): " new_key VA_INFURA_API_KEY
                    if [ -n "$new_key" ]; then
                        INFURA_API_KEY="$new_key"
                    fi
                fi

                if [ -z "$INFURA_API_KEY" ]; then
                    echo -e "${RED}Error: Infura API Key is required for this option.${NC}"
                    continue
                fi

                if [ "$DEPLOYMENT_NETWORK" = "base_sepolia" ]; then
                    BASE_SEPOLIA_RPC_HTTP_URLS="https://base-sepolia.infura.io/v3/$INFURA_API_KEY"
                    BASE_SEPOLIA_RPC_WS_URLS="wss://base-sepolia.infura.io/ws/v3/$INFURA_API_KEY"
                    echo -e "${GREEN}Generated Base Sepolia RPC endpoints from Infura key.${NC}"
                else
                    BASE_MAINNET_RPC_HTTP_URLS="https://base-mainnet.infura.io/v3/$INFURA_API_KEY"
                    BASE_MAINNET_RPC_WS_URLS="wss://base-mainnet.infura.io/ws/v3/$INFURA_API_KEY"
                    echo -e "${GREEN}Generated Base Mainnet RPC endpoints from Infura key.${NC}"
                fi
                break
                ;;
            2)
                # Custom URLs path
                echo ""
                echo -e "${YELLOW}Provide semicolon-separated HTTP and WS URLs (no spaces).${NC}"
                echo -e "${YELLOW}Example: https://base-sepolia.g.alchemy.com/v2/KEY;https://other-rpc.example.com${NC}"
                echo ""

                if [ "$DEPLOYMENT_NETWORK" = "base_sepolia" ]; then
                    NETWORK_LABEL="Base Sepolia"
                else
                    NETWORK_LABEL="Base Mainnet"
                fi

                echo -e "${BLUE}${NETWORK_LABEL} RPC endpoints:${NC}"
                prompt_value "Enter HTTP RPC URLs (semicolon-separated): " http_input VA_RPC_HTTP_URLS
                prompt_value "Enter WS RPC URLs (semicolon-separated): " ws_input VA_RPC_WS_URLS

                http_input="$(normalize_rpc_list "$http_input")"
                ws_input="$(normalize_rpc_list "$ws_input")"

                if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
                    echo -e "${RED}Error: Both HTTP and WS URL lists are required.${NC}"
                    prompt_value "Enter HTTP RPC URLs (semicolon-separated): " http_input VA_RPC_HTTP_URLS
                    prompt_value "Enter WS RPC URLs (semicolon-separated): " ws_input VA_RPC_WS_URLS
                    http_input="$(normalize_rpc_list "$http_input")"
                    ws_input="$(normalize_rpc_list "$ws_input")"
                    if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
                        echo -e "${RED}Error: Both HTTP and WS URL lists are required.${NC}"
                        exit 1
                    fi
                fi

                if [ "$DEPLOYMENT_NETWORK" = "base_sepolia" ]; then
                    BASE_SEPOLIA_RPC_HTTP_URLS="$http_input"
                    BASE_SEPOLIA_RPC_WS_URLS="$ws_input"
                else
                    BASE_MAINNET_RPC_HTTP_URLS="$http_input"
                    BASE_MAINNET_RPC_WS_URLS="$ws_input"
                fi

                # Auto-extract Infura key from URLs if present (used by some utility scripts)
                extracted_key="$(extract_infura_key_from_urls "$http_input")"
                if [ -z "$extracted_key" ]; then
                    extracted_key="$(extract_infura_key_from_urls "$ws_input")"
                fi
                if [ -n "$extracted_key" ]; then
                    INFURA_API_KEY="$extracted_key"
                    echo -e "${GREEN}Detected Infura API key from your URLs (saved for utility scripts).${NC}"
                fi
                break
                ;;
            *)
                echo -e "${RED}Invalid choice. Please enter 1 or 2.${NC}"
                ;;
        esac
    done
    
    # Display network-specific requirements
    if [ "$NETWORK_TYPE" = "testnet" ]; then
        echo -e "${YELLOW}Note: You need to provide a private key for a wallet with Base Sepolia ETH for contract deployment.${NC}"
        echo -e "${YELLOW}You can get Base Sepolia ETH from: https://www.alchemy.com/faucets/base-sepolia${NC}"
    else
        echo -e "${YELLOW}Note: You need to provide a private key for a wallet with Base Mainnet ETH for contract deployment.${NC}"
        echo -e "${YELLOW}Estimated gas costs: ~0.01-0.05 ETH for full deployment${NC}"
    fi
    echo -e "${YELLOW}IMPORTANT: Never use your main wallet key. Use a testing wallet with minimal funds.${NC}"
    echo -e "${YELLOW}NOTE: Do NOT include the '0x' prefix - Truffle does not expect it.${NC}"
    
    # Wallet Private Key
    if [ -z "$PRIVATE_KEY" ]; then
        prompt_secret "Enter your wallet private key for contract deployment (without 0x prefix): " PRIVATE_KEY VA_PRIVATE_KEY
        
        # Validate private key format (without 0x prefix)
        while [[ ! "$PRIVATE_KEY" =~ ^[a-fA-F0-9]{64}$ ]]; do
            echo -e "${RED}Error: Invalid private key format. It should be a 64-character hex string without 0x prefix.${NC}"
            prompt_secret "Enter your wallet private key (without 0x prefix): " PRIVATE_KEY VA_PRIVATE_KEY
        done
    else
        prompt_secret "Enter your wallet private key (leave blank to use existing key): " new_key VA_PRIVATE_KEY
        if [ -n "$new_key" ]; then
            # Validate new key if provided
            while [[ ! "$new_key" =~ ^[a-fA-F0-9]{64}$ ]]; do
                echo -e "${RED}Error: Invalid private key format. It should be a 64-character hex string without 0x prefix.${NC}"
                prompt_secret "Enter your wallet private key (without 0x prefix): " new_key VA_PRIVATE_KEY
                
                # If empty, keep existing
                if [ -z "$new_key" ]; then
                    break
                fi
            done
            
            if [ -n "$new_key" ]; then
                PRIVATE_KEY="$new_key"
            fi
        fi
    fi
    
    # Save API keys
    cat > "$CONFIG_FILE" << EOL
# Note: GitHub Token is temporarily required while repositories are private
# GITHUB_TOKEN="$GITHUB_TOKEN" # Removed
OPENROUTER_API_KEY="$OPENROUTER_API_KEY"
OPENAI_API_KEY="$OPENAI_API_KEY"
ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY"
HYPERBOLIC_API_KEY="$HYPERBOLIC_API_KEY"
XAI_API_KEY="$XAI_API_KEY"
INFURA_API_KEY="$INFURA_API_KEY"
PINATA_API_KEY="$PINATA_API_KEY"
# Provider routing preference: native (native-first, default) or openrouter (route all via OpenRouter)
AI_GATEWAY_PREF="${AI_GATEWAY_PREF:-native}"
EOL
    chmod 600 "$CONFIG_FILE"
    
    # Save private key separately in the .env file for better security
    if [ -n "$PRIVATE_KEY" ]; then
        # Append to .env file, creating it if it doesn't exist
        if grep -q "PRIVATE_KEY=" "$INSTALLER_DIR/.env" 2>/dev/null; then
            # Update existing private key entry
            sed -i "s/PRIVATE_KEY=.*/PRIVATE_KEY=\"$PRIVATE_KEY\"/" "$INSTALLER_DIR/.env"
        else
            # Append new private key entry
            echo "PRIVATE_KEY=\"$PRIVATE_KEY\"" >> "$INSTALLER_DIR/.env"
        fi
        
        # Set restrictive permissions on .env file
        chmod 600 "$INSTALLER_DIR/.env"
        echo -e "${GREEN}Private key saved securely to .env.${NC}"
    fi

    # Save Infura API Key to .env file as optional fallback
    if [ -n "$INFURA_API_KEY" ]; then
        if grep -q "INFURA_API_KEY=" "$INSTALLER_DIR/.env" 2>/dev/null; then
            sed -i "s/INFURA_API_KEY=.*/INFURA_API_KEY=\"$INFURA_API_KEY\"/" "$INSTALLER_DIR/.env"
        else
            echo "INFURA_API_KEY=\"$INFURA_API_KEY\"" >> "$INSTALLER_DIR/.env"
        fi
        chmod 600 "$INSTALLER_DIR/.env"
        echo -e "${GREEN}Infura API Key saved to .env (optional fallback).${NC}"
    fi
    
    # Save network configuration to .env file
    if [ -n "$DEPLOYMENT_NETWORK" ]; then
        # Update or add each network configuration variable
        for var in DEPLOYMENT_NETWORK NETWORK_NAME NETWORK_CHAIN_ID NETWORK_TYPE; do
            var_value=$(eval echo \$$var)
            if grep -q "^$var=" "$INSTALLER_DIR/.env" 2>/dev/null; then
                sed -i "s/^$var=.*/$var=\"$var_value\"/" "$INSTALLER_DIR/.env"
            else
                echo "$var=\"$var_value\"" >> "$INSTALLER_DIR/.env"
            fi
        done
        chmod 600 "$INSTALLER_DIR/.env"
        echo -e "${GREEN}Network configuration saved to .env (Network: $NETWORK_NAME).${NC}"
    fi

    # Save RPC endpoint configuration to .env file (using grep+temp file to avoid sed issues with URLs)
    save_env_var() {
        local var_name="$1"
        local var_val="$2"
        local env_file="$3"
        
        if [ -z "$var_val" ]; then
            return
        fi
        
        # .env holds the owner's private key. The rewrite used to go through "${env_file}.tmp"
        # created with the caller's umask and moved over .env: the chmod 600 above was undone and
        # the key was world-readable from then on (review 2026-12-09, M13). The copy is a mktemp
        # file beside .env (0600 from creation), and .env is 0600 when this returns.
        local env_tmp
        env_tmp="$(mktemp "${env_file}.XXXXXXXX")" || return 1
        if [ -f "$env_file" ]; then
            grep -v "^$var_name=" "$env_file" > "$env_tmp" 2>/dev/null || true
        fi
        echo "$var_name=\"$var_val\"" >> "$env_tmp"
        chmod 600 "$env_tmp"
        mv -f "$env_tmp" "$env_file"
    }
    
    for var in BASE_SEPOLIA_RPC_HTTP_URLS BASE_SEPOLIA_RPC_WS_URLS BASE_MAINNET_RPC_HTTP_URLS BASE_MAINNET_RPC_WS_URLS; do
        var_value=$(eval echo \"\$$var\")
        if [ -n "$var_value" ]; then
            save_env_var "$var" "$var_value" "$INSTALLER_DIR/.env"
        fi
    done

    # Save first HTTP RPC URL as the default Hardhat RPC URL for deployments
    first_from_list() {
        local list="$1"
        if [ -z "$list" ]; then
            echo ""
            return
        fi
        echo "$list" | cut -d';' -f1
    }

    if [ -n "$BASE_SEPOLIA_RPC_HTTP_URLS" ]; then
        BASE_SEPOLIA_RPC_URL="$(first_from_list "$BASE_SEPOLIA_RPC_HTTP_URLS")"
        if [ -n "$BASE_SEPOLIA_RPC_URL" ]; then
            save_env_var "BASE_SEPOLIA_RPC_URL" "$BASE_SEPOLIA_RPC_URL" "$INSTALLER_DIR/.env"
        fi
    fi

    if [ -n "$BASE_MAINNET_RPC_HTTP_URLS" ]; then
        BASE_MAINNET_RPC_URL="$(first_from_list "$BASE_MAINNET_RPC_HTTP_URLS")"
        if [ -n "$BASE_MAINNET_RPC_URL" ]; then
            save_env_var "BASE_MAINNET_RPC_URL" "$BASE_MAINNET_RPC_URL" "$INSTALLER_DIR/.env"
        fi
    fi
    
    # Configure Verdikta Common Library version
    echo -e "${BLUE}Verdikta Common Library Configuration${NC}"
    echo -e "${YELLOW}The External Adapter uses the Verdikta Common Library for shared utilities.${NC}"
    echo -e "${YELLOW}Available versions: 'latest' (stable, recommended) or 'beta' (testing)${NC}"
    
    VERDIKTA_COMMON_VERSION="${VERDIKTA_COMMON_VERSION:-latest}"
    prompt_value "Verdikta Common Library version [latest]: " user_version VA_VERDIKTA_COMMON_VERSION
    if [ -n "$user_version" ]; then
        VERDIKTA_COMMON_VERSION="$user_version"
    fi
    
    # Save Verdikta Common version preference
    if grep -q "VERDIKTA_COMMON_VERSION=" "$INSTALLER_DIR/.env" 2>/dev/null; then
        sed -i "s/VERDIKTA_COMMON_VERSION=.*/VERDIKTA_COMMON_VERSION=\"$VERDIKTA_COMMON_VERSION\"/" "$INSTALLER_DIR/.env"
    else
        echo "VERDIKTA_COMMON_VERSION=\"$VERDIKTA_COMMON_VERSION\"" >> "$INSTALLER_DIR/.env"
    fi
    echo -e "${GREEN}Verdikta Common Library version ($VERDIKTA_COMMON_VERSION) saved to configuration.${NC}"
    
    # Configure Justification Model
    echo ""
    echo -e "${BLUE}Justification Model Configuration${NC}"
    echo -e "${YELLOW}Choose which AI model to use for generating final justifications:${NC}"
    echo -e "${YELLOW}This model combines individual model responses into a coherent explanation.${NC}"
    echo ""
    
    # Determine whether OpenRouter covers commercial models
    HAS_OPENROUTER="false"
    if [ -n "$OPENROUTER_API_KEY" ]; then
        HAS_OPENROUTER="true"
    fi

    # Display available justification models with updated options
    echo -e "${BLUE}Available Justification Models:${NC}"
    if [ "$HAS_OPENROUTER" = "true" ]; then
        echo -e "  1) gpt-5-nano-2025-08-07 (OpenAI) - Recommended default"
        echo -e "  2) gpt-5-mini-2025-08-07 (OpenAI) - Balanced performance"
        echo -e "  3) gpt-5-2025-08-07 (OpenAI) - Highest quality"
        echo -e "  4) claude-sonnet-4-20250514 (Anthropic) - Excellent reasoning"
        echo -e "  5) claude-3-7-sonnet-20250219 (Anthropic) - Strong performance"
        echo -e "  6) moonshotai/Kimi-K2-Instruct (Hyperbolic) - Fast, cost-effective"
        echo -e "  7) grok-4-1-fast-non-reasoning (xAI) - Advanced reasoning"
    else
        echo -e "  1) gpt-5-nano-2025-08-07 (OpenAI) - Recommended default (requires OpenAI API key)"
        echo -e "  2) gpt-5-mini-2025-08-07 (OpenAI) - Balanced performance (requires OpenAI API key)"
        echo -e "  3) gpt-5-2025-08-07 (OpenAI) - Highest quality (requires OpenAI API key)"
        echo -e "  4) claude-sonnet-4-20250514 (Anthropic) - Excellent reasoning (requires Anthropic API key)"
        echo -e "  5) claude-3-7-sonnet-20250219 (Anthropic) - Strong performance (requires Anthropic API key)"
        echo -e "  6) moonshotai/Kimi-K2-Instruct (Hyperbolic) - Fast, cost-effective (requires Hyperbolic API key)"
        echo -e "  7) grok-4-1-fast-non-reasoning (xAI) - Advanced reasoning (requires xAI API key)"
    fi
    echo -e "  8) gemma3n:e4b (Ollama) - Recommended for open source (no API key required)"
    echo -e "  9) deepseek-r1:8b (Ollama) - Good reasoning, free (no API key required)"
    echo -e "  10) llama3.1:8b (Ollama) - Reliable, free (no API key required)"
    echo ""
    
    # Provide intelligent recommendations based on API keys
    echo -e "${BLUE}💡 Recommendations based on your configuration:${NC}"
    if [ "$HAS_OPENROUTER" = "true" ]; then
        echo -e "${GREEN}   • OpenRouter key detected - all commercial models are available via OpenRouter${NC}"
        DEFAULT_CHOICE=1
    elif [ -n "$OPENAI_API_KEY" ]; then
        echo -e "${GREEN}   • You have an OpenAI key - Option 1 (gpt-5-nano) recommended${NC}"
        DEFAULT_CHOICE=1
    elif [ -n "$ANTHROPIC_API_KEY" ]; then
        echo -e "${YELLOW}   • You have Anthropic key only - Option 4 (claude-sonnet-4) recommended${NC}"
        DEFAULT_CHOICE=4
    elif [ -n "$HYPERBOLIC_API_KEY" ]; then
        echo -e "${YELLOW}   • You have Hyperbolic key - Option 6 (Kimi-K2) recommended for cost-effective performance${NC}"
        DEFAULT_CHOICE=6
    elif [ -n "$XAI_API_KEY" ]; then
        echo -e "${YELLOW}   • You have xAI key - Option 7 (grok-4-1-fast-non-reasoning) recommended for advanced reasoning${NC}"
        DEFAULT_CHOICE=7
    else
        echo -e "${YELLOW}   • No API keys provided - Option 8 (gemma3n:e4b) recommended for open source${NC}"
        DEFAULT_CHOICE=8
    fi
    echo ""
    
    # Load existing justification model if available
    if [ -n "$JUSTIFICATION_MODEL_PROVIDER" ] && [ -n "$JUSTIFICATION_MODEL_NAME" ]; then
        echo -e "${GREEN}Current selection: ${JUSTIFICATION_MODEL_PROVIDER} - ${JUSTIFICATION_MODEL_NAME}${NC}"
    fi
    
    while true; do
        prompt_value "Select justification model (1-10) [${DEFAULT_CHOICE}]: " justification_choice VA_JUSTIFICATION_MODEL
        
        # Default to recommended choice if empty
        if [ -z "$justification_choice" ]; then
            justification_choice=$DEFAULT_CHOICE
        fi
        
        case "$justification_choice" in
            1)
                JUSTIFICATION_MODEL_PROVIDER="OpenAI"
                JUSTIFICATION_MODEL_NAME="gpt-5-nano-2025-08-07"
                echo -e "${GREEN}Selected: OpenAI GPT-5 Nano${NC}"
                break
                ;;
            2)
                JUSTIFICATION_MODEL_PROVIDER="OpenAI"
                JUSTIFICATION_MODEL_NAME="gpt-5-mini-2025-08-07"
                echo -e "${GREEN}Selected: OpenAI GPT-5 Mini${NC}"
                break
                ;;
            3)
                JUSTIFICATION_MODEL_PROVIDER="OpenAI"
                JUSTIFICATION_MODEL_NAME="gpt-5-2025-08-07"
                echo -e "${GREEN}Selected: OpenAI GPT-5${NC}"
                break
                ;;
            4)
                JUSTIFICATION_MODEL_PROVIDER="Anthropic"
                JUSTIFICATION_MODEL_NAME="claude-sonnet-4-20250514"
                echo -e "${GREEN}Selected: Anthropic Claude Sonnet 4${NC}"
                break
                ;;
            5)
                JUSTIFICATION_MODEL_PROVIDER="Anthropic"
                JUSTIFICATION_MODEL_NAME="claude-3-7-sonnet-20250219"
                echo -e "${GREEN}Selected: Anthropic Claude 3.7 Sonnet${NC}"
                break
                ;;
            6)
                JUSTIFICATION_MODEL_PROVIDER="Hyperbolic"
                JUSTIFICATION_MODEL_NAME="moonshotai/Kimi-K2-Instruct"
                echo -e "${GREEN}Selected: Hyperbolic Kimi-K2 (Fast & Cost-Effective)${NC}"
                break
                ;;
            7)
                JUSTIFICATION_MODEL_PROVIDER="xAI"
                JUSTIFICATION_MODEL_NAME="grok-4-1-fast-non-reasoning"
                echo -e "${GREEN}Selected: xAI Grok 4.1 (Advanced Reasoning)${NC}"
                break
                ;;
            8)
                JUSTIFICATION_MODEL_PROVIDER="Ollama"
                JUSTIFICATION_MODEL_NAME="gemma3n:e4b"
                echo -e "${GREEN}Selected: Ollama Gemma 3N${NC}"
                break
                ;;
            9)
                JUSTIFICATION_MODEL_PROVIDER="Ollama"
                JUSTIFICATION_MODEL_NAME="deepseek-r1:8b"
                echo -e "${GREEN}Selected: Ollama DeepSeek R1${NC}"
                break
                ;;
            10)
                JUSTIFICATION_MODEL_PROVIDER="Ollama"
                JUSTIFICATION_MODEL_NAME="llama3.1:8b"
                echo -e "${GREEN}Selected: Ollama Llama 3.1 8B${NC}"
                break
                ;;
            *)
                echo -e "${RED}Invalid choice. Please enter 1-10.${NC}"
                ;;
        esac
    done
    
    # Validate that the user has the required API key for their selection (OpenRouter covers all commercial providers)
    if [ "$HAS_OPENROUTER" = "false" ]; then
        if [ "$JUSTIFICATION_MODEL_PROVIDER" = "OpenAI" ] && [ -z "$OPENAI_API_KEY" ]; then
            echo -e "${YELLOW}Warning: You selected an OpenAI model but no OpenAI or OpenRouter API key was provided.${NC}"
            echo -e "${YELLOW}You can set this later or the system will fall back to available models.${NC}"
        elif [ "$JUSTIFICATION_MODEL_PROVIDER" = "Anthropic" ] && [ -z "$ANTHROPIC_API_KEY" ]; then
            echo -e "${YELLOW}Warning: You selected an Anthropic model but no Anthropic or OpenRouter API key was provided.${NC}"
            echo -e "${YELLOW}You can set this later or the system will fall back to available models.${NC}"
        elif [ "$JUSTIFICATION_MODEL_PROVIDER" = "Hyperbolic" ] && [ -z "$HYPERBOLIC_API_KEY" ]; then
            echo -e "${YELLOW}Warning: You selected a Hyperbolic model but no Hyperbolic or OpenRouter API key was provided.${NC}"
            echo -e "${YELLOW}You can set this later or the system will fall back to available models.${NC}"
        elif [ "$JUSTIFICATION_MODEL_PROVIDER" = "xAI" ] && [ -z "$XAI_API_KEY" ]; then
            echo -e "${YELLOW}Warning: You selected an xAI model but no xAI or OpenRouter API key was provided.${NC}"
            echo -e "${YELLOW}You can set this later or the system will fall back to available models.${NC}"
        fi
    fi
    
    # Save justification model configuration
    for var in JUSTIFICATION_MODEL_PROVIDER JUSTIFICATION_MODEL_NAME; do
        var_value=$(eval echo \$$var)
        if grep -q "^$var=" "$INSTALLER_DIR/.env" 2>/dev/null; then
            sed -i "s/^$var=.*/$var=\"$var_value\"/" "$INSTALLER_DIR/.env"
        else
            echo "$var=\"$var_value\"" >> "$INSTALLER_DIR/.env"
        fi
    done
    echo -e "${GREEN}Justification model configuration saved: ${JUSTIFICATION_MODEL_PROVIDER} - ${JUSTIFICATION_MODEL_NAME}${NC}"
    
    echo -e "${GREEN}API keys configured and saved.${NC}"
}

# Main execution
detect_os
install_node
install_docker
create_installation_directory
configure_api_keys

echo -e "${GREEN}Environment setup completed successfully!${NC}"
echo -e "${BLUE}Next step: Setting up the AI Node${NC}"
exit 0 