#!/bin/bash
#
# Verdikta Arbiter - Backup and restore an installation (issue #14)
#
# install.sh prints "To back up your installation, run:
# bash $INSTALL_DIR/installer/util/backup-restore.sh backup" but the script did
# not exist, so the advertised command failed. This is that script.
#
# It backs up everything that is not reproducible from the repository:
#
#   installer/.env            environment and secrets
#   installer/.contracts      deployed contract addresses
#   installer/.api_keys       Chainlink API/e-mail credentials
#   installer/.chainlink      Chainlink keystore password
#   chainlink-node/           job specs and node configuration
#   ~/.chainlink-*/           node runtime dir: .api, keystore, tls files
#   cl-postgres               pg_dumpall, unless --no-db is passed
#
# Usage:
#   backup-restore.sh backup  [--out DIR] [--no-db]     # write a backup
#   backup-restore.sh restore <archive|dir> [--yes] [--with-db]
#   backup-restore.sh list                               # backups on this host
#
# The backup is a directory plus a tar.gz next to it. Each contains a MANIFEST
# with the source host, UTC timestamp and per-file sha256, and restore verifies
# those checksums before it writes anything.
#
# Restore never deletes anything: every file it replaces is first copied to
# <file>.bak-<timestamp>. The database is only restored with --with-db, because
# that overwrites the running node's jobs and history.
#

set -o pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_INSTALL_DIR="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd)"
INSTALL_DIR="${VERDIKTA_INSTALL_DIR:-$DEFAULT_INSTALL_DIR}"
BACKUP_ROOT="${VERDIKTA_BACKUP_DIR:-$INSTALL_DIR/backups}"
DB_CONTAINER="${VERDIKTA_DB_CONTAINER:-cl-postgres}"
DB_USER="${VERDIKTA_DB_USER:-postgres}"
STAMP="$(date -u +%Y%m%d-%H%M%S)"

