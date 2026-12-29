#!/bin/bash

# Verdikta Arbiter Node Upgrade Script
# Upgrades an existing Verdikta Arbiter installation with new code

set -e  # Exit on any error

# Script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
INSTALLER_DIR="$(dirname "$SCRIPT_DIR")"
REPO_ROOT="$(dirname "$INSTALLER_DIR")"
CONFIG_DIR="$INSTALLER_DIR/config"
UTIL_DIR="$INSTALLER_DIR/util"

# Shared prompt helpers (interactive by default; unattended when VERDIKTA_UNATTENDED=1)
if [ ! -f "$INSTALLER_DIR/lib/prompts.sh" ]; then
    echo "Error: prompts library not found at $INSTALLER_DIR/lib/prompts.sh"
    exit 1
fi
source "$INSTALLER_DIR/lib/prompts.sh"
# env_file_value / env_file_set: provider keys into ai-node/.env.local, values taken literally
if [ ! -f "$INSTALLER_DIR/lib/env-file.sh" ]; then
    echo "Error: env-file library not found at $INSTALLER_DIR/lib/env-file.sh"
    exit 1
fi
source "$INSTALLER_DIR/lib/env-file.sh"
# container_private_file / report_container_private_files: the Chainlink credential files
if [ ! -f "$INSTALLER_DIR/lib/private-files.sh" ]; then
    echo "Error: private-files library not found at $INSTALLER_DIR/lib/private-files.sh"
    exit 1
fi
source "$INSTALLER_DIR/lib/private-files.sh"

# Command line arguments
ANSWERS_FILE=""
UNATTENDED_REQUESTED=false
TARGET_DIR_FLAG=""
KEEP_BACKUPS_FLAG=""
while [[ $# -gt 0 ]]; do
    case $1 in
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
        --target-dir)
            shift
            [ -z "${1:-}" ] && { echo "--target-dir requires a directory argument"; exit 1; }
            TARGET_DIR_FLAG="$1"
            shift
            ;;
        --keep-backups)
            shift
            [ -z "${1:-}" ] && { echo "--keep-backups requires a number (0 keeps every backup)"; exit 1; }
            KEEP_BACKUPS_FLAG="$1"
            shift
            ;;
        --help|-h)
            echo "Usage: $0 [OPTIONS]"
            echo "Upgrade an existing Verdikta Arbiter installation from this repository checkout."
            echo ""
            echo "Options:"
            echo "  --target-dir DIR    Installation to upgrade (default: saved INSTALL_DIR, else ~/verdikta-arbiter-node)"
            echo "  --keep-backups N    After a new backup succeeds, keep only the newest N install backups"
            echo "                      (default 3; 0 keeps them all). Same as VA_UPGRADE_BACKUP_KEEP=N"
            echo "  --answers, -a FILE  Unattended upgrade: answer every prompt from FILE"
            echo "                      (KEY=value lines; template: installer/config/unattended.env.example)"
            echo "  --unattended        Unattended upgrade answered from VA_* environment variables;"
            echo "                      unset answers take the safe defaults (no job regeneration, no funding)"
            echo "  --help, -h          Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage information"
            exit 1
            ;;
    esac
done
if [ -n "$ANSWERS_FILE" ]; then
    load_answers_file "$ANSWERS_FILE"
elif [ "$UNATTENDED_REQUESTED" = "true" ]; then
    export VERDIKTA_UNATTENDED=1
    VERDIKTA_UNATTENDED=1
fi
if unattended_mode; then
    if [ -f "$SCRIPT_DIR/validate-answers.sh" ] && ! bash "$SCRIPT_DIR/validate-answers.sh" upgrade; then
        echo "Unattended answers are invalid. Nothing was changed."
        exit "$UNATTENDED_EXIT_CODE"
    fi
    [ -n "$TARGET_DIR_FLAG" ] && VA_INSTALL_DIR="$TARGET_DIR_FLAG"
fi

# Color definitions
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Flag to track if jobs have been regenerated during this upgrade
JOBS_ALREADY_REGENERATED=0

# Variables to track state for error recovery
UPGRADE_IN_PROGRESS=0
BACKUP_DIR=""
ARBITER_WAS_RUNNING=0
# Where the component update stands (review 2026-12-09, M24): CODE_COPY_STARTED is 1 from the first
# upgrade_component on, DEPENDENCIES_INSTALLED is 1 once npm install has finished in the AI Node and
# the adapter. Between the two the installation is new source on the old node_modules.
CODE_COPY_STARTED=0
DEPENDENCIES_INSTALLED=0

# What a restore from the backup must NOT take back: state the node wrote since the backup was
# made, each of which costs the operator when it is replaced by an older copy (M25).
#   commit-store       the salts of commits waiting for their reveal (a lost reveal is a penalty)
#   health-chains      which health jobs are registered on chain
#   code-runner-state  the code runner's state and maintenance lock
ROLLBACK_KEEP_DIRS="commit-store health-chains code-runner-state"

# print_restore_steps BACKUP TARGET — the restore, with the live state kept
print_restore_steps() {
    local backup="$1" target="$2"
    echo -e "${YELLOW}To restore (the node stopped; $ROLLBACK_KEEP_DIRS are kept from the current installation, not the backup):${NC}"
    echo -e "${YELLOW}  $target/stop-arbiter.sh${NC}"
    echo -e "${YELLOW}  mv $target $target.failed${NC}"
    echo -e "${YELLOW}  cp -a $backup $target${NC}"
    echo -e "${YELLOW}  for d in $ROLLBACK_KEEP_DIRS; do if [ -e $target.failed/\$d ]; then rm -rf $target/\$d; cp -a $target.failed/\$d $target/\$d; fi; done${NC}"
    echo -e "${YELLOW}  $target/start-arbiter.sh    # then remove $target.failed when the node is healthy${NC}"
}

# Trap handler for errors. Reached three ways, and it reports once (UPGRADE_FAILURE_REPORTED):
#   - the ERR trap: a failing command at the top level of the script;
#   - upgrade_exit_trap: the script is ending with a failure nothing reported (below);
#   - called directly by a step that decided the upgrade has failed.
# NODE_MUST_STAY_DOWN, when a step set it, is the reason the node is not started whatever else holds.
cleanup_on_error() {
    if [ $UPGRADE_IN_PROGRESS -eq 1 ] && [ "${UPGRADE_FAILURE_REPORTED:-0}" != "1" ]; then
        UPGRADE_FAILURE_REPORTED=1
        echo -e "\n${RED}ERROR: Upgrade failed!${NC}"
        
        if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
            echo -e "${YELLOW}A backup of your installation was created at: $BACKUP_DIR${NC}"
            echo -e "${YELLOW}You can restore from this backup if needed.${NC}"
            print_restore_steps "$BACKUP_DIR" "$TARGET_DIR"
        else
            echo -e "${RED}No backup was created. Your installation may be in an inconsistent state.${NC}"
            echo -e "${YELLOW}You may need to run a fresh installation or manually fix any issues.${NC}"
        fi
        
        if [ -n "${NODE_MUST_STAY_DOWN:-}" ]; then
            echo -e "${RED}The arbiter is NOT started: ${NODE_MUST_STAY_DOWN}${NC}"
            echo -e "${YELLOW}Do not start it by hand until that is fixed, or restore the backup as shown above.${NC}"
        elif [ $ARBITER_WAS_RUNNING -eq 1 ] && [ "$CODE_COPY_STARTED" = "1" ] && [ "$DEPENDENCIES_INSTALLED" != "1" ]; then
            # M24: the source is (partly) the new release and node_modules is the old one's. A node
            # started now would judge with a mix nobody released or tested, and its answers go on
            # chain under this operator's stake. Down is the safe state: it is visible, and a
            # request it misses costs less than a wrong or failed one.
            echo -e "${RED}Your arbiter was running before the upgrade attempt and is NOT restarted:${NC}"
            echo -e "${RED}its code was being replaced and the dependencies of the new code are not installed.${NC}"
            echo -e "${YELLOW}Either run the upgrade again (it resumes from the copy and installs them),${NC}"
            echo -e "${YELLOW}or finish by hand: (cd $TARGET_DIR/ai-node && npm install) && (cd $TARGET_DIR/external-adapter && npm install) && $TARGET_DIR/start-arbiter.sh${NC}"
            echo -e "${YELLOW}or restore the backup as shown above.${NC}"
        elif [ $ARBITER_WAS_RUNNING -eq 1 ]; then
            echo -e "${YELLOW}Your arbiter was running before the upgrade attempt.${NC}"
            # An unattended upgrade must not leave the node down (#38): the
            # AI Node and the External Adapter are stopped for the component
            # update, so bring everything back up before bailing out.
            if [ -x "$TARGET_DIR/start-arbiter.sh" ]; then
                echo -e "${BLUE}Restarting the arbiter so it does not stay down...${NC}"
                bash "$TARGET_DIR/start-arbiter.sh" || echo -e "${YELLOW}Restart failed — run $TARGET_DIR/start-arbiter.sh by hand.${NC}"
            else
                echo -e "${YELLOW}You may need to restart it manually with: $TARGET_DIR/start-arbiter.sh${NC}"
            fi
        fi
        
        echo -e "${RED}Please check the logs for more information about what went wrong.${NC}"
    fi
    exit 1
}

# The script's one EXIT trap (second review 2026-12-09, item 4b). The script runs under `set -e`
# without errtrace, so the ERR trap does not fire for a command that fails inside a function:
# errexit ends the script there, and until this trap existed it ended with the node stopped, no
# "Upgrade failed!" and no restart. errtrace (`set -E`) is not the fix here: it would also run
# cleanup_on_error inside every command substitution and subshell that reads an exit code, and
# the script has dozens. So the decision is made where every way out passes: at exit, when the
# status is a failure, the upgrade was in progress and nothing has reported it yet. An interrupt
# (Ctrl-C, a closed terminal, a kill) is turned into an exit below and takes the same path.
# Then the code runner's maintenance lock is let go, as its own EXIT trap did before.
upgrade_exit_trap() {
    local rc=$?
    trap - ERR EXIT INT TERM HUP
    if [ "$rc" -ne 0 ] && [ "${UPGRADE_IN_PROGRESS:-0}" = "1" ] && [ "${UPGRADE_FAILURE_REPORTED:-0}" != "1" ]; then
        echo -e "\n${RED}The upgrade stopped before it finished (exit $rc): a step failed or the run was interrupted.${NC}"
        # In a subshell: cleanup_on_error ends with `exit 1`, and the lock below must still be let go.
        ( cleanup_on_error ) || true
    fi
    if [ "${CODE_RUNNER_LOCK_HELD:-0}" = "1" ]; then
        release_code_runner_lock
    fi
    exit "$rc"
}

# Set up trap for errors
trap cleanup_on_error ERR
trap upgrade_exit_trap EXIT
# bash runs the EXIT trap after a fatal signal with the status of the last command, often 0.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Banner
echo -e "${BLUE}"
echo "===================================================="
echo "  Verdikta Arbiter Node Upgrade"
echo "===================================================="
echo -e "${NC}"

# Function to check if a command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Runs "$@" with its stdout+stderr shown on THIS script's stderr and captured
# in CAPTURED_OUT; returns the command's exit code. The copy goes through the
# inherited descriptor (tee's stdout >&2). `tee /dev/stderr` re-opens the path
# with O_TRUNC: when stderr is a file — the agents platform's job log — that
# wiped everything logged so far and left a NUL hole (#42). Call it directly,
# never at the end of a pipe (CAPTURED_OUT would be set in a subshell).
run_echo_capture() {
    local _cap _rc
    CAPTURED_OUT=""
    _cap=$(mktemp) || return 1
    ( set -o pipefail; "$@" 2>&1 | tee "$_cap" >&2 ); _rc=$?
    CAPTURED_OUT=$(cat "$_cap"); rm -f "$_cap"
    return $_rc
}

# Function to load NVM and Node.js
load_nvm() {
    # Check if node is already available
    if command_exists node; then
        echo -e "${GREEN}Node.js $(node --version) already available${NC}"
        return 0
    fi
    
    # Load nvm if it exists
    if [ -d "$HOME/.nvm" ]; then
        export NVM_DIR="$HOME/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
        [ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"
        
        # Verify node is available
        if command_exists node; then
            echo -e "${GREEN}Node.js $(node --version) loaded via NVM${NC}"
            return 0
        else
            echo -e "${RED}Failed to load Node.js from NVM${NC}"
            return 1
        fi
    else
        echo -e "${RED}NVM directory not found and Node.js not available.${NC}"
        echo -e "${RED}Please ensure Node.js is installed or run the original installer.${NC}"
        return 1
    fi
}

# ask_yes_no / read_secret / prompt_value / prompt_secret come from installer/lib/prompts.sh

# Function to check if a directory is a valid Verdikta arbiter installation
validate_installation() {
    local dir="$1"
    
    # Check if the directory exists
    if [ ! -d "$dir" ]; then
        echo -e "${RED}Error: Directory $dir does not exist.${NC}"
        return 1
    fi
    
    # Check for management scripts
    if [ ! -f "$dir/start-arbiter.sh" ] || [ ! -f "$dir/stop-arbiter.sh" ] || [ ! -f "$dir/arbiter-status.sh" ]; then
        echo -e "${RED}Error: $dir does not appear to be a valid Verdikta arbiter installation.${NC}"
        echo -e "${RED}Missing one or more of the required management scripts: start-arbiter.sh, stop-arbiter.sh, arbiter-status.sh${NC}"
        return 1
    fi
    
    return 0
}

# Function to check if a process is running on a port (with fallback methods)
check_port() {
    local port=$1
    
    # Method 1: Try lsof first
    if lsof -i:$port >/dev/null 2>&1; then
        return 0
    fi
    
    # Method 2: Try netstat as fallback
    if command_exists netstat; then
        if netstat -ln 2>/dev/null | grep -q ":$port "; then
            return 0
        fi
    fi
    
    # Method 3: Try ss as another fallback
    if command_exists ss; then
        if ss -ln 2>/dev/null | grep -q ":$port "; then
            return 0
        fi
    fi
    
    # Method 4: Try curl for HTTP ports as final check
    if [ "$port" = "3000" ] || [ "$port" = "8080" ] || [ "$port" = "6688" ]; then
        if curl -s --connect-timeout 2 "http://localhost:$port" >/dev/null 2>&1; then
            return 0
        fi
    fi
    
    return 1
}

# Function to create a backup of the target directory
create_backup() {
    local dir="$1"
    local timestamp=$(date +"%Y%m%d-%H%M%S")
    local backup_dir="${dir}_backup_${timestamp}"
    
    echo -e "${BLUE}Creating backup of current installation...${NC}"
    cp -r "$dir" "$backup_dir"
    
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}Backup created at: $backup_dir${NC}"
        BACKUP_DIR="$backup_dir"
        return 0
    else
        echo -e "${RED}Failed to create backup! Aborting upgrade.${NC}"
        return 1
    fi
}

# Every upgrade copies the whole installation aside (~1.8 GB with node_modules)
# and nothing removed the copies: a node upgraded routinely fills its disk (#47).
BACKUP_KEEP_DEFAULT=3

# How many install backups to keep: --keep-backups, else VA_UPGRADE_BACKUP_KEEP,
# else 3. 0 keeps them all. Anything that is not a whole number falls back to
# the default with a warning (on stderr) rather than pruning on a guess.
resolve_backup_keep() {
    local raw="${KEEP_BACKUPS_FLAG:-${VA_UPGRADE_BACKUP_KEEP:-}}"
    if [ -z "$raw" ]; then
        echo "$BACKUP_KEEP_DEFAULT"
    elif [[ "$raw" =~ ^[0-9]{1,3}$ ]]; then
        echo "$((10#$raw))"
    else
        echo -e "${YELLOW}Ignoring backup retention '$raw' (not a whole number); keeping the newest $BACKUP_KEEP_DEFAULT.${NC}" >&2
        echo "$BACKUP_KEEP_DEFAULT"
    fi
}

# The install backups create_backup made for DIR, oldest first:
# <DIR>_backup_YYYYMMDD-HHMMSS, real directories only. A symlink, a file, or
# any other name (a copy the operator made by hand) is never ours to remove.
list_install_backups() {
    local dir="${1%/}" entry
    [ -n "$dir" ] || return 0
    for entry in "${dir}_backup_"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]; do
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            echo "$entry"
        fi
    done | sort
}

# prune_old_backups DIR KEEP — removes all but the newest KEEP install backups
# of DIR. Call it only after a NEW backup succeeded, so the newest KEEP always
# include a good copy of what is about to be upgraded. Interactive runs are
# asked first; unattended runs follow KEEP (their answer is the number).
prune_old_backups() {
    local dir="$1" keep="$2"
    local -a backups=()
    local entry
    while IFS= read -r entry; do
        [ -n "$entry" ] && backups+=("$entry")
    done < <(list_install_backups "$dir")
    local total=${#backups[@]}
    if [ "$keep" -eq 0 ]; then
        echo -e "${BLUE}Backup retention: keeping all $total install backup(s) (retention is 0 = off).${NC}"
        return 0
    fi
    if [ "$total" -le "$keep" ]; then
        echo -e "${BLUE}Backup retention: $total install backup(s) on disk, keeping up to $keep — nothing to remove.${NC}"
        return 0
    fi
    local remove_count=$((total - keep)) i
    echo -e "${BLUE}Backup retention: $total install backups on disk, keeping the newest $keep. Older:${NC}"
    for ((i = 0; i < remove_count; i++)); do
        echo "  - ${backups[$i]} ($(du -sh "${backups[$i]}" 2>/dev/null | cut -f1))"
    done
    if ! ask_yes_no "Remove these $remove_count older backup(s)?" "y" "" y; then
        echo -e "${YELLOW}Older backups kept.${NC}"
        return 0
    fi
    for ((i = 0; i < remove_count; i++)); do
        # Belt and braces: the name must still be one of ours, and never the backup just made.
        case "${backups[$i]}" in
            "${dir%/}_backup_"*) ;;
            *) continue ;;
        esac
        [ "${backups[$i]}" = "${BACKUP_DIR:-}" ] && continue
        if rm -rf -- "${backups[$i]}"; then
            echo -e "${GREEN}Removed old backup: ${backups[$i]}${NC}"
        else
            echo -e "${YELLOW}Could not remove ${backups[$i]} — left in place.${NC}"
        fi
    done
    return 0
}

