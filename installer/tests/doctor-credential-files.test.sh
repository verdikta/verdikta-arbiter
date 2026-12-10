#!/bin/bash
# arbiter-doctor.sh sec.credential_files (second review 2026-12-09, item 3): the Chainlink
# credential files, ~/.chainlink-<net>/secrets.toml and .api, are private to the operator and the
# container (0600 plus an ACL entry for uid 14933) or the doctor says what they are instead:
#   world    the 0644 fallback, readable by every local user: until now one stderr line at install
#   masked   the entry is listed and grants nothing, because a later `chmod 600` cleared the mask:
#            the container cannot read its own secrets and does not start the next time
#   closed   0600 and no entry
# Runs the doctor's REAL check_credential_files with the REAL installer/lib/private-files.sh.
# Run: bash installer/tests/doctor-credential-files.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DOCTOR="$ROOT/util/arbiter-doctor.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if echo "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if echo "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }

fn=$(awk '/^check_credential_files\(\) \{$/{p=1} p{print} p&&/^}$/{exit}' "$DOCTOR")
[ -n "$fn" ] && ok || bad "could not extract check_credential_files from $DOCTOR"
grep -q '^    check_credential_files$' "$DOCTOR" && ok || bad "check_config does not call check_credential_files"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/install/installer/lib" "$T/cl"
cp "$ROOT/lib/private-files.sh" "$T/install/installer/lib/"

run() { # run [DIR] -> the emitted findings
    INSTALL_DIR="$T/install" VERDIKTA_CHAINLINK_DIR="${1:-$T/cl}" bash -c '
        set -u
        emit() { printf "%s\t%s\t%s\t%s\n" "$@"; }
        eval "$1"
        check_credential_files
    ' _ "$fn" 2>&1
}

# The 0644 fallback: a WARN that names what the file holds and what to do.
( umask 022; echo k > "$T/cl/secrets.toml"; echo l > "$T/cl/.api" ); chmod 644 "$T/cl/secrets.toml" "$T/cl/.api"
out=$(run)
has "0644 secrets.toml: WARN" "$out" "^WARN	sec.credential_files	secrets.toml is readable by every user of this host"
has "0644 .api: WARN"         "$out" "^WARN	sec.credential_files	.api is readable by every user of this host"
has "0644: what it holds"     "$out" "keystore and database passwords"
has "0644: the login"         "$out" "Chainlink node's login"
has "0644: the causes"        "$out" "no setfacl, a file system without ACLs, or a rootless / user-namespaced Docker"
has "0644: the command"       "$out" "bash $T/install/installer/lib/private-files.sh apply $T/cl"
hasnt "0644: no PASS"         "$out" "^PASS"

# 0600 and no entry for the container.
chmod 600 "$T/cl/secrets.toml" "$T/cl/.api"
command -v setfacl >/dev/null 2>&1 && setfacl -b "$T/cl/secrets.toml" "$T/cl/.api" 2>/dev/null
out=$(run)
has "0600 without an entry: WARN" "$out" "^WARN	sec.credential_files	secrets.toml: closed to other users, and no ACL entry for the Chainlink container"
has "0600 without an entry: why it matters" "$out" "will not start the next time"

# With ACLs: private is a PASS, and a later chmod 600 is a FAIL (the mask).
if command -v setfacl >/dev/null 2>&1 && setfacl -m u:14933:r "$T/cl/secrets.toml" 2>/dev/null; then
    setfacl -m u:14933:r "$T/cl/.api"
    out=$(run)
    has "private: PASS (secrets.toml)" "$out" "^PASS	sec.credential_files	secrets.toml: private (you and the Chainlink container)"
    has "private: PASS (.api)"         "$out" "^PASS	sec.credential_files	.api: private"
    hasnt "private: nothing else"      "$out" "^\(WARN\|FAIL\)"
    chmod 600 "$T/cl/secrets.toml"    # what a hardening script, or a habit, does afterwards
    getfacl -cn "$T/cl/secrets.toml" 2>/dev/null | grep -q '^user:14933:r--' && ok || bad "fixture: the entry should still be listed after chmod 600"
    out=$(run)
    has "chmod 600 after the ACL: FAIL" "$out" "^FAIL	sec.credential_files	secrets.toml: the Chainlink container's ACL entry no longer grants read (a chmod cleared the mask)"
    has "masked: the consequence"       "$out" "Chainlink will not start the next time"
    has "masked: the fix"               "$out" "Fix: bash $T/install/installer/lib/private-files.sh apply $T/cl"
    has "the other file is still a PASS" "$out" "^PASS	sec.credential_files	.api: private"
    # and the fix it names repairs it
    VERDIKTA_ASSUME_DOCKER_UIDS=host bash "$T/install/installer/lib/private-files.sh" apply "$T/cl" >/dev/null 2>&1 && ok || bad "the named fix did not make the files private"
    out=$(run)
    hasnt "after the fix: no finding" "$out" "^\(WARN\|FAIL\)"
else
    echo "note: no ACLs here (no setfacl, or the file system refuses them): the private and masked cases were not run"
fi

# Nothing to check is not a finding.
out=$(run "$T/none")
has "no Chainlink directory: INFO" "$out" "^INFO	sec.credential_files	no Chainlink directory at $T/none"
rm "$T/cl/.api"
out=$(run)
has "a missing file: INFO" "$out" "^INFO	sec.credential_files	.api: not found"
rm "$T/install/installer/lib/private-files.sh"
out=$(run)
has "an installation without the library: INFO" "$out" "^INFO	sec.credential_files	installer/lib/private-files.sh not installed"

echo "doctor-credential-files: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