usage() { sed -n '3,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

log()  { echo -e "${BLUE}[backup]${NC} $*"; }
ok()   { echo -e "${GREEN}  ✓${NC} $*"; }
warn() { echo -e "${YELLOW}  !${NC} $*"; }
die()  { echo -e "${RED}error:${NC} $*" >&2; exit 1; }

require_install_dir() {
    [ -d "$INSTALL_DIR" ] || die "install directory not found: $INSTALL_DIR"
    [ -d "$INSTALL_DIR/installer" ] || die "$INSTALL_DIR does not look like a Verdikta install (no installer/)"
}

# Copy a file or directory, keeping it out of the manifest loop when absent.
collect() {
    local src="$1" dest="$2"
    if [ -e "$src" ]; then
        mkdir -p "$(dirname "$dest")"
        cp -a "$src" "$dest"
        ok "collected ${src#"$INSTALL_DIR"/}"
        return 0
    fi
    warn "not present, skipped: ${src#"$HOME"/}"
    return 0
}

chainlink_runtime_dirs() {
    local candidate
    for candidate in "$HOME"/.chainlink-*; do
        [ -d "$candidate" ] || continue
        printf '%s\n' "$candidate"
    done
}

dump_database() {
    local dest="$1"
    command -v docker >/dev/null 2>&1 || { warn "docker not found; database not dumped"; return 0; }
    if ! docker inspect "$DB_CONTAINER" >/dev/null 2>&1; then
        warn "container $DB_CONTAINER not found; database not dumped"
        return 0
    fi
    if docker exec "$DB_CONTAINER" pg_dumpall -U "$DB_USER" > "$dest" 2>/dev/null && [ -s "$dest" ]; then
        ok "database dumped ($(wc -c < "$dest" | tr -d ' ') bytes)"
    else
        rm -f "$dest"
        warn "pg_dumpall failed inside $DB_CONTAINER; database not dumped"
    fi
}

cmd_backup() {
    local out_dir="" want_db=1
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) shift; out_dir="${1:-}"; [ -n "$out_dir" ] || die "--out needs a directory" ;;
            --no-db) want_db=0 ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown argument for backup: $1" ;;
        esac
        shift
    done

    require_install_dir
    local root="${out_dir:-$BACKUP_ROOT}"
    local work="$root/backup-$STAMP"
    local files="$work/files"
    mkdir -p "$files" || die "cannot create $files"

    log "backing up $INSTALL_DIR → $work"

    collect "$INSTALL_DIR/installer/.env"       "$files/installer/.env"
    collect "$INSTALL_DIR/installer/.contracts" "$files/installer/.contracts"
    collect "$INSTALL_DIR/installer/.api_keys"  "$files/installer/.api_keys"
    collect "$INSTALL_DIR/installer/.chainlink" "$files/installer/.chainlink"
    collect "$INSTALL_DIR/chainlink-node"       "$files/chainlink-node"

    local runtime found_runtime=0
    while IFS= read -r runtime; do
        [ -n "$runtime" ] || continue
        found_runtime=1
        collect "$runtime" "$files/home/$(basename "$runtime")"
    done < <(chainlink_runtime_dirs)
    [ "$found_runtime" = "1" ] || warn "no ~/.chainlink-* runtime directory found"

    if [ "$want_db" = "1" ]; then
        dump_database "$work/db.sql"
    else
        warn "database skipped (--no-db)"
    fi

    {
        echo "# Verdikta Arbiter backup"
        echo "created_at_utc=$STAMP"
        echo "host=$(hostname 2>/dev/null || echo unknown)"
        echo "install_dir=$INSTALL_DIR"
        echo "db_dump=$([ -s "$work/db.sql" ] && echo yes || echo no)"
        echo "release=$(cat "$INSTALL_DIR/VERSION" 2>/dev/null || echo unstamped)"
        echo "# sha256  path"
        ( cd "$files" && find . -type f -exec sha256sum {} + ) | sort -k2
    } > "$work/MANIFEST.txt"

    if [ -d "$files" ] && [ -z "$(find "$files" -type f -print -quit)" ] && [ ! -s "$work/db.sql" ]; then
        rm -rf "$work"
        die "nothing to back up (no config files and no database dump found)"
    fi

    tar -czf "$work.tar.gz" -C "$root" "backup-$STAMP" || die "tar failed"
    chmod 700 "$root"
    find "$work" -type f -exec chmod 600 {} + 2>/dev/null

    echo
    ok "backup written:"
    echo "    $work"
    echo "    $work.tar.gz"
    echo
    echo "  Move it off this host (it contains wallet keys, API credentials and the"
    echo "  Chainlink database). Restore with:"
    echo "    bash $SCRIPT_DIR/backup-restore.sh restore $work.tar.gz"
}