# Function to upgrade a component using full replacement
#
# Nothing of the old component is removed until the new one is whole (second review 2026-12-09,
# item 4c). The preserved files (.env, node_modules, logs) were copied to /tmp and the new source
# copied over the emptied directory, both behind `|| true`: on a full disk the copies failed in
# silence, the removal ran all the same, and the component came back without its .env or without
# half its source. Now:
#   1. the new source is copied into a staging directory INSIDE the component (the same file
#      system, so the space it needs is the space the result needs). A failed copy ends the
#      upgrade here, with the old component untouched;
#   2. the preserved files are moved into the staging directory and back: a rename, which needs
#      no space and loses nothing;
#   3. only then are the old files removed and the staged ones moved into place.
# A preserved file or directory replaces the source's one of the same name whole (it used to be
# copied over it, which merged two node_modules trees).
upgrade_component() {
    local src="$1"
    local dst="$2"
    local component="$3"
    local preserve_patterns="$4"
    local stage="" stage_name="" pattern="" item="" name="" preserved_files=""

    echo -e "${BLUE}Upgrading $component...${NC}"

    if [ -z "$src" ] || [ -z "$dst" ]; then
        echo -e "${RED}Error: upgrade_component needs a source and a destination ($component).${NC}"
        return 1
    fi
    # Create component directory if it doesn't exist
    if ! mkdir -p "$dst"; then
        echo -e "${RED}Error: could not create $dst. $component is unchanged.${NC}"
        return 1
    fi
    if ! stage="$(mktemp -d "$dst/.upgrade-stage.XXXXXX")" || [ -z "$stage" ]; then
        echo -e "${RED}Error: could not create a staging directory in $dst (disk full, or not writable). $component is unchanged.${NC}"
        return 1
    fi
    stage_name="$(basename "$stage")"

    # 1. The new source, complete, before anything is touched (hidden files included).
    if ! mkdir "$stage/new" "$stage/keep" || ! cp -r "$src"/. "$stage/new"/; then
        rm -rf "${stage:?}"
        echo -e "${RED}Error: copying the new $component from $src failed (see the message above; a full disk is the usual cause).${NC}"
        echo -e "${RED}Nothing was removed: $dst is as it was.${NC}"
        return 1
    fi
    # An interrupted run's staging directory in the source is not carried along.
    find "${stage:?}/new" -mindepth 1 -maxdepth 1 -name '.upgrade-stage.*' -exec rm -rf {} +

    # 2. Set the files to preserve aside: renames inside the component's own file system.
    for pattern in $preserve_patterns; do
        if ls "$dst"/$pattern 1> /dev/null 2>&1; then
            echo -e "${BLUE}Preserving existing $pattern files...${NC}"
            if ! mv "$dst"/$pattern "$stage/keep"/; then
                # Put back what was moved; the staged source is dropped and the component is as it was.
                for item in "$stage/keep"/* "$stage/keep"/.[!.]* "$stage/keep"/..?*; do
                    if [ -e "$item" ] || [ -L "$item" ]; then mv "$item" "$dst"/ || true; fi
                done
                if [ -z "$(ls -A "$stage/keep" 2>/dev/null)" ]; then rm -rf "${stage:?}"; fi
                echo -e "${RED}Error: could not set aside the existing $pattern of $component. Nothing was removed.${NC}"
                if [ -d "$stage" ]; then echo -e "${RED}Some preserved files are still in $stage/keep: move them back to $dst by hand.${NC}"; fi
                return 1
            fi
            preserved_files="$preserved_files $pattern"
        fi
    done

    # 3. Remove the old files (hidden ones included), keeping the staging directory, and move
    #    the new ones in. From here a failure is not a full disk (these are renames), and the
    #    staging directory is kept so that nothing preserved is lost with it.
    if ! find "${dst:?}" -mindepth 1 -maxdepth 1 ! -name "${stage_name:?}" -exec rm -rf {} +; then
        echo -e "${RED}Error: could not remove the old files of $component in $dst.${NC}"
        echo -e "${RED}Its new source is in $stage/new and its preserved files in $stage/keep: move both into $dst by hand.${NC}"
        return 1
    fi
    for item in "$stage/new"/* "$stage/new"/.[!.]* "$stage/new"/..?*; do
        if [ -e "$item" ] || [ -L "$item" ]; then
            if ! mv "$item" "$dst"/; then
                echo -e "${RED}Error: could not move the new $component into $dst.${NC}"
                echo -e "${RED}The rest of its source is in $stage/new and its preserved files in $stage/keep: move both into $dst by hand.${NC}"
                return 1
            fi
        fi
    done

    # Restore preserved files: each replaces what the source brought under the same name.
    for pattern in $preserved_files; do
        echo -e "${BLUE}Restoring preserved $pattern files...${NC}"
    done
    for item in "$stage/keep"/* "$stage/keep"/.[!.]* "$stage/keep"/..?*; do
        if [ -e "$item" ] || [ -L "$item" ]; then
            name="$(basename "$item")"
            if ! rm -rf "${dst:?}/${name:?}" || ! mv "$item" "$dst"/; then
                echo -e "${RED}Error: could not put the preserved $name of $component back into $dst.${NC}"
                echo -e "${RED}It is in $stage/keep, with any other preserved file not yet restored: move them into $dst by hand.${NC}"
                return 1
            fi
        fi
    done
    rm -rf "${stage:?}"

    # For files that didn't exist in target but might exist in source, 
    # check if they were copied and report
    for pattern in $preserve_patterns; do
        # Skip if this pattern was already preserved and restored
        if echo "$preserved_files" | grep -q "$pattern"; then
            continue
        fi
        
        # Check if the pattern now exists in the destination (copied from source)
        if ls "$dst"/$pattern 1> /dev/null 2>&1; then
            echo -e "${GREEN}Using $pattern from source (no existing file to preserve)${NC}"
        fi
    done
    
    echo -e "${GREEN}Successfully upgraded $component.${NC}"
    return 0
}

# Main script execution starts here

# Load NVM and Node.js first (required for npm operations)
echo -e "${BLUE}Loading Node.js environment...${NC}"
if ! load_nvm; then
    echo -e "${RED}Error: Could not load Node.js. Please ensure NVM and Node.js are installed.${NC}"
    exit 1
fi

# Get the target installation directory
DEFAULT_INSTALL_DIR="$HOME/verdikta-arbiter-node"

# Load saved installation directory if available
if [ -f "$INSTALLER_DIR/.env" ]; then
    source "$INSTALLER_DIR/.env"
    if [ -n "$INSTALL_DIR" ]; then
        DEFAULT_INSTALL_DIR="$INSTALL_DIR"
    fi
fi

if [ -n "$TARGET_DIR_FLAG" ]; then
    TARGET_DIR="$TARGET_DIR_FLAG"
    echo -e "${BLUE}Target installation directory: $TARGET_DIR${NC}"
else
    prompt_value "Enter the target installation directory [$DEFAULT_INSTALL_DIR]: " TARGET_DIR VA_INSTALL_DIR
fi
TARGET_DIR=${TARGET_DIR:-$DEFAULT_INSTALL_DIR}

# Validate that it's a Verdikta arbiter installation
validate_installation "$TARGET_DIR"
if [ $? -ne 0 ]; then
    exit 1
fi

echo -e "${GREEN}Found valid Verdikta arbiter installation at $TARGET_DIR${NC}"

# Define component paths in both the repository and the installation
REPO_AI_NODE="$REPO_ROOT/ai-node"
REPO_EXTERNAL_ADAPTER="$REPO_ROOT/external-adapter"
REPO_CHAINLINK_NODE="$REPO_ROOT/chainlink-node"
REPO_OPERATOR="$REPO_ROOT/arbiter-operator"
REPO_CODE_RUNNER="$REPO_ROOT/code-runner"

TARGET_AI_NODE="$TARGET_DIR/ai-node"
TARGET_EXTERNAL_ADAPTER="$TARGET_DIR/external-adapter"
TARGET_CHAINLINK_NODE="$TARGET_DIR/chainlink-node"
TARGET_OPERATOR="$TARGET_DIR/contracts"
TARGET_CODE_RUNNER="$TARGET_DIR/code-runner"

# Function to comprehensively check if a service is running (like arbiter-status.sh)
check_service_status() {
    local service_name="$1"
    local port="$2"
    local pid_file="$3"
    local target_dir="$4"
    
    # Check PID file first if provided
    if [ -n "$pid_file" ] && [ -f "$target_dir/$pid_file" ]; then
        local pid=$(cat "$target_dir/$pid_file" 2>/dev/null)
        if [ -n "$pid" ] && ps -p "$pid" >/dev/null 2>&1; then
            echo -e "${GREEN}$service_name is running (PID: $pid).${NC}"
            return 0
        fi
    fi
    
    # Check port as secondary method
    if check_port "$port"; then
        echo -e "${GREEN}$service_name is running (port $port active).${NC}"
        return 0
    fi
    
    # Check for process by name as tertiary method
    case "$service_name" in
        "AI Node")
            if pgrep -f "npm.*start" >/dev/null 2>&1 && pgrep -f "ai-node" >/dev/null 2>&1; then
                echo -e "${YELLOW}$service_name appears to be running (process detected).${NC}"
                return 0
            fi
            ;;
        "External Adapter")
            if pgrep -f "external-adapter" >/dev/null 2>&1 || pgrep -f "adapter.*start" >/dev/null 2>&1; then
                echo -e "${YELLOW}$service_name appears to be running (process detected).${NC}"
                return 0
            fi
            ;;
        "Chainlink Node")
            if docker ps --filter "name=chainlink" --format "table {{.Names}}" | grep -q "chainlink"; then
                echo -e "${GREEN}$service_name is running (Docker container active).${NC}"
                return 0
            fi
            ;;
    esac
    
    echo -e "${BLUE}$service_name is not running.${NC}"
    return 1
}

# Check which components are running using comprehensive method
echo -e "${BLUE}Checking arbiter status...${NC}"
NODE_RUNNING=0
ADAPTER_RUNNING=0
CHAINLINK_RUNNING=0
ARBITER_RUNNING=0

if check_service_status "AI Node" 3000 "ai-node/ai-node.pid" "$TARGET_DIR"; then
    NODE_RUNNING=1
    ARBITER_RUNNING=1
fi

if check_service_status "External Adapter" 8080 "external-adapter/adapter.pid" "$TARGET_DIR"; then
    ADAPTER_RUNNING=1
    ARBITER_RUNNING=1
fi

if check_service_status "Chainlink Node" 6688 "" "$TARGET_DIR"; then
    CHAINLINK_RUNNING=1
    ARBITER_RUNNING=1
fi

# Track if arbiter was running
ARBITER_WAS_RUNNING=$ARBITER_RUNNING

# Offer to update API keys and RPC endpoints before upgrading
echo
echo -e "${BLUE}API Key Configuration${NC}"
echo -e "${YELLOW}Before upgrading, you can add or update your AI provider API keys.${NC}"
echo -e "${YELLOW}Native keys (OpenAI, Anthropic, etc.) connect directly to providers at standard rates.${NC}"
echo -e "${YELLOW}OpenRouter is optional — it fills gaps for any providers you don't have native keys for.${NC}"
echo

# Provider keys the operator removes in the review below ("blank to remove"): the
# only keys the AI Node step later clears from .env.local (see apply_env_key).
API_KEYS_REMOVED=""
if ask_yes_no "Would you like to review and update your API keys?" "n" VA_UPGRADE_REVIEW_API_KEYS; then
    # Load existing keys
    if [ -f "$TARGET_DIR/installer/.api_keys" ]; then
        source "$TARGET_DIR/installer/.api_keys"
        echo -e "${GREEN}Loaded existing API key configuration.${NC}"
    fi
    
    # Load environment for network info
    if [ -f "$TARGET_DIR/installer/.env" ]; then
        source "$TARGET_DIR/installer/.env"
    fi
    
    echo ""
    echo -e "${BLUE}Current API Key Status:${NC}"
    [ -n "$OPENAI_API_KEY" ] && echo -e "  ✓ OpenAI API Key: Configured" || echo -e "  ✗ OpenAI API Key: Not configured"
    [ -n "$ANTHROPIC_API_KEY" ] && echo -e "  ✓ Anthropic API Key: Configured" || echo -e "  ✗ Anthropic API Key: Not configured"
    [ -n "$HYPERBOLIC_API_KEY" ] && echo -e "  ✓ Hyperbolic API Key: Configured" || echo -e "  ✗ Hyperbolic API Key: Not configured"
    [ -n "$XAI_API_KEY" ] && echo -e "  ✓ xAI API Key: Configured" || echo -e "  ✗ xAI API Key: Not configured"
    [ -n "$OPENROUTER_API_KEY" ] && echo -e "  ✓ OpenRouter API Key: Configured (optional fallback)" || echo -e "  ✗ OpenRouter API Key: Not configured (optional)"
    [ -n "$INFURA_API_KEY" ] && echo -e "  ✓ Infura API Key: Configured (optional fallback)" || echo -e "  ✗ Infura API Key: Not configured (optional fallback)"
    [ -n "$PINATA_API_KEY" ] && echo -e "  ✓ Pinata JWT: Configured" || echo -e "  ✗ Pinata JWT: Not configured"
    echo ""
    
    # --- Native Provider Keys (primary) ---
    echo -e "${BLUE}Native Provider Keys${NC}"
    echo -e "${YELLOW}Native keys connect directly to each provider at their standard rates.${NC}"
    echo -e "${YELLOW}Any provider class with a native key will use it automatically.${NC}"
    echo ""
    
    # OpenAI API Key
    if [ -n "$OPENAI_API_KEY" ]; then
        if ask_yes_no "Update or remove OpenAI API Key? (currently configured)" "n"; then
            read_secret "Enter new OpenAI API Key (blank to remove): " new_key
            OPENAI_API_KEY="$new_key"
            [ -n "$OPENAI_API_KEY" ] && echo -e "${GREEN}OpenAI API Key updated.${NC}" || echo -e "${YELLOW}OpenAI API Key removed.${NC}"
            [ -n "$OPENAI_API_KEY" ] || API_KEYS_REMOVED="$API_KEYS_REMOVED OPENAI_API_KEY"
        fi
    else
        read_secret "Enter OpenAI API Key (leave blank to skip): " OPENAI_API_KEY
    fi
    
    # Anthropic API Key
    if [ -n "$ANTHROPIC_API_KEY" ]; then
        if ask_yes_no "Update or remove Anthropic API Key? (currently configured)" "n"; then
            read_secret "Enter new Anthropic API Key (blank to remove): " new_key
            ANTHROPIC_API_KEY="$new_key"
            [ -n "$ANTHROPIC_API_KEY" ] && echo -e "${GREEN}Anthropic API Key updated.${NC}" || echo -e "${YELLOW}Anthropic API Key removed.${NC}"
            [ -n "$ANTHROPIC_API_KEY" ] || API_KEYS_REMOVED="$API_KEYS_REMOVED ANTHROPIC_API_KEY"
        fi
    else
        read_secret "Enter Anthropic API Key (leave blank to skip): " ANTHROPIC_API_KEY
    fi
    
    # Hyperbolic API Key
    if [ -n "$HYPERBOLIC_API_KEY" ]; then
        if ask_yes_no "Update or remove Hyperbolic API Key? (currently configured)" "n"; then
            read_secret "Enter new Hyperbolic API Key (blank to remove): " new_key
            HYPERBOLIC_API_KEY="$new_key"
            [ -n "$HYPERBOLIC_API_KEY" ] && echo -e "${GREEN}Hyperbolic API Key updated.${NC}" || echo -e "${YELLOW}Hyperbolic API Key removed.${NC}"
            [ -n "$HYPERBOLIC_API_KEY" ] || API_KEYS_REMOVED="$API_KEYS_REMOVED HYPERBOLIC_API_KEY"
        fi
    else
        echo -e "${BLUE}Hyperbolic provides cost-effective serverless inference for open-source models.${NC}"
        echo -e "${BLUE}Get your key at: https://app.hyperbolic.xyz${NC}"
        read_secret "Enter Hyperbolic API Key (leave blank to skip): " HYPERBOLIC_API_KEY
    fi
    
    # xAI API Key (for Grok models)
    if [ -n "$XAI_API_KEY" ]; then
        if ask_yes_no "Update or remove xAI API Key? (currently configured)" "n"; then
            read_secret "Enter new xAI API Key (blank to remove): " new_key
            XAI_API_KEY="$new_key"
            [ -n "$XAI_API_KEY" ] && echo -e "${GREEN}xAI API Key updated.${NC}" || echo -e "${YELLOW}xAI API Key removed.${NC}"
            [ -n "$XAI_API_KEY" ] || API_KEYS_REMOVED="$API_KEYS_REMOVED XAI_API_KEY"
        fi
    else
        echo -e "${BLUE}xAI provides access to Grok models (grok-4, grok-4.1, etc.) for advanced reasoning.${NC}"
        echo -e "${BLUE}Get your key at: https://console.x.ai${NC}"
        read_secret "Enter xAI API Key (leave blank to skip): " XAI_API_KEY
    fi
    
    # --- OpenRouter (optional gap-filler) ---
    echo ""
    echo -e "${BLUE}OpenRouter Gateway (optional)${NC}"
    echo -e "${YELLOW}OpenRouter can route any provider class you don't have a native key for.${NC}"
    echo -e "${YELLOW}Note: OpenRouter adds a small fee (~5%) on top of standard token costs.${NC}"
    echo -e "${YELLOW}If you have native keys for all providers above, you can skip this.${NC}"
    echo ""
    if [ -n "$OPENROUTER_API_KEY" ]; then
        if ask_yes_no "Update or remove OpenRouter API Key? (currently configured)" "n"; then
            read_secret "Enter new OpenRouter API Key (blank to remove): " new_key
            OPENROUTER_API_KEY="$new_key"
            [ -n "$OPENROUTER_API_KEY" ] && echo -e "${GREEN}OpenRouter API Key updated.${NC}" || echo -e "${YELLOW}OpenRouter API Key removed.${NC}"
            [ -n "$OPENROUTER_API_KEY" ] || API_KEYS_REMOVED="$API_KEYS_REMOVED OPENROUTER_API_KEY"
        fi
    else
        read_secret "Enter OpenRouter API Key (leave blank to skip): " OPENROUTER_API_KEY
    fi

    # --- Provider Routing Preference (native-first vs OpenRouter override) ---
    # Offer the explicit override only when the operator has BOTH native key(s)
    # and an OpenRouter key. Default is native-first.
    GLOBAL_PREF="keep"
    HAS_ANY_NATIVE=0
    if [ -n "$OPENAI_API_KEY" ] || [ -n "$ANTHROPIC_API_KEY" ] || \
       [ -n "$HYPERBOLIC_API_KEY" ] || [ -n "$XAI_API_KEY" ]; then
        HAS_ANY_NATIVE=1
    fi
    CURRENT_GW=""
    if [ -f "$TARGET_AI_NODE/.env.local" ]; then
        CURRENT_GW=$(grep '^AI_GATEWAY=' "$TARGET_AI_NODE/.env.local" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
    fi
    if [ "$HAS_ANY_NATIVE" = "1" ] && [ -n "$OPENROUTER_API_KEY" ]; then
        echo ""
        echo -e "${BLUE}Provider Routing Preference${NC}"
        echo -e "${YELLOW}By default, native provider keys are ALWAYS used when available; OpenRouter${NC}"
        echo -e "${YELLOW}only covers providers without a working native key (and is typically pricier).${NC}"
        if [ "$CURRENT_GW" = "openrouter" ]; then
            echo -e "${YELLOW}Current setting: ALL providers are routed through OpenRouter (override active).${NC}"
            if ask_yes_no "Keep routing ALL providers through OpenRouter?" "y"; then
                GLOBAL_PREF="openrouter"
            else
                GLOBAL_PREF="native"
                echo -e "${GREEN}Switching back to native-first routing.${NC}"
            fi
        else
            if ask_yes_no "Override native-first and route ALL providers through OpenRouter instead?" "n"; then
                GLOBAL_PREF="openrouter"
                echo -e "${YELLOW}All providers will be routed through OpenRouter (override enabled).${NC}"
            else
                GLOBAL_PREF="native"
                echo -e "${GREEN}Keeping native-first routing (recommended).${NC}"
            fi
        fi
    fi

    echo ""
    echo -e "${BLUE}Note: RPC endpoints are configured in the next section.${NC}"
    echo -e "${BLUE}Infura is optional and used only as a fallback if you choose to set it.${NC}"
    
    # Infura API Key (optional fallback)
    if [ -n "$INFURA_API_KEY" ]; then
        if ask_yes_no "Update or remove Infura API Key? (optional fallback, currently configured)" "n"; then
            read_secret "Enter new Infura API Key (blank to remove): " new_key
            INFURA_API_KEY="$new_key"
            [ -n "$INFURA_API_KEY" ] && echo -e "${GREEN}Infura API Key updated.${NC}" || echo -e "${YELLOW}Infura API Key removed.${NC}"
        fi
    else
        read_secret "Enter Infura API Key (optional fallback, leave blank to skip): " INFURA_API_KEY
    fi
    
    # Pinata JWT
    if [ -n "$PINATA_API_KEY" ]; then
        if ask_yes_no "Update or remove Pinata JWT? (currently configured)" "n"; then
            read_secret "Enter new Pinata JWT (blank to remove): " new_key
            PINATA_API_KEY="$new_key"
            [ -n "$PINATA_API_KEY" ] && echo -e "${GREEN}Pinata JWT updated.${NC}" || echo -e "${YELLOW}Pinata JWT removed.${NC}"
        fi
    else
        read_secret "Enter Pinata JWT (leave blank to skip): " PINATA_API_KEY
    fi
    
    # Save updated keys
    mkdir -p "$TARGET_DIR/installer"
    cat > "$TARGET_DIR/installer/.api_keys" << EOL
OPENROUTER_API_KEY="$OPENROUTER_API_KEY"
OPENAI_API_KEY="$OPENAI_API_KEY"
ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY"
HYPERBOLIC_API_KEY="$HYPERBOLIC_API_KEY"
XAI_API_KEY="$XAI_API_KEY"
INFURA_API_KEY="$INFURA_API_KEY"
PINATA_API_KEY="$PINATA_API_KEY"
EOL
    
    # Also update the source installer directory for future upgrades
    cat > "$INSTALLER_DIR/.api_keys" << EOL
OPENROUTER_API_KEY="$OPENROUTER_API_KEY"
OPENAI_API_KEY="$OPENAI_API_KEY"
ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY"
HYPERBOLIC_API_KEY="$HYPERBOLIC_API_KEY"
XAI_API_KEY="$XAI_API_KEY"
INFURA_API_KEY="$INFURA_API_KEY"
PINATA_API_KEY="$PINATA_API_KEY"
EOL
    
    echo -e "${GREEN}API keys saved successfully.${NC}"
    echo -e "${BLUE}Keys will be applied to AI Node during upgrade process.${NC}"

    # ──────────────────────────────────────────────────────────────────────
    # Apply Pinata JWT to the External Adapter env now (not just .api_keys).
    # Historically the upgrader updated .api_keys but never touched
    # external-adapter/.env, where IPFS_PINNING_KEY actually lives — so any
    # rotation prompted above silently never reached the EA, causing 401
    # "INVALID_CREDENTIALS" Pinata uploads even after operators thought
    # they'd updated the key.
    # ──────────────────────────────────────────────────────────────────────
    ADAPTER_ENV_FILE="$TARGET_DIR/external-adapter/.env"
    if [ -f "$ADAPTER_ENV_FILE" ]; then
        # IPFS_PINNING_KEY ← PINATA_API_KEY
        if grep -q "^IPFS_PINNING_KEY=" "$ADAPTER_ENV_FILE"; then
            sed -i.bak "s|^IPFS_PINNING_KEY=.*|IPFS_PINNING_KEY=${PINATA_API_KEY}|" "$ADAPTER_ENV_FILE"
        else
            printf '\nIPFS_PINNING_KEY=%s\n' "${PINATA_API_KEY}" >> "$ADAPTER_ENV_FILE"
        fi
        # IPFS_PINNING_SERVICE — write a sensible default if absent so the EA
        # doesn't have to fall back to in-code defaults.
        if ! grep -q "^IPFS_PINNING_SERVICE=" "$ADAPTER_ENV_FILE"; then
            printf 'IPFS_PINNING_SERVICE=https://api.pinata.cloud\n' >> "$ADAPTER_ENV_FILE"
        fi
        if [ -n "$PINATA_API_KEY" ]; then
            echo -e "${GREEN}Pinata JWT applied to external-adapter/.env (IPFS_PINNING_KEY).${NC}"
        else
            echo -e "${YELLOW}Pinata JWT cleared in external-adapter/.env (IPFS_PINNING_KEY blanked).${NC}"
            echo -e "${YELLOW}Note: with no JWT, IPFS uploads will fail at runtime.${NC}"
        fi
        # Validate JWT format if a key was provided — cheap sanity check.
        if [ -n "$PINATA_API_KEY" ]; then
            _segs=$(echo "$PINATA_API_KEY" | awk -F. '{print NF}')
            if [ "$_segs" != "3" ] || [ "${PINATA_API_KEY:0:3}" != "eyJ" ]; then
                echo -e "${YELLOW}⚠ Heads up: the value you provided doesn't look like a JWT${NC}"
                echo -e "${YELLOW}  (expected 3 dot-separated segments starting with 'eyJ'; got $_segs segment(s)).${NC}"
                echo -e "${YELLOW}  IPFS uploads will fail until a valid JWT is set.${NC}"
                echo -e "${YELLOW}  Use $TARGET_DIR/update-pinata-key.sh to rotate, or edit $ADAPTER_ENV_FILE directly.${NC}"
            fi
        fi
        echo -e "${BLUE}If the EA is currently running, restart it to pick up the new JWT:${NC}"
        echo -e "${BLUE}  $TARGET_DIR/external-adapter/stop.sh && $TARGET_DIR/external-adapter/start.sh${NC}"
    else
        echo -e "${YELLOW}⚠ external-adapter/.env not found at $ADAPTER_ENV_FILE${NC}"
        echo -e "${YELLOW}  The new Pinata JWT was saved to .api_keys but not applied to the EA.${NC}"
        echo -e "${YELLOW}  After installing the EA, run: $TARGET_DIR/update-pinata-key.sh${NC}"
    fi

    # ──────────────────────────────────────────────────────────────────────
    # JUSTIFIER_MODEL — the AI Node's final-justification model. Previously
    # not touched by the upgrade flow at all, so operators who picked the
    # wrong value at install time (commonly: an Ollama model on a host
    # without a running Ollama daemon) had no supported way to fix it
    # through this script.
    # ──────────────────────────────────────────────────────────────────────
    AI_NODE_ENV_LOCAL="$TARGET_DIR/ai-node/.env.local"
    CURRENT_JUSTIFIER=""
    if [ -f "$AI_NODE_ENV_LOCAL" ] && grep -q '^JUSTIFIER_MODEL=' "$AI_NODE_ENV_LOCAL"; then
        CURRENT_JUSTIFIER=$(grep '^JUSTIFIER_MODEL=' "$AI_NODE_ENV_LOCAL" | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
    fi
    echo ""
    echo -e "${BLUE}AI Node Justifier Model${NC}"
    echo -e "${YELLOW}The justifier produces the final consolidated explanation for each${NC}"
    echo -e "${YELLOW}arbitration. Format: Provider:model-name (case-insensitive provider).${NC}"
    echo -e "${YELLOW}Accepted providers: OpenAI, Anthropic, xAI, Hyperbolic, Open-source (Ollama).${NC}"
    echo -e "${YELLOW}Ollama is local-only — picking it without a running Ollama daemon breaks${NC}"
    echo -e "${YELLOW}every reveal. The models this release offers: python3 $UTIL_DIR/justifier-models.py menu${NC}"
    if [ -n "$CURRENT_JUSTIFIER" ]; then
        echo -e "${BLUE}Current JUSTIFIER_MODEL: $CURRENT_JUSTIFIER${NC}"
    else
        echo -e "${BLUE}Current JUSTIFIER_MODEL: (not set)${NC}"
    fi
    # A model its provider retired answers nothing: no justification is written and every
    # code-review claim fails at the justifier. Said here whatever the answer below is; the
    # node's setting is the operator's, so it is not changed without one (the doctor's
    # ai.justifier_model fails on it after the upgrade, and its hint is the command).
    if [ -n "$CURRENT_JUSTIFIER" ] && JUSTIFIER_RETIRED="$(python3 "$UTIL_DIR/justifier-models.py" retired "$CURRENT_JUSTIFIER" 2>/dev/null)"; then
        JUSTIFIER_RETIRED_USE="$(printf '%s' "$JUSTIFIER_RETIRED" | cut -f2)"
        echo -e "${RED}JUSTIFIER MODEL RETIRED: $CURRENT_JUSTIFIER was retired by its provider (since $(printf '%s' "$JUSTIFIER_RETIRED" | cut -f1)).${NC}"
        echo -e "${RED}This node writes no justification and fails every code-review claim until it is changed${JUSTIFIER_RETIRED_USE:+ (this release offers $JUSTIFIER_RETIRED_USE)}.${NC}"
        echo -e "${RED}Answer yes below, or run afterwards: $TARGET_DIR/update-justifier-model.sh --model \"${JUSTIFIER_RETIRED_USE:-Provider:model}\"${NC}"
    fi

    NEW_JUSTIFIER=""
    if ask_yes_no "Update JUSTIFIER_MODEL now?" "n" VA_UPGRADE_UPDATE_JUSTIFIER; then
        prompt_value "Enter new JUSTIFIER_MODEL (blank to keep current): " NEW_JUSTIFIER VA_JUSTIFIER_MODEL
        if [ -n "$NEW_JUSTIFIER" ]; then
            # Validate basic shape
            if [[ "$NEW_JUSTIFIER" != *:* ]]; then
                echo -e "${RED}Invalid value: missing ':' separator. Skipping JUSTIFIER_MODEL update.${NC}"
            elif python3 "$UTIL_DIR/justifier-models.py" retired "$NEW_JUSTIFIER" >/dev/null 2>&1; then
                echo -e "${RED}$NEW_JUSTIFIER was retired by its provider. Skipping JUSTIFIER_MODEL update.${NC}"
            else
                _prov=$(echo "${NEW_JUSTIFIER%%:*}" | tr '[:upper:]' '[:lower:]')
                case "$_prov" in
                    openai|anthropic|xai|grok|hyperbolic|"hyperbolic api"|ollama|open-source)
                        if [ -f "$AI_NODE_ENV_LOCAL" ]; then
                            if grep -q '^JUSTIFIER_MODEL=' "$AI_NODE_ENV_LOCAL"; then
                                sed -i.bak "s|^JUSTIFIER_MODEL=.*|JUSTIFIER_MODEL=${NEW_JUSTIFIER}|" "$AI_NODE_ENV_LOCAL"
                            else
                                printf '\nJUSTIFIER_MODEL=%s\n' "${NEW_JUSTIFIER}" >> "$AI_NODE_ENV_LOCAL"
                            fi
                            echo -e "${GREEN}JUSTIFIER_MODEL set to: $NEW_JUSTIFIER${NC}"
                            echo -e "${BLUE}If the AI Node is currently running, restart it to pick up the change:${NC}"
                            echo -e "${BLUE}  $TARGET_DIR/ai-node/stop.sh && $TARGET_DIR/ai-node/start.sh${NC}"
                            # Ollama-without-daemon foot-gun warning
                            if [ "$_prov" = "ollama" ] || [ "$_prov" = "open-source" ]; then
                                if ! curl -fsS --max-time 3 http://localhost:11434/api/tags >/dev/null 2>&1; then
                                    echo -e "${YELLOW}⚠ You selected an Ollama justifier but no Ollama daemon is running on localhost:11434.${NC}"
                                    echo -e "${YELLOW}  Ollama is LOCAL-ONLY — never routed via OpenRouter. Without Ollama${NC}"
                                    echo -e "${YELLOW}  running + the model pulled, every reveal will fail. Either start${NC}"
                                    echo -e "${YELLOW}  Ollama and 'ollama pull ${NEW_JUSTIFIER#*:}', or pick a non-Ollama${NC}"
                                    echo -e "${YELLOW}  class (python3 $UTIL_DIR/justifier-models.py menu lists them).${NC}"
                                fi
                            fi
                        else
                            echo -e "${YELLOW}⚠ ai-node/.env.local not found at $AI_NODE_ENV_LOCAL${NC}"
                            echo -e "${YELLOW}  Save the JUSTIFIER_MODEL value for later and re-run after the AI Node is installed:${NC}"
                            echo -e "${YELLOW}  $TARGET_DIR/update-justifier-model.sh --model \"$NEW_JUSTIFIER\"${NC}"
                        fi
                        ;;
                    *)
                        echo -e "${RED}Unknown provider class '${NEW_JUSTIFIER%%:*}'. Skipping update.${NC}"
                        echo -e "${YELLOW}Accepted: OpenAI, Anthropic, xAI, Hyperbolic, Open-source/Ollama${NC}"
                        ;;
                esac
            fi
        else
            echo -e "${BLUE}Keeping existing JUSTIFIER_MODEL.${NC}"
        fi
    fi
else
    echo -e "${BLUE}Skipping API key configuration. Existing keys will be preserved.${NC}"
fi

echo
echo -e "${BLUE}RPC Endpoint Configuration${NC}"
echo -e "${YELLOW}For best reliability, configure multiple RPC endpoints.${NC}"
echo -e "${YELLOW}This is especially recommended for mainnet deployments.${NC}"
echo -e "${YELLOW}Provide semicolon-separated HTTP and WS URLs (no spaces).${NC}"
echo -e "${YELLOW}Example: https://...;https://...${NC}"
echo -e "${YELLOW}RPC URLs are required for Chainlink and contract deployment.${NC}"
echo

normalize_rpc_list() {
    local raw="$1"
    raw="$(echo "$raw" | tr -d ' ' | sed 's/;*$//')"
    echo "$raw"
}

select_default_rpc() {
    local list="$1"
    local label="$2"
    local selected=""

    if [ -z "$list" ]; then
        echo ""
        return
    fi

    # Send menu display to stderr so only the result goes to stdout
    echo -e "${BLUE}Select default RPC for $label (used by Hardhat):${NC}" >&2
    IFS=';' read -r -a rpc_array <<< "$list"
    for i in "${!rpc_array[@]}"; do
        idx=$((i + 1))
        echo -e "  $idx) ${rpc_array[$i]}" >&2
    done
    while true; do
        prompt_value "Choose default RPC [1]: " choice "" 1
        if [ -z "$choice" ]; then
            choice=1
        fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#rpc_array[@]}" ]; then
            selected="${rpc_array[$((choice - 1))]}"
            break
        else
            echo -e "${RED}Please enter a number between 1 and ${#rpc_array[@]}.${NC}" >&2
        fi
    done
    echo "$selected"
}

prompt_rpc_urls() {
    local network_label="$1"
    local http_var_name="$2"
    local ws_var_name="$3"
    local http_input=""
    local ws_input=""
    local default_http=""
    local default_ws=""

    default_http="$(eval echo \$$http_var_name)"
    default_ws="$(eval echo \$$ws_var_name)"

    echo -e "${BLUE}${network_label} RPC endpoints:${NC}"
    prompt_value "Enter HTTP RPC URLs (semicolon-separated) [$default_http]: " http_input VA_RPC_HTTP_URLS
    prompt_value "Enter WS RPC URLs (semicolon-separated) [$default_ws]: " ws_input VA_RPC_WS_URLS

    if [ -z "$http_input" ]; then
        http_input="$default_http"
    fi
    if [ -z "$ws_input" ]; then
        ws_input="$default_ws"
    fi

    http_input="$(normalize_rpc_list "$http_input")"
    ws_input="$(normalize_rpc_list "$ws_input")"

    if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
        echo -e "${RED}Error: Both HTTP and WS URL lists are required.${NC}"
        # Re-prompt once
        prompt_value "Enter HTTP RPC URLs (semicolon-separated) [$default_http]: " http_input VA_RPC_HTTP_URLS
        prompt_value "Enter WS RPC URLs (semicolon-separated) [$default_ws]: " ws_input VA_RPC_WS_URLS
        if [ -z "$http_input" ]; then
            http_input="$default_http"
        fi
        if [ -z "$ws_input" ]; then
            ws_input="$default_ws"
        fi
        http_input="$(normalize_rpc_list "$http_input")"
        ws_input="$(normalize_rpc_list "$ws_input")"
        if [ -z "$http_input" ] || [ -z "$ws_input" ]; then
            echo -e "${RED}Error: Both HTTP and WS URL lists are required.${NC}"
            exit 1
        fi
    fi

    eval "$http_var_name=\"$http_input\""
    eval "$ws_var_name=\"$ws_input\""
}

if ask_yes_no "Would you like to update your RPC endpoint lists?" "n" VA_UPGRADE_UPDATE_RPC; then
    RPCS_CHANGED=true
    # Load existing RPCs if available
    if [ -f "$TARGET_DIR/installer/.env" ]; then
        source "$TARGET_DIR/installer/.env"
    fi

    if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
        prompt_rpc_urls "Base Mainnet" "BASE_MAINNET_RPC_HTTP_URLS" "BASE_MAINNET_RPC_WS_URLS"
        BASE_MAINNET_RPC_URL="$(select_default_rpc "$BASE_MAINNET_RPC_HTTP_URLS" "Base Mainnet")"
    else
        prompt_rpc_urls "Base Sepolia" "BASE_SEPOLIA_RPC_HTTP_URLS" "BASE_SEPOLIA_RPC_WS_URLS"
        BASE_SEPOLIA_RPC_URL="$(select_default_rpc "$BASE_SEPOLIA_RPC_HTTP_URLS" "Base Sepolia")"
    fi

    # Save RPC endpoint configuration to .env files (using grep+temp file to avoid sed issues with URLs)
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
    
    for var in BASE_SEPOLIA_RPC_HTTP_URLS BASE_SEPOLIA_RPC_WS_URLS BASE_MAINNET_RPC_HTTP_URLS BASE_MAINNET_RPC_WS_URLS; do
        var_value=$(eval echo \"\$$var\")
        if [ -n "$var_value" ]; then
            save_env_var "$var" "$var_value" "$TARGET_DIR/installer/.env"
            save_env_var "$var" "$var_value" "$INSTALLER_DIR/.env"
        fi
    done

    # Save default Hardhat RPC URLs based on selection
    if [ -n "$BASE_SEPOLIA_RPC_URL" ]; then
        save_env_var "BASE_SEPOLIA_RPC_URL" "$BASE_SEPOLIA_RPC_URL" "$TARGET_DIR/installer/.env"
        save_env_var "BASE_SEPOLIA_RPC_URL" "$BASE_SEPOLIA_RPC_URL" "$INSTALLER_DIR/.env"
    fi

    if [ -n "$BASE_MAINNET_RPC_URL" ]; then
        save_env_var "BASE_MAINNET_RPC_URL" "$BASE_MAINNET_RPC_URL" "$TARGET_DIR/installer/.env"
        save_env_var "BASE_MAINNET_RPC_URL" "$BASE_MAINNET_RPC_URL" "$INSTALLER_DIR/.env"
    fi
else
    echo -e "${BLUE}Skipping RPC endpoint updates. Existing values will be preserved.${NC}"
    RPCS_CHANGED=false
fi

# Preflight RPC connectivity check (uses current values)
echo -e "${YELLOW}Preflight: Checking RPC endpoint connectivity...${NC}"
if [ -f "$TARGET_DIR/installer/.env" ]; then
    source "$TARGET_DIR/installer/.env"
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

# Fallback: construct RPC URLs from Infura key for pre-multi-RPC installations
if [ -z "$RPC_HTTP_URLS" ] || [ -z "$RPC_WS_URLS" ]; then
    echo -e "${YELLOW}No RPC URL lists found in configuration. Checking for Infura API key fallback...${NC}"

    INFURA_KEY_FALLBACK=""
    if [ -n "$INFURA_API_KEY" ]; then
        INFURA_KEY_FALLBACK="$INFURA_API_KEY"
    elif [ -f "$TARGET_DIR/installer/.api_keys" ]; then
        source "$TARGET_DIR/installer/.api_keys"
        INFURA_KEY_FALLBACK="$INFURA_API_KEY"
    fi

    if [ -n "$INFURA_KEY_FALLBACK" ]; then
        echo -e "${BLUE}Found Infura API key. Constructing RPC URLs from Infura key...${NC}"
        if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
            RPC_HTTP_URLS="https://base-mainnet.infura.io/v3/$INFURA_KEY_FALLBACK"
            RPC_WS_URLS="wss://base-mainnet.infura.io/ws/v3/$INFURA_KEY_FALLBACK"
            BASE_MAINNET_RPC_HTTP_URLS="$RPC_HTTP_URLS"
            BASE_MAINNET_RPC_WS_URLS="$RPC_WS_URLS"
            BASE_MAINNET_RPC_URL="$RPC_HTTP_URLS"
        else
            RPC_HTTP_URLS="https://base-sepolia.infura.io/v3/$INFURA_KEY_FALLBACK"
            RPC_WS_URLS="wss://base-sepolia.infura.io/ws/v3/$INFURA_KEY_FALLBACK"
            BASE_SEPOLIA_RPC_HTTP_URLS="$RPC_HTTP_URLS"
            BASE_SEPOLIA_RPC_WS_URLS="$RPC_WS_URLS"
            BASE_SEPOLIA_RPC_URL="$RPC_HTTP_URLS"
        fi
        echo -e "${GREEN}Constructed RPC URLs from Infura key.${NC}"

        # Persist to .env files so this migration only needs to happen once
        save_env_var_preflight() {
            local var_name="$1"
            local var_val="$2"
            local env_file="$3"
            if [ -z "$var_val" ] || [ -z "$env_file" ]; then return; fi
            if [ -f "$env_file" ]; then
                grep -v "^$var_name=" "$env_file" > "${env_file}.tmp" 2>/dev/null || true
                mv "${env_file}.tmp" "$env_file"
            fi
            echo "$var_name=\"$var_val\"" >> "$env_file"
        }

        for env_target in "$TARGET_DIR/installer/.env" "$INSTALLER_DIR/.env"; do
            if [ "$DEPLOYMENT_NETWORK" = "base_mainnet" ]; then
                save_env_var_preflight "BASE_MAINNET_RPC_HTTP_URLS" "$RPC_HTTP_URLS" "$env_target"
                save_env_var_preflight "BASE_MAINNET_RPC_WS_URLS" "$RPC_WS_URLS" "$env_target"
                save_env_var_preflight "BASE_MAINNET_RPC_URL" "$RPC_HTTP_URLS" "$env_target"
            else
                save_env_var_preflight "BASE_SEPOLIA_RPC_HTTP_URLS" "$RPC_HTTP_URLS" "$env_target"
                save_env_var_preflight "BASE_SEPOLIA_RPC_WS_URLS" "$RPC_WS_URLS" "$env_target"
                save_env_var_preflight "BASE_SEPOLIA_RPC_URL" "$RPC_HTTP_URLS" "$env_target"
            fi
        done
        echo -e "${GREEN}RPC URL configuration migrated and saved to .env files.${NC}"
    else
        echo -e "${RED}Error: No RPC URL lists or Infura API key found.${NC}"
        echo -e "${YELLOW}Please re-run the upgrade and choose 'Yes' when asked to update RPC endpoints,${NC}"
        echo -e "${YELLOW}or add your RPC URLs to: $TARGET_DIR/installer/.env${NC}"
        exit 1
    fi
fi

IFS=';' read -r -a HTTP_URL_ARRAY <<< "$RPC_HTTP_URLS"
IFS=';' read -r -a WS_URL_ARRAY <<< "$RPC_WS_URLS"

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
    if ! ask_yes_no "Continue upgrade anyway?" "n" VA_CONTINUE_ON_RPC_FAILURE; then
        exit 1
    fi
else
    echo -e "${GREEN}RPC connectivity check passed.${NC}"
fi

if [ "$RPCS_CHANGED" = "true" ]; then
    echo -e "${YELLOW}IMPORTANT: RPCs were updated.${NC}"
    echo -e "${YELLOW}You must regenerate the Chainlink config when prompted later in this upgrade.${NC}"
    echo -e "${YELLOW}This is required for the new RPCs to take effect.${NC}"
fi

# A job template with its two timeouts and the transaction gas limit blanked, to tell a change in
# them from any other: apply-job-timeouts.sh sets those three on the live jobs, keeping their ids.
job_template_without_timeouts() {
    sed -E 's/^maxTaskDuration = "[^"]*"/maxTaskDuration = "N"/; s/timeout="[^"]*"([[:space:]]*#.*)?$/timeout="N"/; s/gasLimit="[^"]*"/gasLimit="N"/' "$1"
}

# job_template_preflight — the job template's question, settled before anything is stopped.
# A template that differs in more than its timeouts means the installed jobs are not the ones
# this release's adapter answers: they send no service credential, or lack the admission gates.
# Until 2026-11 that meant new jobs: new ids, a deregistration and a re-registration on chain,
# and every job's reputation gone, for a change of a few task lines. The live jobs are now
# replaced under their own ids after the restart (job-template.cjs, "Job template, after the
# restart"), so there is nothing to refuse here. Regeneration is still there for whoever asks
# for it (VA_UPGRADE_REGENERATE_JOBS=y, or yes at the prompt), and a node registered on
# separate classes cannot do that one here: found after stop-arbiter.sh, that left the node
# down, so it is found here, with the node running. Returns 1 with the reason printed.
job_template_preflight() {
    local repo_job_spec="$REPO_CHAINLINK_NODE/basicJobSpec"
    local target_job_spec="$TARGET_CHAINLINK_NODE/basicJobSpec"

    if [ ! -f "$repo_job_spec" ]; then
        echo -e "${RED}Cannot configure authenticated jobs: source basicJobSpec is missing.${NC}"
        return 1
    fi
    if [ ! -f "$target_job_spec" ]; then
        echo -e "${RED}Cannot verify bridge authentication: installed basicJobSpec is missing. Configure authenticated jobs before upgrading.${NC}"
        return 1
    fi
    if [ "$(job_template_without_timeouts "$repo_job_spec")" = "$(job_template_without_timeouts "$target_job_spec")" ]; then
        return 0
    fi
    # Only a regeneration that was asked for can be refused here (the default is the in-place update).
    if unattended_mode && [ "$(_va_yes_no_value "${VA_UPGRADE_REGENERATE_JOBS:-n}")" = "y" ] && [ -f "$TARGET_DIR/installer/.contracts" ]; then
        if ( source "$TARGET_DIR/installer/.contracts" >/dev/null 2>&1; [ "${REGISTRATION_SPLIT:-}" = "true" ] ); then
            echo -e "${RED}VA_UPGRADE_REGENERATE_JOBS=y, and this node's jobs are registered on separate classes (REGISTRATION_SPLIT in installer/.contracts): the upgrade cannot regenerate them. Leave the answer out: the jobs are then updated under their own ids, with nothing to register.${NC}"
            return 1
        fi
        # v2 (the beacon-branch keeper): regenerated jobs get new ids, and a new id is a new arbiter key.
        # Re-registering would exit the old keys (their stake locked for the unbonding period, 2 days),
        # take a second stake for the new ones and start them from fresh scores. Refused while registered.
        if ( source "$TARGET_DIR/installer/.contracts" >/dev/null 2>&1
                [ -n "${AGGREGATOR_ADDRESS:-}" ] && case "${AGGREGATOR_REGISTRATION_ACTIVE:-true}" in false|False|FALSE|0|no|No|NO) false ;; *) true ;; esac ); then
            echo -e "${RED}VA_UPGRADE_REGENERATE_JOBS=y, and this node is registered with the dispatcher. Regenerating would give the jobs new ids: in v2 that exits the registered keys (stake locked for 2 days), needs a second stake and resets their scores. Leave the answer out: the jobs are then updated under their own ids, with nothing to register. To regenerate anyway, exit first (unregister-oracle.sh, and again after the unbonding period), then upgrade.${NC}"
            return 1
        fi
    fi
    return 0
}

# Which operator contract is this? Read before anything is stopped, on the chain the install
# names (job-template.cjs mode; check-request-authorization.cjs holds the rules):
#   v1      request authorization is in the contract; the jobs are the template as it is.
#   legacy  a contract from before it. Until 2026-11 the upgrade refused such a node, which
#           put every later fix behind a new contract, new job ids and a re-registration.
#           It now goes on: after the restart each job is replaced under its own id by one
#           that asks the ReputationKeeper about the requester before it calls the adapter.
#           The contract itself is replaced by installer/bin/migrate-operator.sh, when the
#           owner chooses to.
# An RPC that does not answer is neither: the upgrade stops here, with the node running.
OPERATOR_MODE_RC=0
OPERATOR_MODE_JSON=$(REQUEST_AUTH_RPC_URLS="$RPC_HTTP_URLS" node "$UTIL_DIR/job-template.cjs" mode --install-dir "$TARGET_DIR") || OPERATOR_MODE_RC=$?
if [ "$OPERATOR_MODE_RC" -ne 0 ]; then
    echo -e "${YELLOW}Nothing was changed, and the arbiter was not stopped.${NC}"
    exit 1
fi
export VERDIKTA_OPERATOR_MODE_JSON="$OPERATOR_MODE_JSON"
case "$OPERATOR_MODE_JSON" in
    *'"mode":"v1"'*)
        echo -e "${GREEN}Operator request-authorization v1 verified.${NC}"
        ;;
    *'"mode":"legacy"'*)
        LEGACY_KEEPER=$(printf '%s' "$OPERATOR_MODE_JSON" | sed -E 's/.*"keeper":"(0x[0-9a-fA-F]{40})".*/\1/')
        echo -e "${YELLOW}This node's operator contract predates request authorization: it accepts a request from any address.${NC}"
        echo -e "${YELLOW}The upgrade goes on. After the restart each job is replaced, under its own id, by one that asks the${NC}"
        echo -e "${YELLOW}ReputationKeeper $LEGACY_KEEPER whether the requester is approved before it calls the adapter.${NC}"
        echo -e "${YELLOW}Nothing happens on chain: job ids, registration, stake and reputation stay as they are.${NC}"
        echo -e "${YELLOW}To put the check into the contract itself, run installer/bin/migrate-operator.sh when it suits you.${NC}"
        ;;
    *)
        echo -e "${RED}Could not read the operator's description. Nothing was changed, and the arbiter was not stopped.${NC}"
        exit 1
        ;;
