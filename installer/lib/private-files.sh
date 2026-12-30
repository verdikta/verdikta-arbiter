#!/bin/bash
# Files that hold a credential, private from their first byte (review 2026-12-09, M13).
#
# No installer script sets a umask for its whole run (tests/credential-file-modes.test.sh says
# why: the Chainlink container, uid 14933, must read its own configuration directory, and the
# services the upgrade starts would inherit it). So each credential file is made private by what
# writes it, and these are the two ways:
#
#   write_private_file FILE          stdin -> FILE, mode 0600, never readable by others in between
#   container_private_file FILE      FILE readable by its owner and by the Chainlink container only
#
# write_private_file writes a new file beside FILE and renames it over FILE. It used to open
# FILE itself, and an existing file is then the same file with new content: whoever opened it
# while it was 0644 (every install before this review left secrets.toml and .api so) reads the
# new secret through the descriptor they hold, and a symbolic link at FILE was written through
# (second review, 2026-12-09). A rename gives the name a new file: old descriptors keep the old
# content, a link is replaced, and a reader sees the old file or the whole new one.
#
# container_private_file: the container reads ~/.chainlink-<net>/{secrets.toml,.api} through a
# bind mount as uid 14933, and the host's own tools (key management, the job scripts, the upgrade)
# read .api as the operator. A file of the operator's at 0600 with one ACL entry for uid 14933
# serves both and nobody else, and setting an ACL needs no root. Where that cannot be done (no
# setfacl, a file system without ACLs, a rootless or user-namespaced Docker in which the
# container's uid 14933 is another uid on the host) the file stays as it was before this review,
# 0644 inside a directory only this host's users reach, and the function says so and returns 1.
# That fallback is a credential every local user can read: report_container_private_files says
# it in plain words, and the install and upgrade summaries and the doctor (sec.credential_files)
# repeat it. PRIVATE_FILE_WHY holds the reason of the last fallback.
#
# The ACL entry is only as good as the file's mask: a later `chmod 600 FILE` (a habit, a
# hardening script) sets the mask to ---, the entry stays listed and grants nothing, and the
# container cannot start the next time. container_private_file_state reads the EFFECTIVE right.
#
# Run as a tool (the doctor's hint, and by hand):
#   bash private-files.sh check DIR    report DIR/secrets.toml and DIR/.api; exit 0 both private and readable by the container
#   bash private-files.sh apply DIR    container_private_file on both, then the report
CHAINLINK_CONTAINER_UID="${CHAINLINK_CONTAINER_UID:-14933}"
CONTAINER_PRIVATE_FILES="secrets.toml .api"
PRIVATE_FILE_WHY=""

write_private_file() {
    local file="$1" dir base tmp
    dir="$(dirname "$file")"; base="$(basename "$file")"
    if [ -d "$file" ]; then
        echo "write_private_file: $file is a directory" >&2
        return 1
    fi
    # mktemp creates the file 0600 whatever the umask; the subshell's umask is for a mktemp that does not.
    tmp="$(umask 077; mktemp "$dir/.$base.XXXXXX")" || return 1
    if cat > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$file"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# Whether the Docker daemon maps container uids to other host uids. Unknown counts as mapped.
_docker_remaps_uids() {
    local options
    command -v docker >/dev/null 2>&1 || return 0
    options="$(docker info --format '{{.SecurityOptions}}' 2>/dev/null)" || return 0
    case "$options" in
        *rootless*|*userns*) return 0 ;;
    esac
    return 1
}

_file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }
_file_owner_uid() { stat -c '%u' "$1" 2>/dev/null || stat -f '%u' "$1" 2>/dev/null; }

# container_private_file_state FILE -> one word on stdout:
#   private   others cannot read it; the container can (its ACL entry's effective right, or it owns the file)
#   world     every local user can read it (the 0644 fallback, or a file nobody tightened)
#   masked    it has the container's ACL entry and the mask cancels it: the container cannot read it
#   closed    others cannot read it and the container has no entry: the container cannot read it
#             (unless this Docker maps uids, which this function does not ask)
#   missing
container_private_file_state() {
    local file="$1" mode acl entry perms mask
    [ -f "$file" ] || { echo missing; return 0; }
    mode="$(_file_mode "$file")"
    case "${mode: -1}" in
        4|5|6|7) echo world; return 0 ;;
    esac
    if command -v getfacl >/dev/null 2>&1; then
        acl="$(getfacl -cn -- "$file" 2>/dev/null)"
        entry="$(printf '%s\n' "$acl" | grep -E "^user:${CHAINLINK_CONTAINER_UID}:" | head -1)"
        if [ -n "$entry" ]; then
            perms="$(printf '%s' "$entry" | cut -d: -f3 | cut -c1-3)"
            mask="$(printf '%s\n' "$acl" | grep -E '^mask::' | head -1 | cut -d: -f3 | cut -c1-3)"
            case "$perms" in
                r*) case "${mask:-r--}" in r*) echo private ;; *) echo masked ;; esac ;;
                *)  echo masked ;;
            esac
            return 0
        fi
    fi
    if [ "$(_file_owner_uid "$file")" = "$CHAINLINK_CONTAINER_UID" ]; then
        case "${mode:0:1}" in 4|5|6|7) echo private; return 0 ;; esac
    fi
    echo closed
}

