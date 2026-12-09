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
# container_private_file: the container reads ~/.chainlink-<net>/{secrets.toml,.api} through a
# bind mount as uid 14933, and the host's own tools (key management, the job scripts, the upgrade)
# read .api as the operator. A file of the operator's at 0600 with one ACL entry for uid 14933
# serves both and nobody else, and setting an ACL needs no root. Where that cannot be done (no
# setfacl, a file system without ACLs, a rootless or user-namespaced Docker in which the
# container's uid 14933 is another uid on the host) the file stays as it was before this review,
# 0644 inside a directory only this host's users reach, and the function says so and returns 1.
CHAINLINK_CONTAINER_UID="${CHAINLINK_CONTAINER_UID:-14933}"

write_private_file() {
    local file="$1"
    ( umask 077; cat > "$file" ) || return 1
    chmod 600 "$file"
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

container_private_file() {
    local file="$1"
    [ -f "$file" ] || return 1
    if [ "${VERDIKTA_ASSUME_DOCKER_UIDS:-}" != "host" ] && _docker_remaps_uids; then
        chmod 644 "$file"
        echo "Note: $file stays 0644: this Docker maps container users to other host users (or could not be asked)." >&2
        return 1
    fi
    if command -v setfacl >/dev/null 2>&1 \
        && chmod 600 "$file" \
        && setfacl -m "u:${CHAINLINK_CONTAINER_UID}:r" "$file" 2>/dev/null; then
        return 0
    fi
    chmod 644 "$file"
    echo "Note: $file stays 0644: no ACL could be set for the Chainlink container (install the 'acl' package to make it private)." >&2
    return 1
}