esac

JOB_PREFLIGHT_RC=0
job_template_preflight || JOB_PREFLIGHT_RC=$?
if [ "$JOB_PREFLIGHT_RC" -ne 0 ]; then
    echo -e "${YELLOW}Nothing was changed, and the arbiter was not stopped.${NC}"
    exit 1
fi

# Ask for confirmation before upgrading
echo
echo -e "${YELLOW}The following components will be upgraded:${NC}"
echo -e "- AI Node"
echo -e "- External Adapter"
echo -e "- Chainlink Node configuration files"
echo -e "- Management Scripts"
echo
if [ $ARBITER_RUNNING -eq 1 ]; then
    echo -e "${YELLOW}Note: The arbiter is currently running and will be stopped for the upgrade.${NC}"
fi
echo

if ! ask_yes_no "Do you want to proceed with the upgrade?" "y" VA_UPGRADE_PROCEED; then
    echo -e "${YELLOW}Upgrade cancelled by user.${NC}"
    exit 0
fi

# Hold the code runner's maintenance lock for the whole upgrade (design §9.6), so that one maintenance
# operation runs at a time: while it exists the runner admits no run and /health is 503. The EXIT trap
# lets it go however this script ends, and only if it is still this run's. A sandbox operation still
# running means no upgrade yet, or it would lift the lock from under this one. One an operator set
# stays theirs. `kill -9` can leave it, and then code review refuses until it is removed (the doctor
# names it). What keeps claims off a new release is not this: the runner holds itself to a conformance
# pass for its own source, whichever way this script ends (code-runner/src/conformance.js).
# The tool holds the lock's rules (`lock`): the repo's copy, since the installed one may be old.
CODE_RUNNER_LOCK_HELD=0
release_code_runner_lock() {
    if [ "$CODE_RUNNER_LOCK_HELD" = "1" ]; then
        bash "$UTIL_DIR/code-review-sandbox.sh" unlock --pid $$ --install-dir "$TARGET_DIR" || true
    fi
}
# Let go by upgrade_exit_trap (the script's one EXIT trap, armed at the top), after it has reported a failure.
export CODE_REVIEW_LOCK_PARENT=$$
if [ -f "$TARGET_DIR/code-runner/.env" ]; then
    CODE_RUNNER_LOCK_RC=0
    bash "$UTIL_DIR/code-review-sandbox.sh" lock --pid $$ --install-dir "$TARGET_DIR" || CODE_RUNNER_LOCK_RC=$?
    case "$CODE_RUNNER_LOCK_RC" in
        0) CODE_RUNNER_LOCK_HELD=1 ;;
        2) echo -e "${YELLOW}The code runner's maintenance lock was set by hand: leaving it.${NC}" ;;
        *) echo -e "${RED}Nothing was changed: run the upgrade when that operation ends (exit $CODE_RUNNER_LOCK_RC).${NC}"
           exit 1 ;;
    esac
fi

# Pending reveals (review 2026-12-09, M25). A commit this node made is revealed when its round is
# promoted, seconds to minutes later; a reveal request that finds the node mid-upgrade can fail its
# Chainlink run, and a failed reveal is a penalty and a block. external-adapter/scripts/
# pending-reveals.js lists the commits that still wait (exit 0: none, 1: some, 2: store unreadable).
# The wait is bounded, because the node goes on taking new requests while it waits and a commit
# that was never promoted stays listed for its whole window. The adapter has no switch that makes
# it refuse new commits while it still serves reveals (looked for on 2026-12-09: no drain or
# maintenance mode in external-adapter/src), so on a node with steady traffic the list never
# empties, and the wait says so instead of looking stuck:
#   VERDIKTA_UPGRADE_REVEAL_WAIT   seconds to wait for the list to empty (default 300; 0: do not wait)
#   VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS   when some are still pending after the wait: y goes on,
#       n stops with nothing changed. Unattended default y (a node with steady traffic always has a
#       commit younger than its window, and an upgrade that never runs is worse: the Chainlink node
#       is stopped with the adapter and picks up the reveal requests it missed when both are back);
#       interactive default n.
# Exit codes are read with `|| rc=$?`: the ERR trap is armed (see the trap tests).
wait_for_pending_reveals() {
    local script="$TARGET_EXTERNAL_ADAPTER/scripts/pending-reveals.js"
    local limit="${VERDIKTA_UPGRADE_REVEAL_WAIT:-300}" step="${VERDIKTA_UPGRADE_REVEAL_POLL:-15}" waited=0 rc=0 out=""
    case "$limit" in ''|*[!0-9]*) limit=300 ;; esac
    case "$step" in ''|*[!0-9]*|0) step=15 ;; esac
    if [ ! -f "$script" ]; then
        echo -e "${YELLOW}This installation has no pending-reveals check yet (it comes with this upgrade): not waiting for reveals.${NC}"
        return 0
    fi
    while :; do
        rc=0
        out="$(cd "$TARGET_EXTERNAL_ADAPTER" && node scripts/pending-reveals.js 2>&1)" || rc=$?
        if [ "$rc" = "0" ]; then
            echo -e "${GREEN}No reveal is pending.${NC}"
            return 0
        fi
        if [ "$rc" != "1" ]; then
            echo -e "${YELLOW}Could not read the commit store (exit $rc): $out${NC}"
            echo -e "${YELLOW}Not waiting for reveals. If this node committed in the last 15 minutes, stop here and look.${NC}"
            break
        fi
        if [ "$waited" -ge "$limit" ]; then
            echo "$out"
            echo -e "${YELLOW}Commits of this node still wait for their reveal after ${waited}s.${NC}"
            echo -e "${YELLOW}That is expected on a busy node: it kept taking new requests during the wait (the adapter cannot${NC}"
            echo -e "${YELLOW}yet refuse new commits while it serves reveals), and every commit stays listed until its round is${NC}"
            echo -e "${YELLOW}promoted or its window ends. A longer wait (VERDIKTA_UPGRADE_REVEAL_WAIT) does not help on such a${NC}"
            echo -e "${YELLOW}node; a quiet hour does.${NC}"
            break
        fi
        [ "$waited" -eq 0 ] && echo "$out" && echo -e "${BLUE}Waiting up to ${limit}s for them to be revealed before the node is stopped...${NC}" \
            && echo -e "${BLUE}(The node keeps taking new requests meanwhile, so on a busy node the list may not empty in that time.)${NC}"
        sleep "$step"
        waited=$((waited + step))
    done
    echo -e "${YELLOW}Stopping the node now can lose those reveals (each one a penalty and a 24-hour block)${NC}"
    echo -e "${YELLOW}if the node is not back before their rounds end.${NC}"
    if ask_yes_no "Stop the node and upgrade anyway?" "n" VA_UPGRADE_PROCEED_WITH_PENDING_REVEALS y; then
        return 0
    fi
    return 1
}

# If arbiter is running, stop it
if [ $ARBITER_RUNNING -eq 1 ]; then
    REVEAL_WAIT_RC=0
    wait_for_pending_reveals || REVEAL_WAIT_RC=$?
    if [ "$REVEAL_WAIT_RC" != "0" ]; then
        echo -e "${YELLOW}Nothing was changed and the node is still running. Run the upgrade again when no reveal is pending:${NC}"
        echo -e "${YELLOW}  cd $TARGET_EXTERNAL_ADAPTER && node scripts/pending-reveals.js${NC}"
        exit 1
    fi
    echo -e "${BLUE}Stopping arbiter...${NC}"
    "$TARGET_DIR/stop-arbiter.sh"
    echo -e "${GREEN}Arbiter stopped successfully.${NC}"
else
    echo -e "${GREEN}Arbiter is not running. Proceeding with upgrade...${NC}"
fi

# Ask if user wants to create a backup
echo -e "${BLUE}Backup Creation${NC}"
echo -e "${YELLOW}A backup of your current installation can be created before upgrading.${NC}"
echo -e "${YELLOW}This allows you to restore if something goes wrong, but takes time and disk space.${NC}"
echo ""

if ask_yes_no "Would you like to create a backup before upgrading? (Recommended for production)" "y" VA_UPGRADE_BACKUP; then
    create_backup "$TARGET_DIR"
    if [ $? -ne 0 ]; then
        exit 1
    fi
    # The copy came with this run's lock. Restored, it would refuse every claim from then on.
    if [ -n "$BACKUP_DIR" ]; then
        rm -f "$BACKUP_DIR/code-runner-state/maintenance"
    fi
    # Only now that the new copy exists: keep the newest N, drop the rest (#47).
    prune_old_backups "$TARGET_DIR" "$(resolve_backup_keep)"
else
    echo -e "${YELLOW}Skipping backup creation. Proceeding with upgrade...${NC}"
    echo -e "${RED}WARNING: No backup will be available if the upgrade fails!${NC}"
    # Unattended, VA_UPGRADE_BACKUP=n already answered this deliberately: with
    # no answer key and the interactive default (n) the run used to cancel
    # itself and exit 0 — a no-op that callers read as a successful upgrade (#49).
    if ! ask_yes_no "Are you sure you want to continue without a backup?" "n" "" y; then
        echo -e "${YELLOW}Upgrade cancelled by user.${NC}"
        exit 0
    fi
    BACKUP_DIR=""  # Clear backup directory since no backup was created
fi

# Mark that upgrade is in progress
UPGRADE_IN_PROGRESS=1

node "$UTIL_DIR/configure-service-auth.cjs" configure "$TARGET_DIR"
export VERDIKTA_AUTH_ROOT="$TARGET_DIR"

# Re-registration below must use the admission-aware script, including on
# installations whose operator sources were previously left untouched.
mkdir -p "$TARGET_DIR/arbiter-operator/scripts/lib"
cp "$REPO_ROOT/arbiter-operator/scripts/register-oracle-cl.js" "$TARGET_DIR/arbiter-operator/scripts/register-oracle-cl.js"
cp "$REPO_ROOT/arbiter-operator/scripts/lib/request-authorization.js" "$TARGET_DIR/arbiter-operator/scripts/lib/request-authorization.js"

# Check for job specification template changes BEFORE component upgrades
echo -e "${BLUE}Checking for job specification template changes...${NC}"

