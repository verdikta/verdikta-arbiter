#!/bin/bash
# secure-chainlink-credentials.sh must leave the Chainlink admin credentials
# readable by the container (uid/gid 1497) and by nobody else (#15).
#
# Run: bash installer/tests/chainlink-credentials-permissions.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }
mode() { if stat -c %a "$1" >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Lp "$1"; fi; }
has()   { if echo "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if echo "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }

T=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$T"' EXIT
HELPER="$ROOT/installer/util/secure-chainlink-credentials.sh"

printf 'admin@example.com\nsecret\n' > "$T/.api"
chmod 644 "$T/.api"

# Not root: chown/chgrp to 1497 fail, so the file keeps its owner and the helper
# still removes world read, warns, and does not fail the install.
err=$(bash "$HELPER" "$T/.api" 2>&1); code=$?
eq "non-root exit code" "$code" "0"
eq "non-root mode is 640" "$(mode "$T/.api")" "640"
has "non-root warning names the uid" "$err" "1497"
hasnt "non-root warning is not an error line" "$err" "FAIL"

# Root path: a chown that succeeds puts the container in the owner slot, so the
# file can be 600.
B="$T/bin"; mkdir -p "$B"
cat > "$B/chown" <<'EOF'
#!/bin/bash
echo "$*" >> "$CHOWN_LOG"
exit 0
EOF
chmod +x "$B/chown"
printf 'admin@example.com\nsecret\n' > "$T/.api2"; chmod 644 "$T/.api2"
PATH="$B:$PATH" CHOWN_LOG="$T/chown.log" bash "$HELPER" "$T/.api2" 2>"$T/err2"; code=$?
eq "root-path exit code" "$code" "0"
eq "root-path mode is 600" "$(mode "$T/.api2")" "600"
has "container uid applied" "$(cat "$T/chown.log")" "1497:1497"
eq "no warning when chown works" "$(cat "$T/err2")" ""

# Missing files are skipped: an install without .password must not fail.
bash "$HELPER" "$T/does-not-exist" 2>/dev/null; eq "missing file exit code" "$?" "0"

# Install and upgrade must both go through the helper instead of a hardcoded 644.
hasnt "setup-chainlink.sh drops chmod 644 on .api" \
      "$(grep -F 'chmod 644 "$CHAINLINK_DIR/.api"' "$ROOT/installer/bin/setup-chainlink.sh")" \
      "chmod 644"
has "setup-chainlink.sh calls the helper" \
    "$(grep -F 'secure-chainlink-credentials.sh' "$ROOT/installer/bin/setup-chainlink.sh")" \
    "secure-chainlink-credentials.sh"
has "the helper is executable" "$(test -x "$HELPER" && echo yes)" "yes"

echo ""
echo "  credentials permissions: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
