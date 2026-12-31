#!/bin/bash
#
# Verdikta Arbiter installer: Node.js on PATH, in one place.
#
# Node.js reaches a fresh server through nvm, in step 2 of the install
# (setup-environment.sh). nvm changes PATH in the shell that loads it and in
# nothing else: not in the process that started that shell, and not in a shell
# started later. install.sh runs each step as a child `bash`, so after step 2
# its own shell and every later step have no `node` unless they load nvm
# themselves. Seven scripts did. configure-node.sh (step 8) and install.sh's
# own `node` calls did not, and the first unattended install of a server that
# had never had nvm ended at step 8 with exit 127 (2026-12-29); on the way
# there install.sh had skipped the @verdikta/common update without saying why.
#
# A script that calls node, npm or npx sources this file and calls
# require_node_env first. install.sh also calls it right after step 2, so every
# later step inherits the PATH whether or not it loads anything itself.
#
#   load_node_env             -> 0 when `node` runs afterwards, 1 when it does
#                                not; prints nothing
#   require_node_env [WHAT]   -> the same, and on 1 says on stderr why and what
#                                to do; the caller decides whether to exit
#
# "Runs" means `node --version` succeeds, not that a file named node is on
# PATH. nvm.sh is written for neither `set -e` nor `set -u`: both are turned
# off while it is read and put back as they were.

VERDIKTA_NODE_VERSION="${VERDIKTA_NODE_VERSION:-20.18.1}"

_node_env_runs() {
    node --version >/dev/null 2>&1 || return 1
}

load_node_env() {
    local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
    local had_e=0 had_u=0
    if [ -s "$nvm_dir/nvm.sh" ]; then
        case $- in *e*) had_e=1 ;; esac
        case $- in *u*) had_u=1 ;; esac
        set +e +u
        export NVM_DIR="$nvm_dir"
        # shellcheck disable=SC1090,SC1091
        . "$NVM_DIR/nvm.sh" >/dev/null 2>&1
        # The version the installer installs; nvm's default where that one is not there.
        nvm use "$VERDIKTA_NODE_VERSION" >/dev/null 2>&1 || nvm use default >/dev/null 2>&1
        if [ "$had_e" = 1 ]; then set -e; fi
        if [ "$had_u" = 1 ]; then set -u; fi
    fi
    hash -r 2>/dev/null || true
    _node_env_runs
}

require_node_env() {
    local what="${1:-This step}"
    local nvm_dir="${NVM_DIR:-$HOME/.nvm}"
    if load_node_env; then
        return 0
    fi
    echo "Error: Node.js is not available, and ${what} needs it." >&2
    if [ -s "$nvm_dir/nvm.sh" ]; then
        echo "  nvm is at $nvm_dir, but it has no Node.js that runs. Install one with:" >&2
        echo "    . \"$nvm_dir/nvm.sh\" && nvm install $VERDIKTA_NODE_VERSION" >&2
    else
        echo "  There is no node on PATH and no nvm at $nvm_dir. Run installer/bin/setup-environment.sh," >&2
        echo "  or install Node.js v$VERDIKTA_NODE_VERSION yourself." >&2
    fi
    return 1
}