# Function to check and regenerate job specs if needed (following the pattern of check_chainlink_config)
check_job_spec_template() {
    local repo_job_spec="$REPO_CHAINLINK_NODE/basicJobSpec"
    local target_job_spec="$TARGET_CHAINLINK_NODE/basicJobSpec"
    local target_jobs_dir="$TARGET_CHAINLINK_NODE/jobs"
    
    echo -e "${BLUE}Checking job specification template...${NC}"
    
    # Check if current repo template exists
    # (job_template_preflight refused both of these before the arbiter was stopped. The arbiter
    # is stopped by now, so nothing here may simply exit: cleanup_on_error restarts it.)
    if [ ! -f "$repo_job_spec" ]; then
        echo -e "${RED}Cannot configure authenticated jobs: source basicJobSpec is missing.${NC}"
        cleanup_on_error
        return 1
    fi
    
    # Check if target template exists (from previous install)
    if [ ! -f "$target_job_spec" ]; then
        echo -e "${RED}Cannot verify bridge authentication: installed basicJobSpec is missing. Configure authenticated jobs before upgrading.${NC}"
        cleanup_on_error
        return 1
    fi
    
    echo -e "${BLUE}Comparing job specification templates:${NC}"
    echo -e "${BLUE}  Current repo template: $repo_job_spec${NC}"
    echo -e "${BLUE}  Previous install template: $target_job_spec${NC}"
    
    # Compare the templates directly (no normalization needed since both are templates)
    if ! diff -q "$repo_job_spec" "$target_job_spec" > /dev/null 2>&1; then
        # A template that differs only in the two job timeouts (or the gas limit) needs no new job ids:
        # apply-job-timeouts.sh replaces the live jobs under the same ids after the
        # restart (the "Job timeouts, after the restart" block), with no on-chain action.
        if [ "$(job_template_without_timeouts "$repo_job_spec")" = "$(job_template_without_timeouts "$target_job_spec")" ]; then
            echo -e "${BLUE}The job template differs only in its timeouts or transaction gas limit: apply-job-timeouts.sh applies them after the restart, keeping the job ids.${NC}"
            return 0
        fi
        echo -e "${YELLOW}The job specification template has been updated since your last installation.${NC}"
        echo -e "${BLUE}After the restart each live job is replaced by this release's, under its own job id${NC}"
        echo -e "${BLUE}(job-template.cjs): nothing happens on chain, and registration, stake and reputation stay.${NC}"

        # Show the actual differences (the templates hold placeholders, no credential)
        echo -e "${BLUE}Template differences found:${NC}"
        diff "$target_job_spec" "$repo_job_spec" || true
        echo

        # Regeneration gives every job a new id: a deregistration, a re-registration and every
        # job's reputation, for the same tasks. It is the old answer to a changed template and
        # is kept for whoever asks for it; the default, attended or not, is the in-place update.
        if ask_yes_no "Create new jobs with new job ids instead? (Not needed for this: it re-registers the oracle on chain and resets each job's reputation)" "n" VA_UPGRADE_REGENERATE_JOBS n; then
            # Handle the job spec regeneration with proper aggregator management. It reads
            # its own steps' exit codes: a function has no ERR trap, and errexit would end
            # the upgrade in silence with the arbiter stopped.
            REGEN_RC=0
            regenerate_job_specs || REGEN_RC=$?
            if [ "$REGEN_RC" -eq 0 ]; then
                # Set flag to indicate jobs have been regenerated
                JOBS_ALREADY_REGENERATED=1
            elif [ -z "${JOB_REGEN_FAILED:-}" ]; then
                JOB_REGEN_FAILED="job regeneration stopped (exit $REGEN_RC); see the messages above"
            fi
        else
            echo -e "${BLUE}Keeping the job ids: the jobs are updated in place after the restart.${NC}"
        fi
    else
        echo -e "${GREEN}Job specification template is up to date.${NC}"
    fi
}

# Function to regenerate job specs (similar to how chainlink config is regenerated)
regenerate_job_specs() {
    echo -e "${BLUE}Regenerating job specifications from template...${NC}"
    
    if [ -f "$TARGET_DIR/installer/.contracts" ]; then
        source "$TARGET_DIR/installer/.contracts"

        # Jobs registered on separate classes (VA_REGISTER_JOB_IDS): this path registers every new job
        # on one class, which would put a stake's tiers together. Refused before anything is touched.
        if [ "${REGISTRATION_SPLIT:-}" = "true" ]; then
            echo -e "${RED}This node's jobs are registered on separate classes, and regeneration would register every new job on one. Nothing was changed.${NC}"
            JOB_REGEN_FAILED="this node's jobs are registered on separate classes (REGISTRATION_SPLIT in installer/.contracts), so they were not regenerated; unregister them, run configure-node.sh and register each class with VA_REGISTER_JOB_IDS"
            return 1
        fi

        # v2: new job ids are new arbiter keys. A registered node cannot regenerate here (an exit
        # locks the stake for 2 days, the new ids need a second stake and start from fresh scores);
        # job_template_preflight refuses it before the stop, and this repeats the check.
        if [ -n "${AGGREGATOR_ADDRESS:-}" ]; then
            case "${AGGREGATOR_REGISTRATION_ACTIVE:-true}" in
                false|False|FALSE|0|no|No|NO) ;;
                *)
                    echo -e "${RED}This node is registered with $AGGREGATOR_ADDRESS: regenerating would replace its job ids, which in v2 means exiting the registered keys. Nothing was changed.${NC}"
                    JOB_REGEN_FAILED="this node is registered, so its jobs were not regenerated (new job ids are new keys in v2: an exit locks the stake for 2 days, and the new ids need a second stake); apply the template change in place, or unregister and complete the exit first"
                    return 1 ;;
            esac
        fi
    fi

    # Step 1: the keeper, not installer/.contracts, says what is registered (#190; a job the
    # file no longer named was left registered on the v1 keeper on Base mainnet, 2026-11-11).
    # A registered node was refused above; when an aggregator is recorded but the file says
    # the node is not registered, every job id the keeper still holds for this operator is
    # exited first (VA_DEREGISTER_ALL_REGISTERED=y: requestExit, or completeExit when due),
    # and the script fails unless none is left selectable, so a new id cannot leave an old
    # key drawable with no node behind it. A failure stops before any job changes. This step
    # runs before the upgrade refreshes the install's scripts, so the copies this checkout
    # ships are put in place first.
    local aggregator_addr="${AGGREGATOR_ADDRESS:-}"
    if [ -n "$aggregator_addr" ]; then
        echo -e "${BLUE}Step 1: Checking the dispatcher for job ids of this operator that are still registered...${NC}"
        if [ -f "$UTIL_DIR/unregister-oracle.sh" ] && [ -d "$TARGET_DIR/arbiter-operator/scripts" ] \
           && [ -f "$REPO_ROOT/arbiter-operator/scripts/lib/registry.js" ]; then
            if ! { cp "$UTIL_DIR/unregister-oracle.sh" "$TARGET_DIR/unregister-oracle.sh" \
                   && chmod +x "$TARGET_DIR/unregister-oracle.sh" \
                   && mkdir -p "$TARGET_DIR/arbiter-operator/scripts/lib" \
                   && cp "$REPO_ROOT/arbiter-operator/scripts/unregister-oracle-cl.js" "$TARGET_DIR/arbiter-operator/scripts/unregister-oracle-cl.js" \
                   && cp "$REPO_ROOT/arbiter-operator/scripts/lib/"*.js "$TARGET_DIR/arbiter-operator/scripts/lib/"; }; then
                echo -e "${RED}Could not put this release's deregistration scripts in $TARGET_DIR. The jobs and the stake on them are unchanged.${NC}"
                JOB_REGEN_FAILED="this release's deregistration scripts could not be copied into $TARGET_DIR; the jobs and the stake on them are unchanged"
                return 1
            fi
            if [ -f "$INSTALLER_DIR/lib/prompts.sh" ]; then
                if ! { mkdir -p "$TARGET_DIR/installer/lib" \
                       && cp "$INSTALLER_DIR/lib/prompts.sh" "$TARGET_DIR/installer/lib/prompts.sh"; }; then
                    echo -e "${RED}Could not put this release's prompts.sh in $TARGET_DIR/installer/lib. The jobs and the stake on them are unchanged.${NC}"
                    JOB_REGEN_FAILED="this release's installer/lib/prompts.sh could not be copied into $TARGET_DIR; the jobs and the stake on them are unchanged"
                    return 1
                fi
            fi
        fi
        if [ -f "$TARGET_DIR/unregister-oracle.sh" ]; then
            cd "$TARGET_DIR" || return 1
            # Use the existing unregister script non-interactively
            local unregister_rc=0
            if unattended_mode; then
                VA_DEREGISTER_ALL_REGISTERED=y VA_DEREGISTER_ORACLE=y VA_AGGREGATOR_ADDRESS="$aggregator_addr" bash unregister-oracle.sh --unattended || unregister_rc=$?
            else
                VA_DEREGISTER_ALL_REGISTERED=y bash unregister-oracle.sh <<< "$(printf 'y\n%s\ny' "$aggregator_addr")" || unregister_rc=$?
            fi
            if [ "$unregister_rc" -eq 0 ]; then
                echo -e "${GREEN}The dispatcher holds no selectable job id for this operator${NC}"
            else
                echo -e "${RED}The exit check failed (exit $unregister_rc). Regenerating the jobs now could leave a registered key with no node behind it: the jobs are unchanged.${NC}"
                JOB_REGEN_FAILED="the exit check failed (unregister-oracle.sh --all-registered exit $unregister_rc); new job ids could have left a registered key with no node behind it, so the jobs are unchanged"
                return 1
            fi
        else
            echo -e "${RED}unregister-oracle.sh not found at $TARGET_DIR — cannot check the dispatcher for registered job ids. The jobs are unchanged.${NC}"
            JOB_REGEN_FAILED="unregister-oracle.sh not found at $TARGET_DIR, so the dispatcher could not be checked for registered job ids; the jobs are unchanged"
            return 1
        fi
    fi

    # Step 2: Regenerate job specifications (requires Chainlink node to be running)
    echo -e "${BLUE}Step 2: Regenerating job specifications...${NC}"
    echo -e "${YELLOW}Note: The Chainlink node needs to be running for job regeneration.${NC}"
    
    # Check if Chainlink node is running
    if ! docker ps | grep -q "chainlink"; then
        echo -e "${BLUE}Starting Chainlink node temporarily for job regeneration...${NC}"
        cd "$TARGET_DIR" || return 1
        if [ -f "$TARGET_DIR/start-arbiter.sh" ]; then
            # Start just the Chainlink node (not the full arbiter)
            local start_rc=0
            if docker ps -a | grep -q "chainlink"; then
                docker start chainlink || start_rc=$?
            else
                echo -e "${YELLOW}Warning: Chainlink container not found. Starting full arbiter...${NC}"
                bash "$TARGET_DIR/start-arbiter.sh" || start_rc=$?
            fi
            if [ "$start_rc" -ne 0 ]; then
                echo -e "${RED}Error: could not start the Chainlink node (exit $start_rc).${NC}"
                JOB_REGEN_FAILED="the Chainlink node would not start for the regeneration (exit $start_rc)"
                return 1
            fi
            
            # Wait for Chainlink node to be ready
            echo -e "${BLUE}Waiting for Chainlink node to be ready...${NC}"
            for i in {1..30}; do
                if curl -s http://localhost:6688/health > /dev/null; then
                    echo -e "${GREEN}Chainlink node is ready!${NC}"
                    break
                fi
                if [ $i -eq 30 ]; then
                    echo -e "${RED}Error: Chainlink node failed to start within 60 seconds${NC}"
                    JOB_REGEN_FAILED="the Chainlink node did not answer within 60 seconds"
                    return 1
                fi
                sleep 2
            done
        else
            echo -e "${RED}Error: start-arbiter.sh not found at $TARGET_DIR${NC}"
            JOB_REGEN_FAILED="start-arbiter.sh not found at $TARGET_DIR"
            return 1
        fi
    else
        echo -e "${GREEN}Chainlink node is already running.${NC}"
    fi
    
    # Now run the job configuration
    cd "$SCRIPT_DIR" || return 1
    local configure_rc=0
    bash "$SCRIPT_DIR/configure-node.sh" || configure_rc=$?
    
    if [ "$configure_rc" -eq 0 ]; then
        echo -e "${GREEN}Job specifications regenerated successfully!${NC}"
        
        # Update the target installation with the new contracts file. register-oracle.sh reads
        # that file: from a stale copy it would lock stake on job ids that no longer exist.
        if [ -f "$INSTALLER_DIR/.contracts" ]; then
            if ! cp "$INSTALLER_DIR/.contracts" "$TARGET_DIR/installer/.contracts"; then
                echo -e "${RED}Error: could not copy the new contracts file to $TARGET_DIR/installer/.contracts. Not registering from the old one.${NC}"
                JOB_REGEN_FAILED="the new jobs were created but $TARGET_DIR/installer/.contracts could not be updated from $INSTALLER_DIR/.contracts; copy it, then run $TARGET_DIR/register-oracle.sh"
                cd "$TARGET_DIR" || return 1
                if [ -f "$TARGET_DIR/stop-arbiter.sh" ]; then
                    bash "$TARGET_DIR/stop-arbiter.sh" || \
                        echo -e "${YELLOW}Warning: stop-arbiter.sh failed.${NC}"
                fi
                return 1
            fi
            echo -e "${GREEN}Updated contracts configuration copied to target installation${NC}"
        fi
        
        echo -e "${GREEN}Job specification regeneration completed successfully! Register the new job ids with $TARGET_DIR/register-oracle.sh when you are ready.${NC}"

        # Stop the arbiter again since the upgrade script will handle restart later
        echo -e "${BLUE}Stopping arbiter to continue with upgrade process...${NC}"
        cd "$TARGET_DIR" || return 1
        if [ -f "$TARGET_DIR/stop-arbiter.sh" ]; then
            if bash "$TARGET_DIR/stop-arbiter.sh"; then
                echo -e "${GREEN}Arbiter stopped. Upgrade will continue.${NC}"
            else
                echo -e "${YELLOW}Warning: stop-arbiter.sh failed. The upgrade continues; check the services after it.${NC}"
            fi
        else
            echo -e "${YELLOW}Warning: stop-arbiter.sh not found. You may need to manually stop services.${NC}"
        fi
    else
        echo -e "${RED}Error: Job specification regeneration failed!${NC}"
        # configure-node.sh deletes the old jobs before it creates the new ones, and may stop
        # before it updates .contracts: that file may name jobs that are gone, and registering
        # from it would lock stake on them.
        JOB_REGEN_FAILED="creating the new jobs failed (configure-node.sh exit $configure_rc); the old jobs may already be deleted, and $TARGET_DIR/installer/.contracts may still name them. Do not register from it: fix the cause, run the job reconfiguration again, check the live job ids in the Chainlink UI, then run $TARGET_DIR/register-oracle.sh"
        
        # If job regeneration failed, still try to stop the arbiter
        echo -e "${BLUE}Stopping arbiter after failed job regeneration...${NC}"
        cd "$TARGET_DIR" || return 1
        if [ -f "$TARGET_DIR/stop-arbiter.sh" ]; then
            bash "$TARGET_DIR/stop-arbiter.sh" || \
                echo -e "${YELLOW}Warning: stop-arbiter.sh failed.${NC}"
        fi
        return 1
    fi
}

# Call the job spec template check function (before component upgrades). Its exit code
# is read: a failing command in a function does not fire the ERR trap, errexit would just
# end the upgrade with the arbiter stopped and nothing said.
JOB_TEMPLATE_RC=0
check_job_spec_template || JOB_TEMPLATE_RC=$?
if [ "$JOB_TEMPLATE_RC" -ne 0 ] && [ -z "${JOB_REGEN_FAILED:-}" ]; then
    JOB_REGEN_FAILED="the job template check stopped (exit $JOB_TEMPLATE_RC); see the messages above"
fi

# Pre-upgrade: Force fresh install of @verdikta/common in DEV folder to ensure latest ClassID data
echo -e "${BLUE}Pre-upgrade: Forcing fresh install of @verdikta/common in dev folder...${NC}"
echo -e "${BLUE}Note: This bypasses npm cache to ensure latest ClassID data (including new ClassIDs)${NC}"

# Force reinstall in DEV AI Node, unless its package.json pins one exact
# release (installer/util/common-pin.js): that pin wins over `latest`, so the
# upgrade never replaces it (the stake-attestation prerelease carries the
# code-review gates, and the AI Node and adapter must agree on it).
if [ -d "$REPO_AI_NODE" ] && DEV_COMMON_PIN=$(node "$UTIL_DIR/common-pin.js" "$REPO_AI_NODE"); then
    echo -e "${BLUE}DEV AI Node pins @verdikta/common@${DEV_COMMON_PIN}; installing exactly that release.${NC}"
    cd "$REPO_AI_NODE"
    npm install "@verdikta/common@${DEV_COMMON_PIN}" --save-exact
    cd "$SCRIPT_DIR"
elif [ -d "$REPO_AI_NODE" ]; then
    echo -e "${BLUE}Updating DEV AI Node @verdikta/common...${NC}"
    cd "$REPO_AI_NODE"
    
    # Clear npm cache and force reinstall to get absolutely latest data
    echo -e "${BLUE}Clearing npm cache for @verdikta/common...${NC}"
    npm cache clean --force 2>/dev/null || true
    
    # Uninstall and reinstall to bypass any cached data
    echo -e "${BLUE}Reinstalling @verdikta/common@latest...${NC}"
    npm uninstall @verdikta/common 2>/dev/null || true
    npm install @verdikta/common@latest
    
    if [ $? -eq 0 ]; then
        DEV_VERSION=$(npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}')
        echo -e "${GREEN}✓ DEV AI Node updated to @verdikta/common@${DEV_VERSION}${NC}"
    else
        echo -e "${RED}✗ Failed to install @verdikta/common in DEV AI Node${NC}"
    fi
    cd "$SCRIPT_DIR"
else
    echo -e "${YELLOW}DEV AI Node directory not found, skipping update${NC}"
fi

# Force reinstall in DEV External Adapter, unless it pins one exact release (as above)
if [ -d "$REPO_EXTERNAL_ADAPTER" ] && DEV_COMMON_PIN=$(node "$UTIL_DIR/common-pin.js" "$REPO_EXTERNAL_ADAPTER"); then
    echo -e "${BLUE}DEV External Adapter pins @verdikta/common@${DEV_COMMON_PIN}; installing exactly that release.${NC}"
    cd "$REPO_EXTERNAL_ADAPTER"
    npm install "@verdikta/common@${DEV_COMMON_PIN}" --save-exact
    cd "$SCRIPT_DIR"
elif [ -d "$REPO_EXTERNAL_ADAPTER" ]; then
    echo -e "${BLUE}Updating DEV External Adapter @verdikta/common...${NC}"
    cd "$REPO_EXTERNAL_ADAPTER"
    npm cache clean --force 2>/dev/null || true
    npm uninstall @verdikta/common 2>/dev/null || true
    npm install @verdikta/common@latest
    
    if [ $? -eq 0 ]; then
        DEV_ADAPTER_VERSION=$(npm list @verdikta/common --depth=0 2>/dev/null | grep @verdikta/common | awk '{print $2}')
        echo -e "${GREEN}✓ DEV External Adapter updated to @verdikta/common@${DEV_ADAPTER_VERSION}${NC}"
    fi
    cd "$SCRIPT_DIR"
fi

echo -e "${GREEN}@verdikta/common force-reinstalled in dev folder with fresh ClassID data.${NC}"

# Show which ClassIDs are now available in DEV
if [ -d "$REPO_AI_NODE" ]; then
    DEV_CLASSIDS=$(cd "$REPO_AI_NODE" && node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().map(c => c.id).join(', '));" 2>/dev/null)
    DEV_CLASS_COUNT=$(cd "$REPO_AI_NODE" && node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().length);" 2>/dev/null)
    echo -e "${BLUE}Available ClassIDs in DEV: ${DEV_CLASSIDS} (${DEV_CLASS_COUNT} total)${NC}"
fi

# Synchronize models.ts in DEV folder from @verdikta/common
echo -e "${BLUE}Synchronizing models.ts in dev folder from @verdikta/common...${NC}"

if [ -f "$REPO_AI_NODE/src/scripts/classid-integration.js" ]; then
    echo -e "${GREEN}Found classid-integration.js in DEV folder${NC}"
    cd "$REPO_AI_NODE"
    
    # Check if classMap is available
    if node -e "const { classMap } = require('@verdikta/common'); console.log('ClassMap available:', typeof classMap?.listClasses === 'function');" 2>&1 | grep -q "true"; then
        echo -e "${GREEN}ClassMap is available, running integration...${NC}"
        echo -e "${BLUE}Auto-selecting ALL available ClassIDs (${DEV_CLASSIDS})...${NC}"
        
        # Run ClassID integration non-interactively (option 2 = integrate all classes, n = skip Ollama pull)
        echo -e "2\nn" | node src/scripts/classid-integration.js
        
        if [ $? -eq 0 ]; then
            echo -e "${GREEN}✓ DEV folder models.ts synchronized with @verdikta/common${NC}"
        else
            echo -e "${YELLOW}⚠ ClassID integration completed with warnings in dev folder${NC}"
        fi
    else
        echo -e "${RED}✗ ClassMap not available in @verdikta/common${NC}"
        echo -e "${YELLOW}Skipping dev folder models.ts sync${NC}"
    fi
    
    cd "$SCRIPT_DIR"
else
    echo -e "${YELLOW}ClassID integration script not found in dev folder${NC}"
fi

# Perform the upgrades
echo -e "${BLUE}Starting upgrade process...${NC}"

# Upgrade AI Node
echo -e "${BLUE}Upgrading AI Node...${NC}"
CODE_COPY_STARTED=1
upgrade_component "$REPO_AI_NODE" "$TARGET_AI_NODE" "AI Node" ".env.local .env logs node_modules *.pid .use-next-dev"

# Force clean build by removing any .next folder (the old build, or one copied
# over from the repository clone); the production build is made further down,
# once dependencies and models.ts are final.
if [ -d "$TARGET_AI_NODE/.next" ]; then
    echo -e "${BLUE}Removing cached build to force recompilation...${NC}"
    rm -rf "$TARGET_AI_NODE/.next"
    echo -e "${GREEN}Build cache cleared.${NC}"
fi

# Update AI Node API keys in .env.local if they were configured
echo -e "${BLUE}Updating AI Node API keys...${NC}"

# apply_env_key KEY VALUE ENV_FILE LABEL — one provider key from installer/.api_keys
# into the AI Node's .env.local:
#   - a value in .api_keys wins, written literally (`/`, `&` and `\` included);
#   - a key removed in this run's key review (API_KEYS_REMOVED) is cleared;
#   - otherwise an empty one leaves .env.local as it is. A key set there only is kept,
#     with a warning that names it and never prints it. The upgrade used to clear it:
#     on the testnet canary that took OPENROUTER_API_KEY, and every claim abstained.
#     .env.local is read as the AI Node reads it (env_file_value); if it cannot be
#     read, it is still left as it is.
# Returns 1 when ENV_FILE could not be written. A function gets no ERR trap, and
# errexit inside one would end the upgrade with no message, so it is called as
# `apply_env_key … || …` (AGENTS.md §8) and checks each step itself.
apply_env_key() {
    local key_name="$1" key_value="$2" env_file="$3" label="$4" current read_rc=0

    if [ -n "$key_value" ]; then
        env_file_set "$key_name" "$key_value" "$env_file" || return 1
        echo -e "${GREEN}✓ ${label} set in AI Node${NC}"
        return 0
    fi
    case " ${API_KEYS_REMOVED:-} " in
        *" ${key_name} "*)
            env_file_set "$key_name" "" "$env_file" || return 1
            echo -e "${YELLOW}✓ ${label} removed from AI Node (removed in the key review)${NC}"
            return 0
            ;;
    esac
    current=$(env_file_value "$key_name" "$env_file") || read_rc=$?
    if [ "$read_rc" -ne 0 ]; then
        echo -e "${YELLOW}⚠ Could not read ${key_name} from $env_file (it is read with python3); left as it is.${NC}"
        return 0
    fi
    [ -n "$current" ] || return 0
    echo -e "${YELLOW}⚠ ${key_name} is set in ai-node/.env.local but not in installer/.api_keys. Kept.${NC}"
    echo -e "${YELLOW}  Add it to $TARGET_DIR/installer/.api_keys, where the upgrade keeps provider keys.${NC}"
    echo -e "${YELLOW}  To remove it instead, delete its line from $env_file.${NC}"
    return 0
}

if [ -f "$TARGET_DIR/installer/.api_keys" ]; then
    source "$TARGET_DIR/installer/.api_keys"

    API_KEYS_NOT_WRITTEN=""
    apply_env_key "OPENAI_API_KEY" "$OPENAI_API_KEY" "$TARGET_AI_NODE/.env.local" "OpenAI API Key" || API_KEYS_NOT_WRITTEN="$API_KEYS_NOT_WRITTEN OPENAI_API_KEY"
    apply_env_key "ANTHROPIC_API_KEY" "$ANTHROPIC_API_KEY" "$TARGET_AI_NODE/.env.local" "Anthropic API Key" || API_KEYS_NOT_WRITTEN="$API_KEYS_NOT_WRITTEN ANTHROPIC_API_KEY"
    apply_env_key "HYPERBOLIC_API_KEY" "$HYPERBOLIC_API_KEY" "$TARGET_AI_NODE/.env.local" "Hyperbolic API Key" || API_KEYS_NOT_WRITTEN="$API_KEYS_NOT_WRITTEN HYPERBOLIC_API_KEY"
    apply_env_key "XAI_API_KEY" "$XAI_API_KEY" "$TARGET_AI_NODE/.env.local" "xAI API Key" || API_KEYS_NOT_WRITTEN="$API_KEYS_NOT_WRITTEN XAI_API_KEY"
    apply_env_key "OPENROUTER_API_KEY" "$OPENROUTER_API_KEY" "$TARGET_AI_NODE/.env.local" "OpenRouter API Key" || API_KEYS_NOT_WRITTEN="$API_KEYS_NOT_WRITTEN OPENROUTER_API_KEY"

    if [ -z "$API_KEYS_NOT_WRITTEN" ]; then
        echo -e "${GREEN}AI Node API keys updated successfully.${NC}"
    else
        # The upgrade carries on (the AI Node keeps the values it had for these keys)
        # and ends on exit 3 with this near the last line.
        API_KEYS_FAILED="could not write${API_KEYS_NOT_WRITTEN} to $TARGET_AI_NODE/.env.local; the AI Node keeps its old values for them. Fix the file's permissions or space, set them there, and restart the AI Node"
        echo -e "${RED}✗ ${API_KEYS_FAILED}${NC}"
    fi

    # Validate the keys and apply native-first routing. Native keys are always
    # preferred; any native key that fails validation is routed via OpenRouter
    # (when available) until a working key is added. GLOBAL_PREF (set earlier if
    # the operator reviewed keys) can override everything to OpenRouter.
    # Not after a key write failed: routing rewrites .env.local too, and the keys it
    # would route on are not the ones the file holds.
    if [ -n "$API_KEYS_NOT_WRITTEN" ]; then
        echo -e "${YELLOW}Skipping key validation and provider routing: .env.local could not be written.${NC}"
    elif [ -f "$UTIL_DIR/validate-api-keys.sh" ]; then
        echo -e "${BLUE}Validating API keys and applying provider routing (native-first)...${NC}"
        bash "$UTIL_DIR/validate-api-keys.sh" \
            --api-keys-file "$TARGET_DIR/installer/.api_keys" \
            --env-file "$TARGET_AI_NODE/.env.local" \
            --global "${GLOBAL_PREF:-keep}" \
            || echo -e "${YELLOW}API key validation step reported an issue; continuing upgrade.${NC}"
    else
        echo -e "${YELLOW}Note: validate-api-keys.sh not found; skipping key validation/routing.${NC}"
    fi