container_private_file() {
    local file="$1"
    PRIVATE_FILE_WHY=""
    [ -f "$file" ] || return 1
    if [ "${VERDIKTA_ASSUME_DOCKER_UIDS:-}" != "host" ] && _docker_remaps_uids; then
        chmod 644 "$file"
        PRIVATE_FILE_WHY="this Docker maps container users to other host users (rootless or user namespaces), or could not be asked"
        echo "Note: $file stays 0644: $PRIVATE_FILE_WHY." >&2
        return 1
    fi
    if ! command -v setfacl >/dev/null 2>&1; then
        PRIVATE_FILE_WHY="setfacl is not installed (install the 'acl' package, then run the upgrade again)"
    elif chmod 600 "$file" \
        && setfacl -m "u:${CHAINLINK_CONTAINER_UID}:r" "$file" 2>/dev/null \
        && [ "$(container_private_file_state "$file")" = "private" ]; then
        return 0
    else
        PRIVATE_FILE_WHY="no ACL entry could be set on it (a file system without ACLs, or a file this user does not own)"
    fi
    chmod 644 "$file"
    echo "Note: $file stays 0644: $PRIVATE_FILE_WHY." >&2
    return 1
}

# report_container_private_files DIR [WHY] -> what the two credential files in DIR are, in plain
# words, on stdout. Says nothing about a file that is private. Returns 1 when either is not.
report_container_private_files() {
    local dir="$1" why="${2:-}" name file state rc=0
    for name in $CONTAINER_PRIVATE_FILES; do
        file="$dir/$name"
        state="$(container_private_file_state "$file")"
        case "$state" in
            private|missing) ;;
            world)
                rc=1
                echo "WARNING: $file is readable by EVERY user of this host (mode $(_file_mode "$file"))."
                case "$name" in
                    secrets.toml) echo "  It holds the Chainlink keystore password and the database password." ;;
                    .api)         echo "  It holds the login of the Chainlink node (the operator UI and API)." ;;
                esac
                if [ -n "$why" ]; then
                    echo "  It could not be made private to you and the Chainlink container: $why."
                else
                    echo "  It was not made private to you and the Chainlink container: setfacl is missing, the file system"
                    echo "  has no ACLs, this Docker is rootless or maps users, or the file predates the 2026-12-09 release."
                fi
                echo "  Keep other users off this host, or fix the cause and run: bash $(_private_files_tool) apply $dir"
                ;;
            masked)
                rc=1
                echo "WARNING: $file has an ACL entry for the Chainlink container (uid $CHAINLINK_CONTAINER_UID) that no longer grants anything:"
                echo "  something ran chmod on the file after the entry was set, and that cleared the ACL mask."
                echo "  The Chainlink container cannot read the file and will not start the next time. Fix: bash $(_private_files_tool) apply $dir"
                ;;
            closed)
                rc=1
                echo "WARNING: $file (mode $(_file_mode "$file")) has no ACL entry for the Chainlink container (uid $CHAINLINK_CONTAINER_UID):"
                echo "  unless this Docker maps container users to other host users, the container cannot read it"
                echo "  and will not start the next time. Fix: bash $(_private_files_tool) apply $dir"
                ;;
        esac
    done
    return $rc
}

_private_files_tool() { echo "${PRIVATE_FILES_TOOL:-${BASH_SOURCE[0]}}"; }

# ensure_setfacl -> 0 when setfacl is there afterwards. Where it is missing it installs the `acl`
# package, if apt can be used without a question (root, or sudo without a password), and says so.
#
# A provider's minimal Ubuntu image has no `acl` package. On the first server installed from one
# (2026-12-29) both credential files stayed 0644, the install printed two notes and the doctor
# warned twice (sec.credential_files) on a node that had just been installed. For the install's
# Chainlink step only, before it makes the two files: Docker runs by then, and `acl` is one small
# package whose library is part of the base system, so nothing that runs is restarted for it. An
# upgrade installs no package: on a node that already runs, the doctor's hint names the command.
ensure_setfacl() {
    command -v setfacl >/dev/null 2>&1 && return 0
    command -v apt-get >/dev/null 2>&1 || return 1
    local as_root=""
    if [ "$(id -u)" != "0" ]; then
        sudo -n true 2>/dev/null || return 1
        as_root="sudo -n"
    fi
    echo "Installing the 'acl' package (setfacl): the Chainlink credential files are made private with it." >&2
    $as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq acl >/dev/null 2>&1 \
        || { $as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 \
             && $as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq acl >/dev/null 2>&1; } \
        || true
    command -v setfacl >/dev/null 2>&1
}

# apply_container_private_files DIR -> container_private_file on each credential file that exists,
# then the report. Returns 1 when either file is not private afterwards. Never fails its caller's
# errexit by itself: call it with `|| rc=$?`.
apply_container_private_files() {
    local dir="$1" name why=""
    for name in $CONTAINER_PRIVATE_FILES; do
        [ -f "$dir/$name" ] || continue
        container_private_file "$dir/$name" 2>/dev/null || why="${PRIVATE_FILE_WHY:-$why}"
    done
    report_container_private_files "$dir" "$why"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "${1:-}" in
        check) [ -n "${2:-}" ] || { echo "usage: $0 check DIR" >&2; exit 2; }
               report_container_private_files "$2" && echo "secrets.toml and .api in $2: private (you and the Chainlink container)." ;;
        apply) [ -n "${2:-}" ] || { echo "usage: $0 apply DIR" >&2; exit 2; }
               apply_container_private_files "$2" && echo "secrets.toml and .api in $2: private (you and the Chainlink container)." ;;
        *) echo "usage: $0 check|apply DIR   (DIR: ~/.chainlink-<network>)" >&2; exit 2 ;;
    esac
fi