cmd_restore() {
    local source="" assume_yes=0 with_db=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --yes|-y) assume_yes=1 ;;
            --with-db) with_db=1 ;;
            -h|--help) usage; exit 0 ;;
            *) [ -z "$source" ] || die "unexpected argument: $1"; source="$1" ;;
        esac
        shift
    done
    [ -n "$source" ] || die "restore needs an archive or a backup directory"

    require_install_dir

    local staging
    staging="$(mktemp -d)" || die "cannot create a temporary directory"
    trap 'rm -rf "$staging"' RETURN

    if [ -d "$source" ]; then
        cp -a "$source/." "$staging/"
    elif [ -f "$source" ]; then
        tar -xzf "$source" -C "$staging" || die "cannot extract $source"
        # Archives hold a single backup-<stamp>/ directory; flatten it.
        local inner
        inner="$(find "$staging" -mindepth 1 -maxdepth 1 -type d | head -1)"
        [ -n "$inner" ] || die "archive has no backup directory"
        if [ "$(find "$staging" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" = "1" ]; then
            mv "$inner"/* "$staging/" 2>/dev/null || true
            rmdir "$inner" 2>/dev/null || true
        fi
    else
        die "restore source not found: $source"
    fi

    [ -f "$staging/MANIFEST.txt" ] || die "no MANIFEST.txt in $source; refusing to restore an unverified backup"
    local files="$staging/files"
    [ -d "$files" ] || die "no files/ directory in $source"

    log "verifying checksums"
    local manifest_count=0 failures=0
    while read -r sum path; do
        case "$sum" in \#*|"") continue ;; esac
        [ -n "$path" ] || continue
        manifest_count=$((manifest_count + 1))
        if ! ( cd "$files" && printf '%s  %s\n' "$sum" "${path#./}" | sha256sum -c --status - ); then
            warn "checksum mismatch: $path"
            failures=$((failures + 1))
        fi
    done < "$staging/MANIFEST.txt"
    [ "$manifest_count" -gt 0 ] || die "manifest lists no files"
    [ "$failures" -eq 0 ] || die "$failures file(s) failed verification; nothing was written"
    ok "$manifest_count file(s) verified"

    if [ "$assume_yes" != "1" ]; then
        echo
        echo "This will overwrite the configuration in $INSTALL_DIR and the"
        echo "~/.chainlink-* runtime directories. Replaced files are kept as *.bak-$STAMP."
        [ "$with_db" = "1" ] && echo "It will ALSO restore the Chainlink database."
        printf 'Continue? [y/N] '
        local answer=""
        read -r answer || true
        case "$answer" in y|Y|yes|YES) ;; *) die "cancelled; nothing was written" ;; esac
    fi

    log "restoring into $INSTALL_DIR"
    copy_back() {
        local src="$1" dest="$2"
        [ -e "$src" ] || return 0
        if [ -e "$dest" ]; then
            cp -a "$dest" "$dest.bak-$STAMP"
            warn "kept previous $(basename "$dest") as $(basename "$dest").bak-$STAMP"
        fi
        mkdir -p "$(dirname "$dest")"
        cp -a "$src" "$dest"
        ok "restored ${dest#"$INSTALL_DIR"/}"
    }

    copy_back "$files/installer/.env"       "$INSTALL_DIR/installer/.env"
    copy_back "$files/installer/.contracts" "$INSTALL_DIR/installer/.contracts"
    copy_back "$files/installer/.api_keys"  "$INSTALL_DIR/installer/.api_keys"
    copy_back "$files/installer/.chainlink" "$INSTALL_DIR/installer/.chainlink"
    copy_back "$files/chainlink-node"       "$INSTALL_DIR/chainlink-node"

    if [ -d "$files/home" ]; then
        local runtime
        for runtime in "$files/home"/*; do
            [ -d "$runtime" ] || continue
            copy_back "$runtime" "$HOME/$(basename "$runtime")"
        done
    fi

    # Secrets must not come back world-readable.
    for secret in "$INSTALL_DIR/installer/.env" "$INSTALL_DIR/installer/.api_keys" \
                  "$INSTALL_DIR/installer/.chainlink" "$INSTALL_DIR/installer/.contracts"; do
        [ -f "$secret" ] && chmod 600 "$secret"
    done

    if [ "$with_db" = "1" ]; then
        if [ -s "$staging/db.sql" ]; then
            if docker inspect "$DB_CONTAINER" >/dev/null 2>&1; then
                log "restoring the Chainlink database into $DB_CONTAINER"
                if docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d postgres < "$staging/db.sql" >/dev/null 2>&1; then
                    ok "database restored"
                else
                    warn "database restore failed; the files are restored, the database is not"
                fi
            else
                warn "container $DB_CONTAINER is not running; database not restored"
            fi
        else
            warn "this backup contains no database dump"
        fi
    elif [ -s "$staging/db.sql" ]; then
        warn "database dump present but not restored (pass --with-db to restore it)"
    fi

    echo
    ok "restore complete"
    echo "  Next: restart the node services, then confirm with:"
    echo "    bash $INSTALL_DIR/arbiter-doctor.sh"
}

cmd_list() {
    [ -d "$BACKUP_ROOT" ] || { echo "no backups in $BACKUP_ROOT"; return 0; }
    find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 \( -name 'backup-*' -o -name 'backup-*.tar.gz' \) \
        -printf '%TY-%Tm-%Td %TH:%TM  %10s  %p\n' 2>/dev/null | sort || ls -l "$BACKUP_ROOT"
}

case "${1:-}" in
    backup)  shift; cmd_backup "$@" ;;
    restore) shift; cmd_restore "$@" ;;
    list)    shift; cmd_list "$@" ;;
    -h|--help|help) usage ;;
    "") usage; exit 1 ;;
    *) die "unknown command: $1 (expected backup, restore or list)" ;;
esac