else
    echo -e "${YELLOW}No API keys configuration found. Preserving existing AI Node configuration.${NC}"
fi

# Upgrade External Adapter
echo -e "${BLUE}Upgrading External Adapter...${NC}"
upgrade_component "$REPO_EXTERNAL_ADAPTER" "$TARGET_EXTERNAL_ADAPTER" "External Adapter" ".env .env.local logs node_modules *.pid"
node "$UTIL_DIR/configure-service-auth.cjs" configure "$TARGET_DIR"

# Update External Adapter with current operator address if available
echo -e "${BLUE}Checking for operator address configuration...${NC}"
if [ -f "$TARGET_DIR/installer/.contracts" ]; then
    source "$TARGET_DIR/installer/.contracts"
    # Check for new naming convention first, then fallback to old
    CURRENT_OPERATOR_ADDR=""
    if [ -n "$OPERATOR_ADDR" ]; then
        CURRENT_OPERATOR_ADDR="$OPERATOR_ADDR"
    elif [ -n "$OPERATOR_ADDRESS" ]; then
        CURRENT_OPERATOR_ADDR="$OPERATOR_ADDRESS"
    fi
    
    if [ -n "$CURRENT_OPERATOR_ADDR" ]; then
        echo -e "${BLUE}Updating External Adapter with operator address: $CURRENT_OPERATOR_ADDR${NC}"
        if [ -f "$TARGET_EXTERNAL_ADAPTER/.env" ]; then
            if grep -q "^OPERATOR_ADDR=" "$TARGET_EXTERNAL_ADAPTER/.env"; then
                sed -i.bak "s|^OPERATOR_ADDR=.*|OPERATOR_ADDR=$CURRENT_OPERATOR_ADDR|" "$TARGET_EXTERNAL_ADAPTER/.env"
            else
                echo "OPERATOR_ADDR=$CURRENT_OPERATOR_ADDR" >> "$TARGET_EXTERNAL_ADAPTER/.env"
            fi
            
            # Ensure AI_TIMEOUT is set (updated: 300000ms = 300 seconds for slow model compatibility)
            if grep -q "^AI_TIMEOUT=" "$TARGET_EXTERNAL_ADAPTER/.env"; then
                # Update existing timeout to the new value
                current_timeout=$(grep "^AI_TIMEOUT=" "$TARGET_EXTERNAL_ADAPTER/.env" | cut -d'=' -f2)
                if [ -n "$current_timeout" ] && [ "$current_timeout" -lt 300000 ]; then
                    sed -i.bak "s/^AI_TIMEOUT=.*/AI_TIMEOUT=300000/" "$TARGET_EXTERNAL_ADAPTER/.env"
                    echo -e "${GREEN}AI_TIMEOUT updated from ${current_timeout}ms to 300000ms (5 minutes)${NC}"
                else
                    echo -e "${GREEN}AI_TIMEOUT already configured appropriately: ${current_timeout}ms${NC}"
                fi
            else
                echo "AI_TIMEOUT=300000" >> "$TARGET_EXTERNAL_ADAPTER/.env"
                echo -e "${GREEN}AI_TIMEOUT added to External Adapter (300 seconds)${NC}"
            fi
            
            echo -e "${GREEN}External Adapter updated with operator address.${NC}"
        else
            echo -e "${YELLOW}Warning: External Adapter .env file not found.${NC}"
        fi
    else
        echo -e "${YELLOW}No operator address found in contracts file.${NC}"
    fi
else
    echo -e "${YELLOW}No contracts file found - operator address not available.${NC}"
fi

# Upgrade Chainlink Node configurations
# A preserved file is copied back over the checkout's, so nothing in this list may match a
# file the repository ships. Until 2026-11 it said "*.toml": written in May 2025 for the
# rendered job spec a single-arbiter install kept here (verdikta_job_spec.toml), it also
# matched config_template.toml, added three days later. An install then kept the Chainlink
# config template of its first installation, and its own regenerate-chainlink-config.sh,
# update-rpc-endpoints.sh and the doctor's cfg.chainlink_template read that one (found on the
# class-5555 canaries, 2026-11-23). The old job spec is named instead. The rendered jobs
# (jobs/, since July 2025) are not in the list and never were: they come with the checkout's
# copy, where configure-node.sh writes them. installer/tests/upgrade-chainlink-template.test.sh
# runs this call, and holds every upgrade_component list to what the repository ships.
echo -e "${BLUE}Upgrading Chainlink Node configurations...${NC}"
upgrade_component "$REPO_CHAINLINK_NODE" "$TARGET_CHAINLINK_NODE" "Chainlink Node" "verdikta_job_spec.toml logs .api"

# Upgrade Operator Contracts
echo -e "${BLUE}Upgrading Operator Contracts...${NC}"
upgrade_component "$REPO_OPERATOR" "$TARGET_OPERATOR" "Operator Contracts" "build"

# Also copy arbiter-operator to the root for standalone registration
echo -e "${BLUE}Updating arbiter-operator for standalone registration...${NC}"
if [ -d "$REPO_OPERATOR" ]; then
    # Preserve any .env file and node_modules
    TEMP_DIR=$(mktemp -d)
    if [ -f "$TARGET_DIR/arbiter-operator/.env" ]; then
        cp "$TARGET_DIR/arbiter-operator/.env" "$TEMP_DIR/"
    fi
    if [ -d "$TARGET_DIR/arbiter-operator/node_modules" ]; then
        cp -r "$TARGET_DIR/arbiter-operator/node_modules" "$TEMP_DIR/"
    fi
    
    # Copy the updated arbiter-operator
    rm -rf "$TARGET_DIR/arbiter-operator"
    # Enable dotglob for consistency (ensures any hidden config files are copied)
    shopt -s dotglob
    cp -r "$REPO_OPERATOR" "$TARGET_DIR/arbiter-operator"
    shopt -u dotglob
    
    # Restore preserved files
    if [ -f "$TEMP_DIR/.env" ]; then
        cp "$TEMP_DIR/.env" "$TARGET_DIR/arbiter-operator/"
    fi
    if [ -d "$TEMP_DIR/node_modules" ]; then
        cp -r "$TEMP_DIR/node_modules" "$TARGET_DIR/arbiter-operator/"
    fi
    
    rm -rf "$TEMP_DIR"
    echo -e "${GREEN}Arbiter-operator updated for standalone registration.${NC}"
else
    echo -e "${YELLOW}Warning: arbiter-operator source directory not found at $REPO_OPERATOR${NC}"
fi

# Upgrade the Code Runner. Its files reach every node, so the same-version check below and a
# later `code-review-sandbox.sh enable` have them; a node without the sandbox runs none of it.
# Its state, the maintenance lock with it, sits outside the replaced tree (code-runner-state/).
if [ -d "$REPO_CODE_RUNNER" ]; then
    upgrade_component "$REPO_CODE_RUNNER" "$TARGET_CODE_RUNNER" "Code Runner" ".env logs node_modules *.pid"
fi

# Update management scripts
echo -e "${BLUE}Updating management scripts...${NC}"
mkdir -p "$TARGET_DIR/installer/util"
cp "$UTIL_DIR/configure-service-auth.cjs" "$TARGET_DIR/installer/util/configure-service-auth.cjs"
cp "$UTIL_DIR/check-request-authorization.cjs" "$TARGET_DIR/installer/util/check-request-authorization.cjs"
# Shared prompt library + answers validator (used by the root/util scripts)
if [ -d "$INSTALLER_DIR/lib" ]; then
    mkdir -p "$TARGET_DIR/installer/lib"
    cp "$INSTALLER_DIR/lib/"*.sh "$TARGET_DIR/installer/lib/"
fi
if [ -f "$SCRIPT_DIR/validate-answers.sh" ]; then
    mkdir -p "$TARGET_DIR/installer/bin"
    cp "$SCRIPT_DIR/validate-answers.sh" "$TARGET_DIR/installer/bin/validate-answers.sh"
    chmod +x "$TARGET_DIR/installer/bin/validate-answers.sh"
fi
cp "$UTIL_DIR/start-arbiter.sh" "$TARGET_DIR/start-arbiter.sh"
cp "$UTIL_DIR/stop-arbiter.sh" "$TARGET_DIR/stop-arbiter.sh"
cp "$UTIL_DIR/arbiter-status.sh" "$TARGET_DIR/arbiter-status.sh"

# Diagnostic tools (doctor + remote-doctor) — best-effort copy
[ -f "$UTIL_DIR/arbiter-doctor.sh" ] && {
    cp "$UTIL_DIR/arbiter-doctor.sh" "$TARGET_DIR/arbiter-doctor.sh"
    chmod +x "$TARGET_DIR/arbiter-doctor.sh"
}
[ -f "$UTIL_DIR/remote-doctor.sh" ] && {
    cp "$UTIL_DIR/remote-doctor.sh" "$TARGET_DIR/remote-doctor.sh"
    chmod +x "$TARGET_DIR/remote-doctor.sh"
}

# Refresh remaining operator-facing utility scripts that install.sh deploys
# to the install root. Previously these were copied only on initial install,
# so any bug fix shipped via `git pull && upgrade-arbiter.sh` would not reach
# the actually-executed copy in the install dir. Best-effort: missing source
# files just skip without aborting the upgrade.
for _util in \
    unregister-oracle.sh \
    update-rpc-endpoints.sh \
    update-pinata-key.sh \
    update-justifier-model.sh \
    chainlink-health-watchdog.sh \
    rotate-logs.sh \
    apply-docker-log-rotation.sh \
    apply-chainlink-finality-tolerance.sh \
    regenerate-chainlink-config.sh \
    arbiter-boot-service.sh \
    arbiter-firewall.sh \
    apply-job-timeouts.sh \
    apply-health-jobs.sh \
    job-template.cjs \
    check-request-authorization.cjs \
    common-pin.js \
    code-review-sandbox.sh \
    code-review-check.js \
    host-check.sh \
    class-listing.js \
    class-listing.json \
    justifier-models.py \
    justifier-models.json \
    justifier-check.sh \
    apply-chainlink-loopback.sh; do
    if [ -f "$UTIL_DIR/$_util" ]; then
        cp "$UTIL_DIR/$_util" "$TARGET_DIR/$_util"
        chmod +x "$TARGET_DIR/$_util"
    fi
done
# These live in installer/bin/ rather than installer/util/
for _bin in \
    fund-chainlink-keys.sh \
    recover-chainlink-funds.sh \
    key-management.sh; do
    if [ -f "$SCRIPT_DIR/$_bin" ]; then
        cp "$SCRIPT_DIR/$_bin" "$TARGET_DIR/$_bin"
        chmod +x "$TARGET_DIR/$_bin"
    fi
done

# Copy the standalone unregistration script (lives in util/, so the bin/ loop above skips it)
if [ -f "$UTIL_DIR/unregister-oracle.sh" ]; then
    cp "$UTIL_DIR/unregister-oracle.sh" "$TARGET_DIR/unregister-oracle.sh"
    chmod +x "$TARGET_DIR/unregister-oracle.sh"
    echo -e "${GREEN}Standalone unregistration script updated.${NC}"
fi

# Copy the standalone registration script (if it exists)
if [ -f "$UTIL_DIR/register-oracle.sh" ]; then
    cp "$UTIL_DIR/register-oracle.sh" "$TARGET_DIR/register-oracle.sh"
    chmod +x "$TARGET_DIR/register-oracle.sh"
    echo -e "${GREEN}Standalone registration script updated.${NC}"
else
    echo -e "${YELLOW}Warning: Standalone registration script not found at $UTIL_DIR/register-oracle.sh${NC}"
fi

chmod +x "$TARGET_DIR/start-arbiter.sh" "$TARGET_DIR/stop-arbiter.sh" "$TARGET_DIR/arbiter-status.sh"
echo -e "${GREEN}Management scripts updated.${NC}"

# Contract and environment information: the LIVE files under
# $TARGET_DIR/installer are the truth (registration, RPC edits made after
# install); the clone's copies are the install-time snapshot. Only fill a
# missing one (issue #25).
echo -e "${BLUE}Checking contract and environment information...${NC}"
mkdir -p "$TARGET_DIR/installer"
# shellcheck disable=SC1091
source "$INSTALLER_DIR/lib/install-meta.sh"
copy_if_missing "$INSTALLER_DIR/.contracts" "$TARGET_DIR/installer/.contracts" "Contract information"
copy_if_missing "$INSTALLER_DIR/.env" "$TARGET_DIR/installer/.env" "Environment information"
if [ -f "$TARGET_DIR/installer/.env" ]; then
    chmod 600 "$TARGET_DIR/installer/.env"
fi

# Install node dependencies if needed
echo -e "${BLUE}Installing Node.js dependencies from package.json...${NC}"

# AI Node dependencies
if [ -f "$TARGET_AI_NODE/package.json" ]; then
    echo -e "${BLUE}Installing AI Node dependencies...${NC}"
    cd "$TARGET_AI_NODE" && npm install
    echo -e "${GREEN}AI Node dependencies installed.${NC}"
fi

# External Adapter dependencies
if [ -f "$TARGET_EXTERNAL_ADAPTER/package.json" ]; then
    echo -e "${BLUE}Installing External Adapter dependencies...${NC}"
    cd "$TARGET_EXTERNAL_ADAPTER" && npm install
    echo -e "${GREEN}External Adapter dependencies installed.${NC}"
fi
# From here a failure leaves a node that can be started (cleanup_on_error, M24).
DEPENDENCIES_INSTALLED=1

# Code Runner dependencies, on a node that runs it. A failure here is the sandbox's, never the
# upgrade's: the arbiter does not need it for a text request, and the runner's /health and the
# adapter refuse a claim without it. Read with `|| rc=$?` under the ERR trap (#97).
CODE_REVIEW_SANDBOX_FAILED=""
if [ -f "$TARGET_CODE_RUNNER/.env" ]; then
    echo -e "${BLUE}Installing Code Runner dependencies...${NC}"
    CODE_RUNNER_DEPS_RC=0
    (cd "$TARGET_CODE_RUNNER" && npm ci --omit=dev --no-audit --no-fund) || CODE_RUNNER_DEPS_RC=$?
    if [ "$CODE_RUNNER_DEPS_RC" != "0" ]; then
        echo -e "${YELLOW}Warning: npm ci failed in $TARGET_CODE_RUNNER (exit $CODE_RUNNER_DEPS_RC).${NC}"
        CODE_REVIEW_SANDBOX_FAILED="the code-runner's dependencies did not install (exit $CODE_RUNNER_DEPS_RC); run $TARGET_DIR/code-review-sandbox.sh enable"
    fi
fi

# Update @verdikta/common library to get latest ClassID data for both components
# NOTE: This must happen AFTER npm install to avoid being downgraded by package.json versions
echo -e "${BLUE}Updating @verdikta/common library to latest version for ClassID model pools...${NC}"
if [ -f "$UTIL_DIR/update-verdikta-common.js" ]; then
    # Load environment to get Verdikta Common version preference
    VERDIKTA_VERSION="latest"
    if [ -f "$TARGET_DIR/installer/.env" ]; then
        source "$TARGET_DIR/installer/.env"
        # Check if user has an old beta configuration and offer to update
        if [ "$VERDIKTA_COMMON_VERSION" = "beta" ]; then
            echo -e "${YELLOW}Your installation is configured to use @verdikta/common@beta.${NC}"
            echo -e "${BLUE}The recommended version is now 'latest' for better stability and ClassID support.${NC}"
            echo -e "${BLUE}Note: ClassID model pool integration requires @verdikta/common@latest (v1.3.0+).${NC}"
            if ask_yes_no "Would you like to switch to @verdikta/common@latest?" "y" VA_UPGRADE_SWITCH_COMMON_LATEST; then
                VERDIKTA_VERSION="latest"
                # Update the .env file with the new preference
                sed -i.bak "s/VERDIKTA_COMMON_VERSION=\"beta\"/VERDIKTA_COMMON_VERSION=\"latest\"/" "$TARGET_DIR/installer/.env"
                echo -e "${GREEN}Updated configuration to use @verdikta/common@latest${NC}"
            else
                VERDIKTA_VERSION="beta"
                echo -e "${YELLOW}Keeping @verdikta/common@beta as requested${NC}"
                echo -e "${YELLOW}Warning: ClassID integration may not work with beta versions${NC}"
            fi
        else
            VERDIKTA_VERSION="${VERDIKTA_COMMON_VERSION:-latest}"
        fi
    fi
    
    # Update both AI Node and External Adapter (matching install.sh pattern)
    if node "$UTIL_DIR/update-verdikta-common.js" "$TARGET_AI_NODE" "$TARGET_EXTERNAL_ADAPTER" "$VERDIKTA_VERSION"; then
        echo -e "${GREEN}@verdikta/common library updated successfully in both components.${NC}"
    else
        echo -e "${YELLOW}Warning: Could not update @verdikta/common library. Continuing with existing version.${NC}"
    fi
else
    echo -e "${YELLOW}@verdikta/common update utility not found, skipping library update.${NC}"
fi

# The same-version check: the AI Node, the External Adapter and the Code Runner read one
# @verdikta/common release, pinned and installed. A mismatch is a failed upgrade and the node is
# not started (second review 2026-12-09, item 4a). It used to warn and go on, because code mode
# refuses by itself; but the check now also catches a node_modules that holds another release
# than the pin, and @verdikta/common is what parses every request and quotes every submission:
# two components on two releases judge with a mix nobody released or tested, in text mode too.
#   VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1   an operator's override for an emergency: warn, go on.
COMMON_AGREE_RC=0
node "$UTIL_DIR/common-pin.js" --agree "$TARGET_DIR" || COMMON_AGREE_RC=$?
if [ "$COMMON_AGREE_RC" != "0" ]; then
    if [ "${VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH:-}" = "1" ]; then
        echo -e "${RED}WARNING: the AI Node, the External Adapter and the Code Runner do not run one @verdikta/common release (above).${NC}"
        echo -e "${RED}VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1 is set: the upgrade goes on and the node will be started like this.${NC}"
        echo -e "${YELLOW}Code review stays refused until they agree. Check with: node $TARGET_DIR/installer/util/common-pin.js --agree $TARGET_DIR${NC}"
    else
        echo -e "${RED}The AI Node, the External Adapter and the Code Runner do not run one @verdikta/common release (above):${NC}"
        echo -e "${RED}a package.json pins another release than the others, or node_modules holds another release than the pin.${NC}"
        echo -e "${YELLOW}To fix it in place: run npm install in $TARGET_DIR/ai-node and $TARGET_DIR/external-adapter${NC}"
        echo -e "${YELLOW}(the Code Runner: npm ci --omit=dev in $TARGET_DIR/code-runner), check with:${NC}"
        echo -e "${YELLOW}  node $UTIL_DIR/common-pin.js --agree $TARGET_DIR${NC}"
        echo -e "${YELLOW}and run the upgrade again. In an emergency, VERDIKTA_UPGRADE_ALLOW_COMMON_MISMATCH=1 lets the upgrade go on.${NC}"
        NODE_MUST_STAY_DOWN="its components run different @verdikta/common releases, and a node like that must not answer requests."
        cleanup_on_error
    fi
fi

# Synchronize ClassID model pools with models.ts
echo -e "${BLUE}Synchronizing ClassID model pools with AI Node configuration...${NC}"
if [ -f "$TARGET_AI_NODE/src/scripts/classid-integration.js" ]; then
    cd "$TARGET_AI_NODE"
    
    # Display current ClassID information
    echo -e "${BLUE}Displaying latest ClassID model pool information...${NC}"
    if [ -f "src/scripts/display-classids.js" ]; then
        if node "src/scripts/display-classids.js"; then
            echo -e "${GREEN}ClassID information displayed successfully.${NC}"
        else
            echo -e "${YELLOW}Could not display ClassID information.${NC}"
        fi
    else
        echo -e "${YELLOW}ClassID display utility not found. Skipping detailed information.${NC}"
    fi
    
    echo -e "${BLUE}Checking for new models in ClassID pools...${NC}"
    echo -e "${BLUE}This will check ALL ClassIDs for new models from ANY provider:${NC}"
    echo -e "${BLUE}  • OpenAI models (GPT-4, GPT-5, GPT-6, etc.)${NC}"
    echo -e "${BLUE}  • Anthropic models (Claude-3, Claude-4, Claude-5, etc.)${NC}"
    echo -e "${BLUE}  • Ollama models (Llama, Mistral, Gemma, etc.)${NC}"
    echo -e "${BLUE}  • Any future providers and models${NC}"
    echo ""
    
    if ask_yes_no "Would you like to automatically integrate any new models from all ClassID pools into your AI Node configuration?" "y" VA_UPGRADE_INTEGRATE_MODELS; then
        echo -e "${BLUE}Running ClassID integration to sync models.ts with latest ClassID data...${NC}"
        echo -e "${BLUE}This will add new models from ALL ClassIDs (128, 129, 130, etc.) and ALL providers.${NC}"
        
        # Check if @verdikta/common supports classMap before running integration
        if node -e "const { classMap } = require('@verdikta/common'); console.log('ClassMap available:', typeof classMap?.listClasses === 'function');" 2>/dev/null | grep -q "true"; then
            # Run the ClassID integration script non-interactively (option 2 = all classes, n = skip Ollama pull)
            echo -e "2\nn" | node src/scripts/classid-integration.js
            
            if [ $? -eq 0 ]; then
                echo -e "${GREEN}ClassID model pools synchronized successfully!${NC}"
                echo -e "${GREEN}Your models.ts file has been updated with models from all ClassID pools.${NC}"
                echo -e "${GREEN}This includes OpenAI, Anthropic, Ollama, and any other provider models.${NC}"
                MODELS_UPDATED=true
                
                # VALIDATION: Verify DEV and TARGET have matching ClassID counts
                echo -e "${BLUE}Validating DEV and TARGET synchronization...${NC}"
                
                DEV_CLASS_COUNT=0
                TARGET_CLASS_COUNT=0
                DEV_CLASSIDS=""
                TARGET_CLASSIDS=""
                
                if [ -d "$REPO_AI_NODE" ]; then
                    DEV_CLASS_COUNT=$(cd "$REPO_AI_NODE" && node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().length);" 2>/dev/null || echo "0")
                    DEV_CLASSIDS=$(cd "$REPO_AI_NODE" && node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().map(c => c.id).join(', '));" 2>/dev/null || echo "unknown")
                fi
                
                TARGET_CLASS_COUNT=$(node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().length);" 2>/dev/null || echo "0")
                TARGET_CLASSIDS=$(node -e "const { classMap } = require('@verdikta/common'); console.log(classMap.listClasses().map(c => c.id).join(', '));" 2>/dev/null || echo "unknown")
                
                echo -e "${BLUE}DEV ClassIDs: ${DEV_CLASSIDS} (${DEV_CLASS_COUNT} total)${NC}"
                echo -e "${BLUE}TARGET ClassIDs: ${TARGET_CLASSIDS} (${TARGET_CLASS_COUNT} total)${NC}"
                
                if [ "$DEV_CLASS_COUNT" != "$TARGET_CLASS_COUNT" ] || [ "$DEV_CLASSIDS" != "$TARGET_CLASSIDS" ]; then
                    echo -e "${YELLOW}⚠️  ClassID mismatch detected between DEV and TARGET!${NC}"
                    echo -e "${YELLOW}   DEV: ${DEV_CLASS_COUNT} classes (${DEV_CLASSIDS})${NC}"
                    echo -e "${YELLOW}   TARGET: ${TARGET_CLASS_COUNT} classes (${TARGET_CLASSIDS})${NC}"
                    echo -e "${BLUE}Syncing TARGET models.ts → DEV to ensure consistency...${NC}"
                    
                    # Copy TARGET models.ts to DEV to ensure they match
                    if [ -f "$TARGET_AI_NODE/src/config/models.ts" ] && [ -d "$REPO_AI_NODE/src/config" ]; then
                        cp "$TARGET_AI_NODE/src/config/models.ts" "$REPO_AI_NODE/src/config/models.ts"
                        echo -e "${GREEN}✓ DEV models.ts synchronized from TARGET${NC}"
                        echo -e "${GREEN}✓ Both folders now have matching model configurations${NC}"
                    else
                        echo -e "${RED}✗ Could not sync models.ts files${NC}"
                    fi
                else
                    echo -e "${GREEN}✓ DEV and TARGET ClassIDs match perfectly (${DEV_CLASS_COUNT} classes)${NC}"
                fi
            else
                echo -e "${YELLOW}ClassID integration completed with warnings. Please check the output above.${NC}"
                MODELS_UPDATED=false
            fi
        else
            echo -e "${RED}ClassID integration not available: @verdikta/common version does not support classMap${NC}"
            # The release to install is the one this node pins, never `latest` (review 2026-12-09):
            # the three components must read one release, and `latest` is whatever was published last.
            CLASSID_COMMON_PIN="$(node "$UTIL_DIR/common-pin.js" "$TARGET_AI_NODE" 2>/dev/null || true)"
            if [ -n "$CLASSID_COMMON_PIN" ]; then
                echo -e "${YELLOW}This node pins @verdikta/common $CLASSID_COMMON_PIN; what is installed in the AI Node does not provide classMap.${NC}"
                echo -e "${YELLOW}Reinstall the pinned release: cd $TARGET_AI_NODE && npm install @verdikta/common@$CLASSID_COMMON_PIN --save-exact${NC}"
            else
                echo -e "${YELLOW}The AI Node pins no exact @verdikta/common release in package.json: install the one this release of the node names (see its release notes), with --save-exact.${NC}"
            fi
            MODELS_UPDATED=false
        fi
    else
        echo -e "${BLUE}Skipping automatic ClassID model pool integration.${NC}"
        echo -e "${YELLOW}You can run this manually later with: cd $TARGET_AI_NODE && npm run integrate-classid${NC}"
        MODELS_UPDATED=false
    fi
else
    echo -e "${YELLOW}ClassID integration script not found, skipping model pool synchronization.${NC}"
fi

# Check and update Ollama version before checking models
echo -e "${BLUE}Checking Ollama version before model management...${NC}"
if [ -f "$UTIL_DIR/ollama-manager.sh" ]; then
    source "$UTIL_DIR/ollama-manager.sh"
    check_and_update_ollama "upgrade-arbiter" "false"
    
    # Start Ollama service only if ollama is installed
    if command_exists ollama; then
        start_ollama_service
    fi
else
    echo -e "${YELLOW}Ollama manager utility not found. Proceeding with basic model check.${NC}"
fi

# Check for missing Ollama models (only needed for local downloads)
if [ "$MODELS_UPDATED" = true ]; then
    echo -e "${BLUE}Checking for missing Ollama models that need local download...${NC}"
    echo -e "${BLUE}Note: OpenAI and Anthropic models are accessed via API (no download needed).${NC}"
    echo -e "${BLUE}Only Ollama models need to be downloaded locally for offline use.${NC}"
    echo ""
else
    echo -e "${BLUE}Checking for missing Ollama models...${NC}"
fi

check_ollama_models() {
    # Check if Ollama is available
    if ! command_exists ollama; then
        echo -e "${YELLOW}Ollama not found. Skipping Ollama model check.${NC}"
        echo -e "${BLUE}If you plan to use Ollama models, please install Ollama first.${NC}"
        return 0
    fi
    
    # Get list of currently installed Ollama models
    local installed_models=$(ollama list 2>/dev/null | tail -n +2 | awk '{print $1}' | grep -v '^$' || true)
    
    # Dynamically get Ollama models from ClassID data
    local recommended_models=""
    echo -e "${BLUE}Extracting Ollama models from ClassID pools...${NC}"
    
    # Use Node.js to extract Ollama models from @verdikta/common
    if [ -f "$TARGET_AI_NODE/package.json" ]; then
        cd "$TARGET_AI_NODE"
        recommended_models=$(node -e "
            try {
                const { classMap } = require('@verdikta/common');
                const allClasses = classMap.listClasses();
                const ollamaModels = new Set();
                
                allClasses.forEach(classItem => {
                    const cls = classMap.getClass(classItem.id);
                    if (cls && cls.status === 'ACTIVE' && cls.models) {
                        cls.models.forEach(model => {
                            if (model.provider === 'ollama') {
                                ollamaModels.add(model.model);
                            }
                        });
                    }
                });
                
                console.log(Array.from(ollamaModels).join(' '));
            } catch (error) {
                // Fallback to hardcoded list if @verdikta/common is not available
                console.log('llama3.1:8b llava:7b deepseek-r1:8b qwen3:8b gemma3n:e4b');
            }
        " 2>/dev/null || echo "llama3.1:8b llava:7b deepseek-r1:8b qwen3:8b gemma3n:e4b")
    else
        # Fallback if AI Node not available
        recommended_models="llama3.1:8b llava:7b deepseek-r1:8b qwen3:8b gemma3n:e4b"
    fi
    
    local missing_models=""
    echo -e "${BLUE}Checking for recommended Ollama models from ClassID pools...${NC}"
    echo -e "${BLUE}Models to check: $recommended_models${NC}"
    
    for model in $recommended_models; do
        if ! echo "$installed_models" | grep -q "^${model}"; then
            if [ -z "$missing_models" ]; then
                missing_models="$model"
            else
                missing_models="$missing_models $model"
            fi
        fi
    done
    
    if [ -n "$missing_models" ]; then
        echo -e "${YELLOW}Missing Ollama models found: $missing_models${NC}"
        echo -e "${BLUE}These models are from your ClassID pools and need to be downloaded locally.${NC}"
        echo -e "${BLUE}(OpenAI and Anthropic models from your ClassID pools are already available via API)${NC}"
        echo
        
        if ask_yes_no "Would you like to download the missing Ollama models now? (This may take several minutes)" "n" VA_PULL_OLLAMA_MODELS; then
            for model in $missing_models; do
                echo -e "${BLUE}Downloading $model...${NC}"
                if ollama pull "$model"; then
                    echo -e "${GREEN}✓ Successfully downloaded $model${NC}"
                else
                    echo -e "${RED}✗ Failed to download $model${NC}"
                fi
            done
            echo -e "${GREEN}Ollama model download process completed.${NC}"
        else
            echo -e "${BLUE}Skipping Ollama model downloads.${NC}"
            echo -e "${YELLOW}You can download models manually later using:${NC}"
            for model in $missing_models; do
                echo -e "${YELLOW}  ollama pull $model${NC}"
            done
        fi
    else
        echo -e "${GREEN}All recommended Ollama models are already installed.${NC}"
    fi
}

# Call the Ollama model check function
check_ollama_models

# Build the AI Node for production (`next start`) now, while it is stopped and
# after the last change to its code and dependencies (npm install, the
# @verdikta/common update, the ClassID models.ts sync), so the restart below
# serves it straight away. A failed build does not abort the upgrade:
# start.sh retries it and serves `next dev` until one succeeds.
if [ -x "$TARGET_AI_NODE/build.sh" ]; then
    echo -e "${BLUE}Building AI Node for production (next build; can take several minutes on a small VPS)...${NC}"
    if bash "$TARGET_AI_NODE/build.sh"; then
        echo -e "${GREEN}AI Node production build complete.${NC}"
    else
        echo -e "${YELLOW}Warning: AI Node production build failed (see the output above).${NC}"
        echo -e "${YELLOW}The AI Node will run under 'next dev' until a build succeeds; arbiter-doctor.sh reports${NC}"
        echo -e "${YELLOW}svc.ai_node_mode until then. Every start retries the build; by hand:${NC}"
        echo -e "${YELLOW}  $TARGET_AI_NODE/stop.sh && $TARGET_AI_NODE/build.sh && $TARGET_AI_NODE/start.sh${NC}"
    fi
fi

# Check current arbiter configuration
echo -e "${BLUE}Checking current arbiter configuration...${NC}"
if [ -f "$TARGET_DIR/installer/.contracts" ]; then
    source "$TARGET_DIR/installer/.contracts"
    if [ -n "$ARBITER_COUNT" ]; then
        echo -e "${GREEN}Current configuration: $ARBITER_COUNT arbiter(s)${NC}"
        
        # Show job IDs if they exist
        JOB_COUNT=0
        for ((i=1; i<=10; i++)); do
            eval job_var="JOB_ID_$i"
            if [ -n "${!job_var}" ]; then
                JOB_COUNT=$((JOB_COUNT + 1))
            fi
        done
        
        if [ $JOB_COUNT -gt 0 ]; then
            echo -e "${GREEN}Found $JOB_COUNT existing job(s) in configuration${NC}"
        fi
    else
        echo -e "${YELLOW}No multi-arbiter configuration found (legacy single-arbiter setup)${NC}"
    fi
else
    echo -e "${YELLOW}No contracts configuration file found${NC}"
fi



# Optional job/key reconfiguration (skip if jobs were already regenerated)
if [ "$JOBS_ALREADY_REGENERATED" -eq 1 ]; then
    echo -e "${GREEN}Job specifications were already regenerated from updated template during this upgrade.${NC}"
    echo -e "${BLUE}Skipping optional job reconfiguration.${NC}"
else
    echo -e "${BLUE}Job and Key Configuration Options:${NC}"
    echo "During upgrades, your existing jobs and keys are preserved by default."
    echo "However, you can optionally reconfigure them if needed (e.g., to add more arbiters)."
    echo
    if ask_yes_no "Would you like to reconfigure your Chainlink jobs and keys? (This will recreate all jobs)" "n" VA_UPGRADE_RECONFIGURE_JOBS; then
    echo -e "${BLUE}Starting job and key reconfiguration...${NC}"
    
    # Check if configure-node.sh exists in the source
    if [ -f "$SCRIPT_DIR/configure-node.sh" ]; then
        echo -e "${YELLOW}WARNING: This will recreate all your Chainlink jobs and may create additional keys.${NC}"
        echo -e "${YELLOW}Your existing jobs will remain in the Chainlink node but may become orphaned.${NC}"
        echo -e "${YELLOW}You should manually delete old jobs from the Chainlink UI after reconfiguration.${NC}"
        echo
        
        if ask_yes_no "Are you sure you want to proceed with job reconfiguration?" "y" "" y; then
            # Start Chainlink node temporarily for job reconfiguration
            echo -e "${BLUE}Starting Chainlink node temporarily for job reconfiguration...${NC}"
            echo -e "${YELLOW}Note: The Chainlink node needs to be running for job and key management.${NC}"
            
            # Check if Chainlink node is running
            if ! docker ps | grep -q "chainlink"; then
                echo -e "${BLUE}Starting Chainlink node...${NC}"
                cd "$TARGET_DIR"
                if [ -f "$TARGET_DIR/start-arbiter.sh" ]; then
                    # Start just the Chainlink node (not the full arbiter)
                    if docker ps -a | grep -q "chainlink"; then
                        docker start chainlink
                    else
                        echo -e "${YELLOW}Warning: Chainlink container not found. Starting full arbiter...${NC}"
                        bash "$TARGET_DIR/start-arbiter.sh"
                    fi
                    
                    # Wait for Chainlink node to be ready
                    echo -e "${BLUE}Waiting for Chainlink node to be ready...${NC}"
                    for i in {1..30}; do
                        if curl -s http://localhost:6688/health > /dev/null; then
                            echo -e "${GREEN}Chainlink node is ready!${NC}"
                            break
                        fi
                        if [ $i -eq 30 ]; then
                            echo -e "${RED}Error: Chainlink node failed to start within 60 seconds${NC}"
                            echo -e "${YELLOW}Job reconfiguration cancelled. You can try again later.${NC}"
                            return 1
                        fi
                        sleep 2
                    done
                else
                    echo -e "${RED}Error: start-arbiter.sh not found at $TARGET_DIR${NC}"
                    echo -e "${YELLOW}Job reconfiguration cancelled.${NC}"
                    return 1
                fi
            else
                echo -e "${GREEN}Chainlink node is already running.${NC}"
            fi
            
            # configure-node.sh reads and rewrites $INSTALLER_DIR/.contracts. Work from
            # the LIVE file (the one under the install dir carries the registration
            # state written since install), not the clone's stale snapshot (issue #25).
            if [ -f "$TARGET_DIR/installer/.contracts" ]; then
                cp "$TARGET_DIR/installer/.contracts" "$INSTALLER_DIR/.contracts"
            fi

            # Reconfiguration replaces EVERY job id. In v2 (the beacon-branch keeper) a job id is
            # an arbiter key: replacing the ids of a registered node would exit its keys (the stake
            # locked for the unbonding period, 2 days, and refunded only then), take a second
            # stake for the new ids and start them from fresh scores. So a registered node is
            # refused here, before anything changes; an unregistered one is reconfigured, and
            # registered afterwards only when the answers say so (VA_REGISTER_ORACLE=y).
            #
            # "Registered" is what the dispatcher's keeper holds for this operator
            # contract, not only what installer/.contracts says: on 2026-11-11 (v1
            # keeper) a 1 → 10 count change found the file's job id "Not
            # registered", replaced the jobs and left the one that was registered
            # with its stake and no node behind it. So when an aggregator is
            # recorded but the file says the node is not registered, the exit
            # check runs first with VA_DEREGISTER_ALL_REGISTERED=y (every job id of
            # this operator is exited, and it fails unless none is left selectable).
            RECONF_REREGISTER=0
            RECONF_DEREGISTER=0
            RECONF_AGGREGATOR=""
            RECONF_CLASSES="128"
            if [ -f "$TARGET_DIR/installer/.contracts" ]; then
                RECONF_AGGREGATOR="$(grep -E '^AGGREGATOR_ADDRESS=' "$TARGET_DIR/installer/.contracts" | head -1 | sed -E 's/^[^=]+="?([^"]*)"?$/\1/')"
                RECONF_CLASSES="$(grep -E '^CLASSES_ID=' "$TARGET_DIR/installer/.contracts" | head -1 | sed -E 's/^[^=]+="?([^"]*)"?$/\1/')"
                RECONF_ACTIVE="$(grep -E '^AGGREGATOR_REGISTRATION_ACTIVE=' "$TARGET_DIR/installer/.contracts" | head -1 | sed -E 's/^[^=]+="?([^"]*)"?$/\1/')"
                RECONF_CLASSES="${RECONF_CLASSES:-128}"
                [ -n "$RECONF_AGGREGATOR" ] && RECONF_DEREGISTER=1
                case "${RECONF_ACTIVE:-true}" in
                    false|False|FALSE|0|no|No|NO) ;;
                    *) [ -n "$RECONF_AGGREGATOR" ] && RECONF_REREGISTER=1 ;;
                esac
            fi
            RECONF_ABORT=0
            # RECONF_FAILED/RECONF_SUMMARY: the upgrade finishes (services
            # restarted, existing configuration preserved) but exits 3 with a
            # one-line summary, so an unattended caller can tell "upgrade
            # fine, reconfigure aborted" from "upgrade broke" (#38).
            RECONF_FAILED=0
            RECONF_SUMMARY=""
            RECONF_TOTAL=$(grep -cE '^JOB_ID_[0-9]+=' "$TARGET_DIR/installer/.contracts" 2>/dev/null || echo 0)
            if [ $RECONF_REREGISTER -eq 1 ]; then
                echo -e "${RED}This node is registered with $RECONF_AGGREGATOR. Changing the number of arbiters replaces every job id, and in v2 that would exit the registered keys (stake locked for 2 days), need a second stake and reset their scores. Nothing was changed. To change the count: run unregister-oracle.sh (it requests the exit), complete the exit after the unbonding period, then change the count and register again.${NC}"
                RECONF_ABORT=1
                RECONF_FAILED=1
                RECONF_SUMMARY="the arbiter count was not changed: this node is registered, and replacing its $RECONF_TOTAL job id(s) would exit the registered keys (stake locked for 2 days), need a second stake and reset their scores; unregister and complete the exit first"
                RECONF_REREGISTER=0
            elif [ $RECONF_DEREGISTER -eq 1 ]; then
                echo -e "${BLUE}Checking $RECONF_AGGREGATOR for job ids of this operator that are still registered, and exiting them, before reconfiguring...${NC}"
                if [ -f "$TARGET_DIR/unregister-oracle.sh" ]; then
                    cd "$TARGET_DIR"
                    # The script runs under `set -e` with an ERR trap: a failing
                    # dispatcher call must reach the check below, not kill the
                    # upgrade mid-reconfigure (#38 — it did, with the node's
                    # services left stopped). `set +e` around the call is not
                    # enough: the ERR trap fires on any failing plain command even
                    # with errexit off (#97), so the exit code is read with
                    # `|| dereg_rc=$?` — a command on the left of `||` never
                    # triggers the trap. Same for configure-node.sh and
                    # register-oracle.sh below.
                    dereg_rc=0
                    if unattended_mode; then
                        VA_DEREGISTER_ALL_REGISTERED=y VA_DEREGISTER_ORACLE=y VA_AGGREGATOR_ADDRESS="$RECONF_AGGREGATOR" run_echo_capture bash unregister-oracle.sh --unattended || dereg_rc=$?
                    else
                        VA_DEREGISTER_ALL_REGISTERED=y run_echo_capture bash unregister-oracle.sh <<< "$(printf 'y\n%s\ny' "$RECONF_AGGREGATOR")" || dereg_rc=$?
                    fi
                    dereg_out="$CAPTURED_OUT"
                    RECONF_DEREGISTERED=$(printf '%s\n' "$dereg_out" | grep -c "Exit requested" || true)
                    if [ "$dereg_rc" -ne 0 ]; then
                        echo -e "${RED}The exit check failed. Reconfiguring now could leave a registered key with no node behind it — job reconfiguration cancelled.${NC}"
                        RECONF_ABORT=1
                        RECONF_FAILED=1
                        RECONF_SUMMARY="requested the exit of $RECONF_DEREGISTERED job id(s) before the dispatcher call failed; the job specs are unchanged — fix the cause and run the same count change again (exits already requested are skipped)"
                        if printf '%s\n' "$dereg_out" | grep -q "still registered and not exiting"; then
                            RECONF_SUMMARY="requested the exit of $RECONF_DEREGISTERED job id(s), but the dispatcher still holds selectable job ids for this operator (named in the output above); replacing the jobs now could leave them with no node behind them, so the job specs are unchanged — run the same count change again"
                        fi
                    fi
                else
                    echo -e "${RED}unregister-oracle.sh not found at $TARGET_DIR — cannot check the dispatcher for registered job ids; job reconfiguration cancelled.${NC}"
                    RECONF_ABORT=1
                fi
            fi

            # Run the multi-arbiter configuration
            if [ $RECONF_ABORT -eq 0 ]; then
                cd "$SCRIPT_DIR"
                RECONF_RC=0
                bash "$SCRIPT_DIR/configure-node.sh" || RECONF_RC=$?
                if [ $RECONF_RC -ne 0 ]; then
                    RECONF_FAILED=1
                    RECONF_SUMMARY="creating the new jobs and keys failed (configure-node.sh exit $RECONF_RC); the node keeps its previous job specs — fix the cause and run the same count change again"
                fi
            else
                RECONF_RC=1
            fi
            
            if [ $RECONF_RC -eq 0 ]; then
                echo -e "${GREEN}Job and key reconfiguration completed successfully!${NC}"
                
                # Update the target installation with the new contracts file
                if [ -f "$INSTALLER_DIR/.contracts" ]; then
                    cp "$INSTALLER_DIR/.contracts" "$TARGET_DIR/installer/.contracts"
                    echo -e "${GREEN}Updated contracts configuration copied to target installation${NC}"
                fi
                
                # Stop the Chainlink node again since it was started temporarily for reconfiguration
                echo -e "${BLUE}Stopping Chainlink node after job reconfiguration...${NC}"
                cd "$TARGET_DIR"
                if [ -f "$TARGET_DIR/stop-arbiter.sh" ]; then
                    bash "$TARGET_DIR/stop-arbiter.sh"
                    echo -e "${GREEN}Chainlink node stopped. Upgrade will continue.${NC}"
                else
                    echo -e "${YELLOW}Warning: stop-arbiter.sh not found. You may need to manually stop services.${NC}"
                fi
                
                # Authorize the newly configured keys
                echo -e "\n${BLUE}Authorizing reconfigured keys on operator contract...${NC}"
                if [ -f "$INSTALLER_DIR/.contracts" ]; then
                    source "$INSTALLER_DIR/.contracts"
                    
                    # Build the list of all key addresses
                    ALL_KEYS=""
                    for i in $(seq 1 $KEY_COUNT); do
                        KEY_VAR="KEY_${i}_ADDRESS"
                        KEY_ADDR="${!KEY_VAR}"
                        if [ -n "$KEY_ADDR" ]; then
                            if [ -z "$ALL_KEYS" ]; then
                                ALL_KEYS="$KEY_ADDR"
                            else
                                ALL_KEYS="$ALL_KEYS,$KEY_ADDR"
                            fi
                        fi
                    done
                    
                    if [ -n "$ALL_KEYS" ] && [ -n "$OPERATOR_ADDR" ]; then
                        echo -e "${BLUE}Authorizing keys: $ALL_KEYS${NC}"
                        echo -e "${BLUE}On operator contract: $OPERATOR_ADDR${NC}"
                        
                        # Check if setAuthorizedSenders script exists
                        OPERATOR_SCRIPT_DIR="$REPO_ROOT/arbiter-operator"
                        if [ -f "$OPERATOR_SCRIPT_DIR/scripts/setAuthorizedSenders.js" ]; then
                            cd "$OPERATOR_SCRIPT_DIR"
                            if env NODES="$ALL_KEYS" OPERATOR="$OPERATOR_ADDR" npx hardhat run scripts/setAuthorizedSenders.js --network $DEPLOYMENT_NETWORK; then
                                echo -e "${GREEN}✓ All keys successfully authorized on operator contract${NC}"
                            else
                                echo -e "${YELLOW}⚠ Failed to authorize keys automatically after reconfiguration${NC}"
                            fi
                        fi
                    fi
                fi

                # Register the new job ids when the answers ask for it (VA_REGISTER_ORACLE=y, with
                # VA_AGGREGATOR_ADDRESS); a registered node never gets here (refused above).
                RECONF_DO_REGISTER=$RECONF_REREGISTER
                if unattended_mode && [ -n "${VA_REGISTER_ORACLE:-}" ]; then
                    case "$(printf '%s' "$VA_REGISTER_ORACLE" | tr '[:upper:]' '[:lower:]')" in
                        y|yes|true|1) RECONF_DO_REGISTER=1; [ -n "${VA_AGGREGATOR_ADDRESS:-}" ] && RECONF_AGGREGATOR="$VA_AGGREGATOR_ADDRESS" ;;
                        *) RECONF_DO_REGISTER=0 ;;
                    esac
                fi
                if [ $RECONF_DO_REGISTER -eq 1 ] && [ -n "$RECONF_AGGREGATOR" ]; then
                    # The classes the registration below actually uses: VA_CLASS_IDS when the
                    # answers set it, else the recorded ones (#55 — the banner used to name the
                    # recorded classes even when the answers changed them).
                    echo -e "${BLUE}Registering the new job ids with $RECONF_AGGREGATOR (classes [${VA_CLASS_IDS:-$RECONF_CLASSES}])...${NC}"
                    if [ -f "$TARGET_DIR/register-oracle.sh" ]; then
                        cd "$TARGET_DIR"
                        reg_rc=0
                        if unattended_mode; then
                            VA_REGISTER_ORACLE=y VA_AGGREGATOR_ADDRESS="$RECONF_AGGREGATOR" \
                            VA_REGISTER_CONTINUE_IF_ALREADY=y VA_CLASS_IDS="${VA_CLASS_IDS:-$RECONF_CLASSES}" \
                            bash register-oracle.sh --unattended || reg_rc=$?
                        else
                            echo -e "y\n$RECONF_AGGREGATOR\ny\n$RECONF_CLASSES\ny" | \
                                VA_REGISTER_ORACLE=y VA_AGGREGATOR_ADDRESS="$RECONF_AGGREGATOR" \
                                VA_REGISTER_CONTINUE_IF_ALREADY=y VA_CLASS_IDS="$RECONF_CLASSES" \
                                bash register-oracle.sh || reg_rc=$?
                        fi
                        if [ "$reg_rc" -eq 0 ]; then
                            echo -e "${GREEN}✓ New job ids registered with the dispatcher${NC}"
                        else
                            echo -e "${RED}⚠ Registration of the new job ids failed — run $TARGET_DIR/register-oracle.sh (it registers only the missing ones).${NC}"
                            RECONF_FAILED=1
                            RECONF_SUMMARY="the new jobs and keys were created but registering them with the dispatcher failed (register-oracle.sh exit $reg_rc); register the missing job ids (register-oracle.sh registers only those)"
                        fi
                    else
                        echo -e "${YELLOW}register-oracle.sh not found at $TARGET_DIR — register the new job ids by hand.${NC}"
                    fi
                fi
            else
                echo -e "${RED}Job and key reconfiguration failed!${NC}"
                echo -e "${YELLOW}Your existing configuration has been preserved.${NC}"
                
                # Stop the Chainlink node after failed reconfiguration
                echo -e "${BLUE}Stopping Chainlink node after failed job reconfiguration...${NC}"
                cd "$TARGET_DIR"
                if [ -f "$TARGET_DIR/stop-arbiter.sh" ]; then
                    bash "$TARGET_DIR/stop-arbiter.sh"
                    echo -e "${GREEN}Chainlink node stopped.${NC}"
                else
                    echo -e "${YELLOW}Warning: stop-arbiter.sh not found. You may need to manually stop services.${NC}"
                fi
            fi
        else
            echo -e "${BLUE}Job reconfiguration cancelled. Existing configuration preserved.${NC}"
        fi
    else
        echo -e "${RED}Error: configure-node.sh not found. Job reconfiguration not available.${NC}"
    fi
else
    echo -e "${BLUE}Keeping existing job and key configuration.${NC}"
fi
fi

# Job timeouts, before the restart (design §11). A code-review job's bridge call runs up
# to 840 s, and Chainlink 2.23.0's [JobPipeline] MaxRunDuration default of 10 m ends the
# run at 600 s. The node reads config.toml when it starts, so the key goes in here, and the
# jobs are measured and replaced after the restart below. One question for both steps;
# unattended default yes: it only raises ceilings, and the canaries are upgraded
# unattended (AGENTS.md §6).
# It runs before the template regeneration and the finality step below, so the limits
# hold whichever way each of them is answered. Regeneration applies what the template
# sets and keeps what it does not; the template sets the same MaxRunDuration = "15m" line
# this writes, so a yes keeps 15 m (and brings it even where this was declined), and a no
# or a failed apply leaves the file as this step left it. The finality step adds two other
# keys. Both take their backup, and restart a Chainlink that runs, after the key is in, so
# neither a rollback nor a restart lands on a file without it. The other way round, the
# finality step could restart a running Chainlink (regeneration declined) before the key
# was written, and start-arbiter.sh does not restart a Chainlink that runs.
# ERR-trap rule: `--config-check` exits 1 on every node that still needs this, so exit
# codes are read with `|| rc=$?`, never behind `set +e` (#97).
JOB_TIMEOUTS_FAILED=""
JOB_TIMEOUTS_ANSWER=""

# The Chainlink credential files of a node installed before 2026-12-09 are 0644: secrets.toml (the
# keystore and database passwords) and .api (the node's login), readable by every local user.
# container_private_file made them private on fresh installs only (setup-chainlink.sh); an upgraded
# node kept them as they were (second review 2026-12-09, item 3). Same call here, on the directory
# the lines below use: 0600 with one ACL entry for the container's uid, or 0644 as before where
# that cannot be done, and then the summary at the end says so in plain words. A running Chainlink
# is not restarted for this: it reads the files again at its next start, through the entry.
# `|| rc=$?`: the ERR trap is armed, and a fallback is not a failed upgrade.
CREDENTIAL_FILES_NOTE=""
if [ -n "${NETWORK_TYPE:-}" ] && [ -d "$HOME/.chainlink-${NETWORK_TYPE}" ]; then
    CREDENTIAL_FILES_RC=0
    CREDENTIAL_FILES_NOTE="$(PRIVATE_FILES_TOOL="$TARGET_DIR/installer/lib/private-files.sh" apply_container_private_files "$HOME/.chainlink-${NETWORK_TYPE}")" || CREDENTIAL_FILES_RC=$?
    if [ "$CREDENTIAL_FILES_RC" = "0" ]; then
        CREDENTIAL_FILES_NOTE=""
        echo -e "${GREEN}Chainlink credential files (secrets.toml, .api): private to you and the Chainlink container.${NC}"
    else
        echo -e "${YELLOW}${CREDENTIAL_FILES_NOTE}${NC}"
    fi
fi

# This node's API credentials, not whichever network's the tool would find first.
export VERDIKTA_CHAINLINK_API_FILE="${VERDIKTA_CHAINLINK_API_FILE:-$HOME/.chainlink-${NETWORK_TYPE}/.api}"
if [ -f "$UTIL_DIR/apply-job-timeouts.sh" ]; then
    JOB_CONFIG_PATH="$HOME/.chainlink-${NETWORK_TYPE}/config.toml"
    JOB_CONFIG_CHECK_RC=0
    bash "$UTIL_DIR/apply-job-timeouts.sh" --config-check "$JOB_CONFIG_PATH" || JOB_CONFIG_CHECK_RC=$?
    if [ "$JOB_CONFIG_CHECK_RC" = "1" ]; then
        echo -e "${BLUE}Code review (stake attestation) needs longer job limits: the job's bridge call and${NC}"
        echo -e "${BLUE}task at 840 s, the node's run limit at 15 m. Existing jobs are replaced in place with${NC}"
        echo -e "${BLUE}the same job ids (no on-chain action, no stake moves). Text-mode requests keep their${NC}"
        echo -e "${BLUE}own limits and just get the longer ceiling.${NC}"
        if ask_yes_no "Apply the longer job limits?" "y" VA_UPGRADE_JOB_TIMEOUTS y; then
            JOB_TIMEOUTS_ANSWER=y
            JOB_CONFIG_RC=0
            bash "$UTIL_DIR/apply-job-timeouts.sh" --config "$JOB_CONFIG_PATH" || JOB_CONFIG_RC=$?
            if [ "$JOB_CONFIG_RC" != "0" ]; then
                echo -e "${YELLOW}Warning: could not set MaxRunDuration in $JOB_CONFIG_PATH (exit $JOB_CONFIG_RC).${NC}"
                JOB_TIMEOUTS_FAILED="MaxRunDuration was not set in $JOB_CONFIG_PATH (exit $JOB_CONFIG_RC); run $TARGET_DIR/apply-job-timeouts.sh --config $JOB_CONFIG_PATH and restart the arbiter"
            fi
        else
            JOB_TIMEOUTS_ANSWER=n
        fi
    fi
fi

# Chainlink config from the template. Every setting checked in to
# chainlink-node/config_template.toml is meant to reach every node, so this is
# applied by default (VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG, default y,
# unattended too). It used to default to no, which is how nodes installed before
# July 2026 kept a config without the finality fix and sat at 0 live RPC nodes
# (2026-11-09). regenerate-chainlink-config.sh keeps the node's own values: its
# RPC endpoints (installer/.env's lists when the RPCs were changed above), ChainID,
# gas caps, and any setting the template does not mention. Chainlink's own
# `node validate` checks the new file before it is written, a backup is kept, and
# Chainlink is stopped here, so it starts on it when the arbiter is restarted
# below. A Verdikta agent shows the owner the same list first by running
# `regenerate-chainlink-config.sh --check --target-dir <install>` from the
# checkout it upgrades from, and answers with the owner's decision.
# Same ERR-trap rule as the blocks below: `--check` exits 1 whenever there is
# something to apply, so exit codes are read with `|| rc=$?`, never `set +e` (#97).
check_chainlink_config() {
    local regen="$UTIL_DIR/regenerate-chainlink-config.sh" check_rc=0 apply_rc=0
    local flags=(--target-dir "$TARGET_DIR")
    [ "${RPCS_CHANGED:-false}" = "true" ] && flags+=(--rpcs-from-env)
    if [ ! -f "$regen" ]; then
        echo -e "${YELLOW}regenerate-chainlink-config.sh not found; the Chainlink configuration is left as it is.${NC}"
        return 0
    fi
    echo -e "${BLUE}Checking the Chainlink configuration against the template...${NC}"
    bash "$regen" --check "${flags[@]}" || check_rc=$?
    case "$check_rc" in
        0) return 0 ;;
        1) ;;
        *)
            echo -e "${YELLOW}Could not compare the Chainlink configuration with the template (see above); it is left as it is.${NC}"
            echo -e "${YELLOW}Check later with: $TARGET_DIR/regenerate-chainlink-config.sh --check${NC}"
            return 0 ;;
    esac
    if ask_yes_no "Apply these template changes to the Chainlink configuration? (it is validated first and a backup is kept)" "y" VA_UPGRADE_REGENERATE_CHAINLINK_CONFIG; then
        bash "$regen" --apply "${flags[@]}" || apply_rc=$?
        if [ "$apply_rc" != "0" ]; then
            echo -e "${YELLOW}The Chainlink configuration keeps its previous settings (exit $apply_rc). Retry with: $TARGET_DIR/regenerate-chainlink-config.sh --apply${NC}"
        fi
    else
        echo -e "${BLUE}Keeping the existing Chainlink configuration. Apply later with: $TARGET_DIR/regenerate-chainlink-config.sh --apply${NC}"
    fi
    return 0
}

# Call the config check function. Its exit code is read: see check_job_spec_template's call.
CHAINLINK_CONFIG_RC=0
check_chainlink_config || CHAINLINK_CONFIG_RC=$?
if [ "$CHAINLINK_CONFIG_RC" -ne 0 ]; then
    echo -e "${YELLOW}Warning: the Chainlink configuration check stopped (exit $CHAINLINK_CONFIG_RC). The existing configuration stays.${NC}"
fi

# Finality tolerance (July 2026 incident, P0-A): the template has set
# NoNewFinalizedHeadsThreshold='0s' and EnforceRepeatableRead=false since
# cde657a. Without them a node drops to 0 live RPC nodes whenever Base's
# finalized tag stalls (2026-11-09: a single-arbiter host stayed CRITICAL after
# upgrading to e6afc6e, its config never regenerated). check_chainlink_config
# above applies them with the rest of the template; when that was declined or
# could not run, this adds just those two settings to the existing config.toml.
# Default yes, unattended too (VA_UPGRADE_CHAINLINK_FINALITY): Chainlink is
# normally stopped here, so they apply when the arbiter is restarted below; a
# running Chainlink is restarted by the script, which puts the old file back if
# it does not come up.
# Same ERR-trap rule as the blocks below: `--check` exits 1 on every config that
# still needs it, so exit codes are read with `|| rc=$?`, never `set +e` (#97).
if [ -f "$UTIL_DIR/apply-chainlink-finality-tolerance.sh" ]; then
    CL_FINALITY_CHECK_RC=0
    bash "$UTIL_DIR/apply-chainlink-finality-tolerance.sh" --check || CL_FINALITY_CHECK_RC=$?
    if [ "$CL_FINALITY_CHECK_RC" = "1" ]; then
        echo -e "${YELLOW}Without these settings a stalled Base finalized tag marks every RPC out of sync:${NC}"
        echo -e "${YELLOW}0 live RPC nodes, and commit/reveal transactions cannot be sent.${NC}"
        if ask_yes_no "Add NoNewFinalizedHeadsThreshold='0s' and EnforceRepeatableRead=false to the Chainlink config? (a backup copy is kept)" "y" VA_UPGRADE_CHAINLINK_FINALITY; then
            CL_FINALITY_RC=0
            bash "$UTIL_DIR/apply-chainlink-finality-tolerance.sh" --apply || CL_FINALITY_RC=$?
            if [ "$CL_FINALITY_RC" != "0" ]; then
                echo -e "${YELLOW}The Chainlink config keeps its previous settings (exit $CL_FINALITY_RC). Retry with: $TARGET_DIR/apply-chainlink-finality-tolerance.sh --apply${NC}"
            fi
        else
            echo -e "${BLUE}Skipped. Apply later with: $TARGET_DIR/apply-chainlink-finality-tolerance.sh --apply${NC}"
        fi
    elif [ "$CL_FINALITY_CHECK_RC" != "0" ]; then
        echo -e "${YELLOW}Could not check the Chainlink finality settings (see above). Check later with: $TARGET_DIR/apply-chainlink-finality-tolerance.sh --check${NC}"
    fi
fi

# P2-A (July 2026 incident): docker log options are fixed at container
# creation, so containers created by older installers keep an unbounded
# json-file log (1.8 GB observed). Offer to recreate the chainlink container
# with bounded logging; the utility preserves image, volume, and network.
if [ -f "$UTIL_DIR/apply-docker-log-rotation.sh" ]; then
    if ! bash "$UTIL_DIR/apply-docker-log-rotation.sh" --check; then
        echo -e "${YELLOW}The chainlink container's Docker log is unbounded — a disk-fill risk that${NC}"
        echo -e "${YELLOW}also makes 'docker logs'-based diagnostics very slow.${NC}"
        if ask_yes_no "Recreate the chainlink container with bounded log rotation (100MB x 5)?" "y" VA_UPGRADE_DOCKER_LOG_ROTATION; then
            bash "$UTIL_DIR/apply-docker-log-rotation.sh" --apply || \
                echo -e "${YELLOW}Log-rotation apply failed; run $UTIL_DIR/apply-docker-log-rotation.sh manually.${NC}"
        else
            echo -e "${BLUE}Skipped. Apply later with: $TARGET_DIR/apply-docker-log-rotation.sh${NC}"
        fi
    fi
fi

# P1-B (July 2026 incident): make sure the operator has the health watchdog
# available; offer to install its cron entry if not already present.
if [ -f "$TARGET_DIR/chainlink-health-watchdog.sh" ]; then
    if ! crontab -l 2>/dev/null | grep -q "verdikta-chainlink-watchdog"; then
        echo
        echo -e "${BLUE}The Chainlink health watchdog alerts within minutes when the node's RPC pool${NC}"
        echo -e "${BLUE}hits 0 live nodes (the silent failure behind the July 2026 commit-stage outage).${NC}"
        if ask_yes_no "Install the watchdog cron entry (runs every 2 minutes)?" "y" VA_INSTALL_CRON; then
            bash "$TARGET_DIR/chainlink-health-watchdog.sh" --install-cron 2 || \
                echo -e "${YELLOW}Warning: could not install watchdog cron entry${NC}"
        fi
    fi
    if ! crontab -l 2>/dev/null | grep -q "verdikta-rotate-logs"; then
        if ask_yes_no "Install the daily application log-rotation cron entry?" "y" VA_INSTALL_LOG_ROTATION_CRON; then
            bash "$TARGET_DIR/rotate-logs.sh" --install-cron || \
                echo -e "${YELLOW}Warning: could not install log-rotation cron entry${NC}"
        fi
    fi

    # Offer status-page reporting if not yet configured. Events are signed
    # locally with the operator owner key (EIP-191 personal message — no
    # transaction, no gas) and verified against owner() on-chain, so there is
    # no secret to obtain — just the webhook URL.
    if ! grep -q '^WATCHDOG_ALERT_WEBHOOK=' "$TARGET_DIR/installer/.env" 2>/dev/null; then
        echo
        echo -e "${BLUE}The watchdog can also report this arbiter's health to the Verdikta arbiter"
        echo -e "status page (https://arbiters.verdikta.org/analytics): live alerts plus"
        echo -e "heartbeat monitoring that flags the node if its machine goes dark."
        echo -e "Reports are signed with your operator owner key — free (no gas).${NC}"
        if ask_yes_no "Report this arbiter's health to the arbiter status page?" "y" VA_STATUS_PAGE_REPORTING; then
            DEFAULT_WEBHOOK="https://arbiters.verdikta.org/api/alerts"
            prompt_value "Alerts webhook URL [$DEFAULT_WEBHOOK]: " WATCHDOG_WEBHOOK_INPUT VA_STATUS_PAGE_WEBHOOK
            WATCHDOG_WEBHOOK_INPUT="${WATCHDOG_WEBHOOK_INPUT:-$DEFAULT_WEBHOOK}"
            printf 'WATCHDOG_ALERT_WEBHOOK="%s"\n' "$WATCHDOG_WEBHOOK_INPUT" >> "$TARGET_DIR/installer/.env"
            echo -e "${GREEN}Status page reporting configured — the node appears on the Arbiter"
            echo -e "Alerts card within ~2 minutes of the next watchdog cron run.${NC}"
        else
            echo -e "${BLUE}Skipped. Enable later by setting WATCHDOG_ALERT_WEBHOOK in $TARGET_DIR/installer/.env${NC}"
        fi
    fi
fi

# Start at boot (2026-10-18 Contabo reboot wave): existing installs have
# containers with restart policy "no" and no systemd unit, so a provider reboot
# leaves the node down until an operator runs start-arbiter.sh. Offer to fix
# both in place; runs after the log-rotation step above, which may recreate the
# chainlink container. Needs sudo for the unit (passwordless when unattended).
# `status --quiet` exits 1 on every install that still needs the fix, and the
# script's ERR trap fires on any failing plain command even under `set +e`
# (the trap does not need errexit), so the status is read with `|| rc=$?`:
# a command on the left of `||` never triggers the trap. The first canary
# upgrade died here with "Upgrade failed!" (#97).
if [ -x "$TARGET_DIR/arbiter-boot-service.sh" ]; then
    BOOT_STATUS_RC=0
    bash "$TARGET_DIR/arbiter-boot-service.sh" status --quiet || BOOT_STATUS_RC=$?
    if [ "$BOOT_STATUS_RC" = "1" ]; then
        echo
        echo -e "${BLUE}This node does not come back on its own after a host reboot (the 2026-10-18${NC}"
        echo -e "${BLUE}provider reboots left arbiters down for hours). The fix: --restart unless-stopped${NC}"
        echo -e "${BLUE}on the chainlink and cl-postgres containers plus a systemd unit (verdikta-arbiter.service)${NC}"
        echo -e "${BLUE}that runs start-arbiter.sh at boot. stop-arbiter.sh keeps working as before.${NC}"
        if ask_yes_no "Make the arbiter start automatically at boot (needs sudo)?" "y" VA_INSTALL_BOOT_SERVICE; then
            BOOT_SERVICE_RC=0
            bash "$TARGET_DIR/arbiter-boot-service.sh" enable || BOOT_SERVICE_RC=$?
            case "$BOOT_SERVICE_RC" in
                0) ;;
                2) echo -e "${YELLOW}No systemd on this host: the containers will restart on their own, but you need${NC}"
                   echo -e "${YELLOW}your init system to run $TARGET_DIR/start-arbiter.sh at boot.${NC}" ;;
                *) echo -e "${YELLOW}Warning: could not enable start-at-boot (exit $BOOT_SERVICE_RC). Run later, as root:${NC}"
                   echo -e "${YELLOW}  $TARGET_DIR/arbiter-boot-service.sh enable${NC}" ;;
            esac
        else
            echo -e "${BLUE}Skipped. Enable later with: $TARGET_DIR/arbiter-boot-service.sh enable${NC}"
        fi
    fi
fi

# Close the database / UI / AI ports on the public interface (2026-10-21 port
# review): the Chainlink Postgres (5432), the Chainlink UI/API (6688), the AI Node
# (3000) and the External Adapter (8080) were reachable from the internet on the
# hosts it checked. arbiter-firewall.sh
# drops them on the default-route interface only, so the arbiter's own traffic
# (container -> host, adapter -> AI Node) is unaffected, and marks the AI Node to
# bind 127.0.0.1. This changes how the node is reachable (the Chainlink UI then
# needs an SSH tunnel), so it is the operator's call: interactive default yes,
# UNATTENDED default NO unless VA_UPGRADE_HARDEN_PORTS=y, so an unattended upgrade
# never changes a running node's networking behind anyone's back.
# Same ERR-trap rule as the start-at-boot block above: `status --quiet` exits 1 on
# every install that still needs the fix, so exit codes are read with `|| rc=$?`
# and never behind `set +e` (#97).
if [ -x "$TARGET_DIR/arbiter-firewall.sh" ]; then
    FIREWALL_STATUS_RC=0
    bash "$TARGET_DIR/arbiter-firewall.sh" status --quiet || FIREWALL_STATUS_RC=$?
    case "$FIREWALL_STATUS_RC" in
        0|2) ;;   # already closed (2: closed now, but no systemd to persist it; the operator was told)
        4)
            echo
            echo -e "${YELLOW}iptables is not installed on this host, so the installer cannot close ports 5432,${NC}"
            echo -e "${YELLOW}6688, 3000 and 8080 for you. Close them with your provider's firewall (allow SSH only).${NC}"
            ;;
        *)
            echo
            echo -e "${BLUE}Port exposure: this node's Chainlink database (5432), Chainlink UI/API (6688),${NC}"
            echo -e "${BLUE}AI Node (3000) and External Adapter (8080) are reachable from the internet. The${NC}"
            echo -e "${BLUE}A 2026-10-21 port review found all four reachable from the internet on the hosts it${NC}"
            echo -e "${BLUE}checked, the database under constant password guessing. What this change does:${NC}"
            echo -e "${BLUE}  - adds iptables rules (IPv4 and IPv6) that drop those four ports on the public${NC}"
            echo -e "${BLUE}    network interface only, kept across reboots by a systemd unit;${NC}"
            echo -e "${BLUE}  - does NOT affect the arbiter itself: Chainlink -> database, Chainlink -> adapter${NC}"
            echo -e "${BLUE}    and adapter -> AI Node never use the public interface; SSH stays open;${NC}"
            echo -e "${BLUE}  - the AI Node listens on 127.0.0.1 only from its next start;${NC}"
            echo -e "${BLUE}  - the Chainlink UI is then reachable only through an SSH tunnel:${NC}"
            echo -e "${BLUE}      ssh -L 6688:127.0.0.1:6688 <user>@<this-host>   then open http://localhost:6688${NC}"
            echo -e "${BLUE}  - undo any time: $TARGET_DIR/arbiter-firewall.sh disable${NC}"
            echo -e "${BLUE}Unattended runs skip this unless VA_UPGRADE_HARDEN_PORTS=y.${NC}"
            if ask_yes_no "Close these ports to the internet (needs sudo)?" "y" VA_UPGRADE_HARDEN_PORTS "n"; then
                FIREWALL_RC=0
                bash "$TARGET_DIR/arbiter-firewall.sh" enable || FIREWALL_RC=$?
                case "$FIREWALL_RC" in
                    0) PORTS_HARDENED=1 ;;
                    2) PORTS_HARDENED=1
                       echo -e "${YELLOW}No systemd on this host: the rules are active now, but a reboot removes them.${NC}"
                       echo -e "${YELLOW}Run $TARGET_DIR/arbiter-firewall.sh enable from your init system at boot.${NC}" ;;
                    3) echo -e "${YELLOW}Warning: could not close the ports (needs root or passwordless sudo). Run later, as root:${NC}"
                       echo -e "${YELLOW}  $TARGET_DIR/arbiter-firewall.sh enable${NC}" ;;
                    *) echo -e "${YELLOW}Warning: could not close the ports (exit $FIREWALL_RC). After fixing the cause, run:${NC}"
                       echo -e "${YELLOW}  $TARGET_DIR/arbiter-firewall.sh enable${NC}" ;;
                esac
                if [ "${PORTS_HARDENED:-0}" = "1" ]; then
                    echo -e "${GREEN}Ports 5432, 6688, 3000 and 8080 are closed on the public interface.${NC}"
                    echo -e "${BLUE}Turn it off again with: $TARGET_DIR/arbiter-firewall.sh disable${NC}"
                fi
            else
                echo -e "${BLUE}Skipped. Close the ports later with: $TARGET_DIR/arbiter-firewall.sh enable${NC}"
            fi
            ;;
    esac
fi

# Optional: Fund or top-off Chainlink keys
echo
echo -e "${BLUE}============================================================${NC}"
echo -e "${BLUE}  Optional: Chainlink Key Funding${NC}"
echo -e "${BLUE}============================================================${NC}"
echo
echo -e "${BLUE}After an upgrade, you may want to check or top off your Chainlink key balances.${NC}"
echo -e "${BLUE}Your keys need native ETH to pay for gas fees during oracle operations.${NC}"
echo

# Load environment variables to determine network type
if [ -f "$TARGET_DIR/installer/.env" ]; then
    source "$TARGET_DIR/installer/.env"
fi

# Determine recommended amount based on network
if [ "$NETWORK_TYPE" = "testnet" ]; then
    RECOMMENDED_AMOUNT="0.005"
    CURRENCY_NAME="Base Sepolia ETH"
    FUNDING_INFO="This is free testnet currency from faucets."
else
    RECOMMENDED_AMOUNT="0.002"
    CURRENCY_NAME="Base ETH"
    FUNDING_INFO="This will use real ETH from your wallet."
fi

echo -e "${BLUE}Recommended funding per key: $RECOMMENDED_AMOUNT $CURRENCY_NAME${NC}"
echo -e "${YELLOW}Note: $FUNDING_INFO${NC}"
echo

if ask_yes_no "Would you like to fund or top off your Chainlink keys now?" "n" VA_FUND_KEYS; then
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
    
    while true; do
        if unattended_mode && [ -n "${VA_FUND_AMOUNT:-}" ]; then UNATTENDED_FUNDING_CHOICE=2; else UNATTENDED_FUNDING_CHOICE=1; fi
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
        
        if ask_yes_no "Proceed with automatic funding?" "n" "" y; then
            echo -e "${BLUE}Starting automatic funding process...${NC}"
            echo
            
            # Check if funding script exists in source or target
            FUNDING_SCRIPT=""
            if [ -f "$SCRIPT_DIR/fund-chainlink-keys.sh" ]; then
                FUNDING_SCRIPT="$SCRIPT_DIR/fund-chainlink-keys.sh"
            elif [ -f "$TARGET_DIR/fund-chainlink-keys.sh" ]; then
                FUNDING_SCRIPT="$TARGET_DIR/fund-chainlink-keys.sh"
            fi
            
            if [ -n "$FUNDING_SCRIPT" ]; then
                # Run the funding script
                if bash "$FUNDING_SCRIPT" --amount "$FUNDING_AMOUNT" --force; then
                    echo
                    echo -e "${GREEN}✓ Automatic funding completed successfully!${NC}"
                    echo -e "${GREEN}✓ Your Chainlink keys have been funded/topped off and are ready for operation.${NC}"
                    KEYS_FUNDED=true
                else
                    echo
                    echo -e "${YELLOW}⚠ Automatic funding encountered issues.${NC}"
                    echo -e "${BLUE}You can retry funding later using:${NC}"
                    echo -e "${GREEN}  $TARGET_DIR/fund-chainlink-keys.sh${NC}"
                    KEYS_FUNDED=false
                fi
            else
                echo -e "${RED}Error: Funding script not found.${NC}"
                echo -e "${YELLOW}Please run funding manually after upgrade.${NC}"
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
    echo -e "${BLUE}Skipping key funding.${NC}"
    KEYS_FUNDED=false
fi

if [ "$KEYS_FUNDED" = "false" ]; then
    echo
    echo -e "${YELLOW}💡 Reminder: Check your key balances regularly${NC}"
    echo -e "${BLUE}You can fund your keys anytime using:${NC}"
    echo -e "${GREEN}  $TARGET_DIR/fund-chainlink-keys.sh${NC}"
    echo
    echo -e "${BLUE}Or check key addresses in:${NC}"
    echo -e "${GREEN}  $TARGET_DIR/installer/.contracts${NC}"
    echo
fi

echo -e "${GREEN}Upgrade completed successfully!${NC}"

# Clear the upgrade in progress flag
UPGRADE_IN_PROGRESS=0

# Track whether we (re)started services so the post-upgrade health check
# only runs against a live arbiter — otherwise it would FAIL on every
# service check just because the user hasn't restarted yet.
SERVICES_STARTED_FOR_DOCTOR=0

# Ask if user wants to restart the arbiter
if [ $ARBITER_WAS_RUNNING -eq 1 ]; then
    if ask_yes_no "Do you want to restart the arbiter now?" "y" VA_RESTART_SERVICES; then
        echo -e "${BLUE}Restarting arbiter...${NC}"
        "$TARGET_DIR/start-arbiter.sh"
        
        # Verify restart. start-arbiter.sh already waits (bounded) for the AI
        # Node's /api/health, so a FAIL here means it really did not come up —
        # not that Next.js is still warming (issue #23).
        echo -e "${BLUE}Verifying services...${NC}"
        sleep 5
        RESTART_SUCCESS=1
        
        if [ $NODE_RUNNING -eq 1 ] && ! curl -fsS --max-time 3 http://localhost:3000/api/health 2>/dev/null | grep -q '"status" *: *"ok"'; then
            echo -e "${RED}Warning: AI Node is not answering /api/health after the restart.${NC}"
            echo -e "${YELLOW}Check the logs at $TARGET_DIR/ai-node/logs/ai-node_*.log, then $TARGET_DIR/arbiter-doctor.sh${NC}"
            RESTART_SUCCESS=0
        fi
        
        if [ $ADAPTER_RUNNING -eq 1 ] && ! check_port 8080; then
            echo -e "${RED}Warning: External Adapter failed to restart.${NC}"
            RESTART_SUCCESS=0
        fi
        
        if [ $CHAINLINK_RUNNING -eq 1 ] && ! check_port 6688; then
            echo -e "${RED}Warning: Chainlink Node failed to restart.${NC}"
            RESTART_SUCCESS=0
        fi
        
        if [ $RESTART_SUCCESS -eq 1 ]; then
            echo -e "${GREEN}Arbiter restarted successfully.${NC}"
        else
            echo -e "${YELLOW}Some arbiter components did not restart properly.${NC}"
            echo -e "${YELLOW}The AI Node may still be starting up and could take a few minutes to fully initialize.${NC}"
            echo -e "${YELLOW}Run the status script after a few minutes to verify: $TARGET_DIR/arbiter-status.sh${NC}"
        fi
        SERVICES_STARTED_FOR_DOCTOR=1
    else
        echo -e "${YELLOW}Please restart the arbiter manually when ready:${NC}"
        echo -e "${YELLOW}  - $TARGET_DIR/start-arbiter.sh${NC}"
    fi
else
    # Arbiter was not running before upgrade - ask if user wants to start it now
    if ask_yes_no "The arbiter was not running before the upgrade. Would you like to start it now?" "y" VA_START_SERVICES; then
        echo -e "${BLUE}Starting arbiter...${NC}"
        "$TARGET_DIR/start-arbiter.sh"
        
        # Verify startup
        echo -e "${BLUE}Waiting for services to fully start...${NC}"
        sleep 20  # Give services time to start
        
        # Check if services started successfully
        STARTUP_SUCCESS=1
        
        if ! check_port 3000; then
            echo -e "${RED}Warning: AI Node failed to start.${NC}"
            echo -e "${YELLOW}AI Node may still be starting up. Please check status again after a few minutes.${NC}"
            STARTUP_SUCCESS=0
        fi
        
        if ! check_port 8080; then
            echo -e "${RED}Warning: External Adapter failed to start.${NC}"
            STARTUP_SUCCESS=0
        fi
        
        if ! check_port 6688; then
            echo -e "${RED}Warning: Chainlink Node failed to start.${NC}"
            STARTUP_SUCCESS=0
        fi
        
        if [ $STARTUP_SUCCESS -eq 1 ]; then
            echo -e "${GREEN}Arbiter started successfully.${NC}"
        else
            echo -e "${YELLOW}Some arbiter components did not start properly.${NC}"
            echo -e "${YELLOW}The AI Node may still be starting up and could take a few minutes to fully initialize.${NC}"
            echo -e "${YELLOW}Run the status script after a few minutes to verify: $TARGET_DIR/arbiter-status.sh${NC}"
        fi
        SERVICES_STARTED_FOR_DOCTOR=1
    else
        echo -e "${BLUE}You can start the arbiter later using: $TARGET_DIR/start-arbiter.sh${NC}"
    fi
fi

# Verify that Chainlink still reaches the adapter now that the ports are closed. It
# calls the adapter on the host's own address (local delivery on a docker bridge,
# never the public interface), which is why the 8080 drop does not touch it. This
# looks the bridge URL up in Chainlink's database and probes it from inside the
# chainlink container; it can only run now that the arbiter is back up. A failure is
# a loud warning with the undo command, not an abort: the upgrade itself is done.
# Same ERR-trap rule: `|| rc=$?`, never `set +e` (#97).
if [ "${PORTS_HARDENED:-0}" = "1" ] && [ "$SERVICES_STARTED_FOR_DOCTOR" = "1" ] && [ -x "$TARGET_DIR/arbiter-firewall.sh" ]; then
    echo
    echo -e "${BLUE}Checking that Chainlink still reaches the External Adapter with the ports closed...${NC}"
    BRIDGE_CHECK_RC=0
    bash "$TARGET_DIR/arbiter-firewall.sh" check-bridge --probe || BRIDGE_CHECK_RC=$?
    if [ "$BRIDGE_CHECK_RC" = "1" ]; then
        echo -e "${RED}WARNING: Chainlink could not reach the adapter. Evaluations will fail until this is fixed.${NC}"
        echo -e "${RED}Undo the port closing right away with: $TARGET_DIR/arbiter-firewall.sh disable${NC}"
    elif [ "$BRIDGE_CHECK_RC" = "2" ]; then
        echo -e "${YELLOW}Could not check the bridge (see above). Confirm one evaluation end to end, or run:${NC}"
        echo -e "${YELLOW}  $TARGET_DIR/arbiter-firewall.sh check-bridge --probe${NC}"
    fi
fi

# Optional second layer: publish the Chainlink UI/API on 127.0.0.1 only. Older
# installs publish the chainlink container on every interface (`-p 6688:6688`);
# Docker fixes that at container creation, so it takes a recreate (Chainlink is
# down for about a minute; the database container is never touched). The firewall
# above already drops the traffic on the public interface, so this is defense in
# depth, kept as its own question: it restarts Chainlink on a live node, so the
# interactive default is no and, like the firewall, the UNATTENDED default is no
# unless VA_UPGRADE_BIND_CHAINLINK_LOCAL=y. It runs AFTER the arbiter has been
# restarted: the upgrade stops Chainlink first, and the recreate only works on a
# running container (that is what lets it start the replacement, see it answer,
# and roll back to the old container if it does not). Same ERR-trap rule: read
# exit codes with `|| rc=$?`, never behind `set +e` (#97).
if [ -x "$TARGET_DIR/apply-chainlink-loopback.sh" ]; then
    CL_LOOPBACK_CHECK_RC=0
    bash "$TARGET_DIR/apply-chainlink-loopback.sh" --check || CL_LOOPBACK_CHECK_RC=$?
    if [ "$CL_LOOPBACK_CHECK_RC" = "1" ]; then
        echo
        if [ "$SERVICES_STARTED_FOR_DOCTOR" != "1" ]; then
            echo -e "${BLUE}The Chainlink UI/API is published on every interface. Once the arbiter is running, you can${NC}"
            echo -e "${BLUE}publish it on 127.0.0.1 only with: $TARGET_DIR/apply-chainlink-loopback.sh --apply${NC}"
        else
            echo -e "${BLUE}The Chainlink UI/API is published on every interface of this host. The container${NC}"
            echo -e "${BLUE}can be recreated to publish it on 127.0.0.1 only (same image, volume, restart policy,${NC}"
            echo -e "${BLUE}log options and network; the old container is restored if the new one does not${NC}"
            echo -e "${BLUE}start). Chainlink restarts, about a minute of downtime. Unattended runs skip this${NC}"
            echo -e "${BLUE}unless VA_UPGRADE_BIND_CHAINLINK_LOCAL=y.${NC}"
            if ask_yes_no "Recreate the chainlink container with port 6688 on 127.0.0.1 only?" "n" VA_UPGRADE_BIND_CHAINLINK_LOCAL "n"; then
                CL_LOOPBACK_RC=0
                bash "$TARGET_DIR/apply-chainlink-loopback.sh" --apply || CL_LOOPBACK_RC=$?
                if [ "$CL_LOOPBACK_RC" != "0" ]; then
                    echo -e "${YELLOW}Warning: the chainlink container was not changed (exit $CL_LOOPBACK_RC). Retry later with:${NC}"
                    echo -e "${YELLOW}  $TARGET_DIR/apply-chainlink-loopback.sh --apply${NC}"
                fi
            else
                echo -e "${BLUE}Skipped. Do it later with: $TARGET_DIR/apply-chainlink-loopback.sh --apply${NC}"
            fi
        fi
    fi
fi

# Job template, after the restart. A running job keeps the tasks it was created with, so each
# live job is measured against this release's template here, on every upgrade, and a stale one
# is replaced under its own job id (job-template.cjs: PUT /v2/jobs/:id, the old spec saved and
# put back if the node does not show the new one). This is not asked: the adapter answers only
# a job that sends its service credential, so a node whose jobs stay as they were answers
# nothing. Which job is right depends on the operator contract (v1: the template; legacy: the
# same tasks asking the ReputationKeeper), read before the stop and passed on in
# VERDIKTA_OPERATOR_MODE_JSON. It runs before the timeouts step, which then finds this
# release's limits already there, and at the top level of the script: a function has no ERR
# trap. ERR-trap rule: `check` exits 1 on every node that still needs this, so exit codes are
# read with `|| rc=$?`, never behind `set +e` (#97). A failure ends the upgrade with exit 3
# and a last line saying so.
if [ -f "$TARGET_DIR/job-template.cjs" ]; then
    if [ "$SERVICES_STARTED_FOR_DOCTOR" != "1" ]; then
        echo -e "${YELLOW}IMPORTANT: the arbiter was not started by this upgrade, so its live jobs were not measured against${NC}"
        echo -e "${YELLOW}this release's job template. A job from an earlier release sends no credential the adapter accepts${NC}"
        echo -e "${YELLOW}and answers nothing. Once the arbiter is running: node $TARGET_DIR/job-template.cjs check${NC}"
        echo -e "${YELLOW}and, if it names a stale job: node $TARGET_DIR/job-template.cjs apply (same job ids, nothing on chain).${NC}"
    else
        JOB_TEMPLATE_CHECK_RC=0
        REQUEST_AUTH_RPC_URLS="$RPC_HTTP_URLS" node "$TARGET_DIR/job-template.cjs" check --install-dir "$TARGET_DIR" --wait "${VERDIKTA_JOB_CHECK_WAIT:-180}" || JOB_TEMPLATE_CHECK_RC=$?
        case "$JOB_TEMPLATE_CHECK_RC" in
            0) ;;
            1)
                JOB_TEMPLATE_APPLY_RC=0
                REQUEST_AUTH_RPC_URLS="$RPC_HTTP_URLS" node "$TARGET_DIR/job-template.cjs" apply --install-dir "$TARGET_DIR" || JOB_TEMPLATE_APPLY_RC=$?
                case "$JOB_TEMPLATE_APPLY_RC" in
                    0)
                        JOB_TEMPLATE_RECHECK_RC=0
                        REQUEST_AUTH_RPC_URLS="$RPC_HTTP_URLS" node "$TARGET_DIR/job-template.cjs" check --install-dir "$TARGET_DIR" || JOB_TEMPLATE_RECHECK_RC=$?
                        if [ "$JOB_TEMPLATE_RECHECK_RC" != "0" ]; then
                            JOB_TEMPLATE_FAILED="the jobs were replaced but the node still does not show this release's (exit $JOB_TEMPLATE_RECHECK_RC); run: node $TARGET_DIR/job-template.cjs check"
                        fi
                        ;;
                    3)
                        JOB_TEMPLATE_FAILED="a job was removed and could not be restored (job-template.cjs exit 3): its old spec is named above; POST it to the node, or that job id goes unanswered"
                        ;;
                    *)
                        JOB_TEMPLATE_FAILED="the jobs were not all replaced (job-template.cjs exit $JOB_TEMPLATE_APPLY_RC); a job that was not sends no credential the adapter accepts, so it answers nothing. Run: node $TARGET_DIR/job-template.cjs apply"
                        ;;
                esac
                ;;
            *)
                JOB_TEMPLATE_FAILED="the live jobs could not be measured against this release's template (job-template.cjs exit $JOB_TEMPLATE_CHECK_RC); a stale job answers nothing. Run: node $TARGET_DIR/job-template.cjs check, then apply"
                ;;
        esac
    fi
fi

# Job timeouts, after the restart (design §11). A running job keeps the maxTaskDuration and
# the bridge timeout it was created with, so each live job is measured here, on every
# upgrade: one declined now is asked about again next time, which a template diff could not
# do (the copy above has already replaced the installed template). Stale jobs are replaced
# under the same ids. It runs after the loopback recreate above, which restarts Chainlink,
# and at the top level of the script: a function has no ERR trap. ERR-trap rule: `--check`
# exits 1 on every node that still needs this, so exit codes are read with `|| rc=$?`, never
# behind `set +e` (#97). A failure ends the upgrade with exit 3 and a last line saying so, as
# a failed reconfigure does: not measuring is a failure too, or a 300 s job would ride past
# the canary, whose requests finish well inside it.
if [ -x "$TARGET_DIR/apply-job-timeouts.sh" ]; then
    if [ "$SERVICES_STARTED_FOR_DOCTOR" != "1" ]; then
        echo -e "${BLUE}Job limits: once the arbiter is running, measure them with $TARGET_DIR/apply-job-timeouts.sh --check${NC}"
        echo -e "${BLUE}and replace any stale job with $TARGET_DIR/apply-job-timeouts.sh --apply${NC}"
    else
        JOB_CHECK_RC=0
        bash "$TARGET_DIR/apply-job-timeouts.sh" --check --wait "${VERDIKTA_JOB_CHECK_WAIT:-180}" || JOB_CHECK_RC=$?
        case "$JOB_CHECK_RC" in
            0) ;;
            1)
                if [ -z "$JOB_TIMEOUTS_ANSWER" ]; then
                    if ask_yes_no "Replace the stale jobs with the longer limits, keeping their job ids?" "y" VA_UPGRADE_JOB_TIMEOUTS y; then
                        JOB_TIMEOUTS_ANSWER=y
                    else
                        JOB_TIMEOUTS_ANSWER=n
                    fi
                fi
                if [ "$JOB_TIMEOUTS_ANSWER" = "y" ]; then
                    JOB_APPLY_RC=0
                    bash "$TARGET_DIR/apply-job-timeouts.sh" --apply || JOB_APPLY_RC=$?
                    case "$JOB_APPLY_RC" in
                        0)
                            JOB_RECHECK_RC=0
                            bash "$TARGET_DIR/apply-job-timeouts.sh" --check || JOB_RECHECK_RC=$?
                            if [ "$JOB_RECHECK_RC" != "0" ]; then
                                JOB_TIMEOUTS_FAILED="${JOB_TIMEOUTS_FAILED:-the node still measures below the longer limits (exit $JOB_RECHECK_RC); run $TARGET_DIR/apply-job-timeouts.sh --check}"
                            fi
                            ;;
                        3)
                            JOB_TIMEOUTS_FAILED="a job was removed and could not be restored (apply-job-timeouts.sh exit 3): its old spec is named above; POST it to the node, or that job id goes unanswered"
                            ;;
                        *)
                            JOB_TIMEOUTS_FAILED="the jobs were not all replaced (apply-job-timeouts.sh exit $JOB_APPLY_RC); the rest keep their old limits. Run $TARGET_DIR/apply-job-timeouts.sh --apply"
                            ;;
                    esac
                else
                    echo -e "${BLUE}Skipped: the node keeps its old job limits, which a code-review request does not fit. The next${NC}"
                    echo -e "${BLUE}upgrade asks again; do it any time with: $TARGET_DIR/apply-job-timeouts.sh --apply${NC}"
                fi
                ;;
            *)
                JOB_TIMEOUTS_FAILED="${JOB_TIMEOUTS_FAILED:-the job limits could not be measured (apply-job-timeouts.sh exit $JOB_CHECK_RC); run $TARGET_DIR/apply-job-timeouts.sh --check once the node answers}"
                ;;
        esac
    fi
fi

# Health jobs, after the restart (v2 keeper; verdikta-dispatcher TODO item 16): one Chainlink cron job
# per registered arbiter job answers the keeper's health calls. A health job has no on-chain identity,
# so creating or replacing one moves nothing on chain, and it is done without a question: without it
# the job cannot answer and is frozen. Nothing is registered (health-chains/registrations.json) on a
# node that has not registered since v2, and the tool then has nothing to do. Exit codes read with
# `|| rc=$?` (#97); a failure ends the upgrade with exit 3 and a last line saying so.
HEALTH_JOBS_FAILED=""
if [ -x "$TARGET_DIR/apply-health-jobs.sh" ]; then
    if [ "$SERVICES_STARTED_FOR_DOCTOR" != "1" ]; then
        echo -e "${BLUE}Health jobs: once the arbiter is running, create or update them with $TARGET_DIR/apply-health-jobs.sh --apply${NC}"
    else
        HEALTH_APPLY_RC=0
        bash "$TARGET_DIR/apply-health-jobs.sh" --apply --wait "${VERDIKTA_JOB_CHECK_WAIT:-180}" || HEALTH_APPLY_RC=$?
        if [ "$HEALTH_APPLY_RC" != "0" ]; then
            HEALTH_JOBS_FAILED="the health jobs were not all created or updated (apply-health-jobs.sh exit $HEALTH_APPLY_RC); a registered job without one cannot answer health calls and is frozen. Run $TARGET_DIR/apply-health-jobs.sh --apply"
        fi
    fi
fi

# The code-review sandbox, after the restart: gVisor, a Docker daemon of its own, a fixed-size disk,
# warm images and the conformance self-test (design §16). It takes minutes and the network, and none
# of it stops the arbiter, so a node is back up first. It never restarts the arbiter's Docker. It is
# the operator's call: interactive default no, and an unattended upgrade installs nothing unless
# VA_UPGRADE_CODE_REVIEW_SANDBOX=y. On a node that has it (status 2: a new runner, gVisor or common
# release has no pass yet, and the runner refuses claims until it does) the refresh needs no question.
# A failure leaves the arbiter as it is, says what to run and ends the upgrade with exit 3, as a job
# limit that did not land does. ERR-trap rule:
# `status --quiet` exits non-zero on every node that has not opted in, so exit codes are read with
# `|| rc=$?`, never behind `set +e` (#97).
if [ -x "$TARGET_DIR/code-review-sandbox.sh" ]; then
    CODE_REVIEW_STATUS_RC=0
    bash "$TARGET_DIR/code-review-sandbox.sh" status --quiet || CODE_REVIEW_STATUS_RC=$?
    CODE_REVIEW_WANTED=0
    case "$CODE_REVIEW_STATUS_RC" in
        0|4) ;;
        2) echo -e "${BLUE}Refreshing the code-review sandbox (no conformance pass for this release yet)...${NC}"
           CODE_REVIEW_WANTED=1 ;;
        *)
            echo
            echo -e "${BLUE}Code-review sandbox (optional; needed only to judge stake claims): gVisor, a separate${NC}"
            echo -e "${BLUE}Docker daemon on a fixed-size ${VA_CODE_REVIEW_DISK_GB:-40} GB disk image, the code runner, and a conformance${NC}"
            echo -e "${BLUE}self-test. It takes about +2 vCPU and +4 GB of RAM while judging. It needs sudo, does not${NC}"
            echo -e "${BLUE}restart Docker and does not touch Chainlink or Postgres. Remove it with:${NC}"
            echo -e "${BLUE}  $TARGET_DIR/code-review-sandbox.sh disable --purge${NC}"
            echo -e "${BLUE}Unattended runs skip this unless VA_UPGRADE_CODE_REVIEW_SANDBOX=y.${NC}"
            if ask_yes_no "Install the code-review sandbox?" "n" VA_UPGRADE_CODE_REVIEW_SANDBOX "n"; then
                CODE_REVIEW_WANTED=1
            else
                echo -e "${BLUE}Skipped. Install it later with: $TARGET_DIR/code-review-sandbox.sh enable${NC}"
            fi
            ;;
    esac
    if [ "$CODE_REVIEW_WANTED" = "1" ]; then
        CODE_REVIEW_ENABLE_RC=0
        bash "$TARGET_DIR/code-review-sandbox.sh" enable || CODE_REVIEW_ENABLE_RC=$?
        if [ "$CODE_REVIEW_ENABLE_RC" != "0" ]; then
            echo -e "${YELLOW}Warning: the code-review sandbox did not finish (exit $CODE_REVIEW_ENABLE_RC). The arbiter is not affected.${NC}"
            CODE_REVIEW_SANDBOX_FAILED="the code-review sandbox did not finish (exit $CODE_REVIEW_ENABLE_RC); after fixing the cause run $TARGET_DIR/code-review-sandbox.sh enable"
        else
            CODE_REVIEW_SANDBOX_FAILED=""
        fi
    fi
fi

# Post-upgrade health check. Best-effort, advisory only.
# Skipped if services weren't (re)started — otherwise every service check
# would FAIL purely because nothing is listening.
# It runs while this upgrade still holds the code runner's maintenance lock and
# inherits CODE_REVIEW_LOCK_PARENT (exported above): svc.code_runner shows this
# run's own lock as INFO, and any other lock as FAIL (#126).
if [ -x "$TARGET_DIR/arbiter-doctor.sh" ]; then
    if [ "$SERVICES_STARTED_FOR_DOCTOR" = "1" ]; then
        # Brief additional settling time; start-arbiter.sh has already waited
        # for the AI Node's /api/health.
        echo ""
        echo -e "${BLUE}Letting services settle for 10s before health check...${NC}"
        sleep 10
        echo -e "${BLUE}Running post-upgrade health check ($TARGET_DIR/arbiter-doctor.sh --quiet)...${NC}"
        if "$TARGET_DIR/arbiter-doctor.sh" --quiet; then
            echo -e "${GREEN}Post-upgrade health check: HEALTHY${NC}"
        else
            cc=$?
            case "$cc" in
                1) echo -e "${YELLOW}Post-upgrade health check: WARNINGS (exit 1). Review output above.${NC}" ;;
                2) echo -e "${RED}Post-upgrade health check: FAILURES (exit 2). Run: $TARGET_DIR/arbiter-doctor.sh --fix${NC}" ;;
                3) echo -e "${RED}Post-upgrade health check: CRITICAL (exit 3). Run: $TARGET_DIR/arbiter-doctor.sh --fix${NC}" ;;
                *) echo -e "${YELLOW}Post-upgrade health check returned exit $cc${NC}" ;;
            esac
        fi
    else
        echo ""
        echo -e "${BLUE}Skipping post-upgrade health check (services were not (re)started).${NC}"
        echo -e "${BLUE}After you start the arbiter, run: $TARGET_DIR/arbiter-doctor.sh${NC}"
    fi
fi

# Show final configuration summary
echo -e "${BLUE}Final Configuration Summary:${NC}"
if [ -f "$TARGET_DIR/installer/.contracts" ]; then
    source "$TARGET_DIR/installer/.contracts"
    if [ -n "$ARBITER_COUNT" ]; then
        echo -e "${GREEN}✓ Multi-Arbiter Configuration: $ARBITER_COUNT arbiter(s)${NC}"
        
        # Count the jobs the FILE records. JOB_ID_n shell variables from sourcing
        # the previous .contracts earlier in this run outlive a reconfigure to a
        # smaller count: the summary said "10 job(s)" after configuring 3 (#43).
        CONFIGURED_JOBS=$(grep -cE '^JOB_ID_[0-9]+=' "$TARGET_DIR/installer/.contracts" 2>/dev/null || true)
        CONFIGURED_JOBS=${CONFIGURED_JOBS:-0}
        
        if [ $CONFIGURED_JOBS -gt 0 ]; then
            echo -e "${GREEN}✓ Chainlink Jobs: $CONFIGURED_JOBS job(s) configured${NC}"
        fi
        
        # Show key information if available
        if [ -n "$KEY_COUNT" ]; then
            echo -e "${GREEN}✓ Ethereum Keys: $KEY_COUNT key(s) configured${NC}"
        fi
    else
        echo -e "${YELLOW}⚠ Legacy single-arbiter configuration detected${NC}"
        echo -e "${YELLOW}  Consider reconfiguring for multi-arbiter support${NC}"
    fi
else
    echo -e "${RED}⚠ No configuration file found${NC}"
fi

# Stamp the upgraded release version. The External Adapter reads this file
# (GET /version and the justification uploads) so deployed arbiters can be
# identified remotely. Format: "<git describe> <ISO timestamp>".
REPO_GIT_VERSION="$(cd "$REPO_ROOT" && git describe --tags --always 2>/dev/null || echo "unknown")"
echo "$REPO_GIT_VERSION $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$TARGET_DIR/VERSION"
echo -e "${GREEN}Release version stamped: $(cat "$TARGET_DIR/VERSION")${NC}"

# Success!
echo -e "${GREEN}"
echo "===================================================="
echo "  Verdikta Arbiter Node Upgrade Complete!"
echo "===================================================="
echo -e "${NC}"
echo "Access your services at:"
echo "  - AI Node:          http://localhost:3000"
echo "  - External Adapter: http://localhost:8080"
echo "  - Chainlink Node:   http://localhost:6688"
if [ "${PORTS_HARDENED:-0}" = "1" ]; then
    echo "    (ports 5432/6688/3000/8080 are closed to the internet; from your machine: ssh -L 6688:127.0.0.1:6688 <user>@<this-host>)"
fi
echo
echo "If you encounter any issues, you can restore from backup at:"
echo "  - $BACKUP_DIR"
echo
echo "For troubleshooting, consult the documentation in the installer/docs directory."
echo
echo "Thank you for using Verdikta Arbiter Node!"

# Credential files that could not be made private (lib/private-files.sh): the upgrade is done,
# and the operator must not learn it from one line that scrolled past.
if [ -n "${CREDENTIAL_FILES_NOTE:-}" ]; then
    echo
    echo -e "${YELLOW}${CREDENTIAL_FILES_NOTE}${NC}"
    echo -e "${YELLOW}The doctor repeats this (sec.credential_files): $TARGET_DIR/arbiter-doctor.sh${NC}"
fi

# Job timeouts that were asked for and did not land, and a job regeneration that
# stopped part way (and the sandbox, and provider keys .env.local did not take): the
# upgrade itself is done, so exit 3, as below, with the reason near the last line.
JOB_FOLLOWUP_FAILED=0
if [ -n "${JOB_REGEN_FAILED:-}" ]; then
    echo -e "${RED}JOB REGENERATION FAILED: ${JOB_REGEN_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ -n "${JOB_TEMPLATE_FAILED:-}" ]; then
    echo -e "${RED}JOB UPDATE FAILED: ${JOB_TEMPLATE_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ -n "${JOB_TIMEOUTS_FAILED:-}" ]; then
    echo -e "${RED}JOB TIMEOUTS FAILED: ${JOB_TIMEOUTS_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ -n "${HEALTH_JOBS_FAILED:-}" ]; then
    echo -e "${RED}HEALTH JOBS FAILED: ${HEALTH_JOBS_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ -n "${CODE_REVIEW_SANDBOX_FAILED:-}" ]; then
    echo -e "${RED}CODE-REVIEW SANDBOX FAILED: ${CODE_REVIEW_SANDBOX_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ -n "${API_KEYS_FAILED:-}" ]; then
    echo -e "${RED}API KEYS FAILED: ${API_KEYS_FAILED}${NC}"
    JOB_FOLLOWUP_FAILED=1
fi
if [ "$JOB_FOLLOWUP_FAILED" -eq 1 ] && [ "${RECONF_FAILED:-0}" -ne 1 ]; then
    exit 3
fi

# A cancelled or failed job reconfiguration is not a successful upgrade for
# whoever asked for the count change: say so on the last line and exit 3.
if [ "${RECONF_FAILED:-0}" -eq 1 ]; then
    echo -e "${RED}RECONFIGURE FAILED: ${RECONF_SUMMARY}${NC}"
    exit 3
fi
