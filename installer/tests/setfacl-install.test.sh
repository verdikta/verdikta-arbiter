#!/bin/bash
# A provider's minimal Ubuntu image has no `acl` package, so no setfacl: on the first server
# installed from one (2026-12-29) the Chainlink credential files, secrets.toml and .api, stayed
# 0644, the install printed two notes and the doctor warned twice (sec.credential_files) on a
# node that had just been installed. The install's Chainlink step now adds the package before it
# makes the two files (installer/lib/private-files.sh, ensure_setfacl), and Docker's
# prerequisites carry it on a host that has no Docker yet.
#
# The REAL library function, with apt-get, sudo, id and setfacl as stand-ins on a PATH that has
# no real ones. What a real apt does on a real server is not shown here.
# Run: bash installer/tests/setfacl-install.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/lib/private-files.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if printf '%s\n' "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $2"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $2"; else ok; fi; }
is()    { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$T"' EXIT

# This host's tools, without the four the cases stand in for.
CLEAN="$T/bin"; mkdir -p "$CLEAN"
IFS=: read -r -a path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
        n="${f##*/}"
        case "$n" in setfacl|getfacl|apt-get|sudo|id) continue ;; esac
        [ -x "$f" ] && [ ! -d "$f" ] && [ ! -e "$CLEAN/$n" ] && ln -s "$f" "$CLEAN/$n"
    done
done

# stubs DIR UID APT(ok|fail|none) SUDO(ok|asks|none): a host as the case describes it.
stubs() {
    local dir="$1" uid="$2" apt="$3" sudo="$4"
    rm -rf "$dir"; mkdir -p "$dir"
    printf '#!/bin/bash\n[ "${1:-}" = "-u" ] && echo %s\n' "$uid" > "$dir/id"
    if [ "$apt" != none ]; then
        cat > "$dir/apt-get" <<E
#!/bin/bash
echo "apt-get \$* [DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-unset}] [as=\${STUB_AS:-self}]" >> "$T/calls"
[ "$apt" = ok ] || exit 100
case " \$* " in *" install "*" acl "*) printf '#!/bin/bash\nexit 0\n' > "$dir/setfacl"; chmod +x "$dir/setfacl" ;; esac
exit 0
E
    fi
    if [ "$sudo" != none ]; then
        cat > "$dir/sudo" <<E
#!/bin/bash
echo "sudo \$*" >> "$T/calls"
[ "\${1:-}" = "-n" ] || { echo "sudo without -n would ask for a password" >> "$T/calls"; exit 1; }
shift
[ "$sudo" = ok ] || exit 1
[ "\${1:-}" = "true" ] && exit 0
STUB_AS=root exec "\$@"
E
    fi
    chmod +x "$dir"/* 2>/dev/null
}
run() { # run DIR -> ensure_setfacl's output and its return code
    : > "$T/calls"
    env -i HOME="$T" PATH="$1:$CLEAN" bash -c "source '$LIB'; ensure_setfacl; echo rc=\$?" 2>&1
}

# 1. The first server: root, no setfacl. The package is installed, without a question.
stubs "$T/h1" 0 ok none
out=$(run "$T/h1"); calls=$(cat "$T/calls")
has "root, no setfacl: there afterwards" "$out" "rc=0"
has "root, no setfacl: says what it installs" "$out" "Installing the 'acl' package"
has "root, no setfacl: apt is asked for acl" "$calls" "apt-get install -y -qq acl"
has "root, no setfacl: apt cannot ask anything" "$calls" "DEBIAN_FRONTEND=noninteractive"
hasnt "root, no setfacl: no sudo" "$calls" "^sudo"

# 2. setfacl is there: nothing is installed and nothing is said.
stubs "$T/h2" 0 ok none; printf '#!/bin/bash\nexit 0\n' > "$T/h2/setfacl"; chmod +x "$T/h2/setfacl"
out=$(run "$T/h2")
is "setfacl there: 0 and silent" "$out" "rc=0"
is "setfacl there: apt is not called" "$(cat "$T/calls")" ""

# 3. Not root, sudo without a password: through sudo -n, with the same environment for apt.
stubs "$T/h3" 1000 ok ok
out=$(run "$T/h3"); calls=$(cat "$T/calls")
has "sudo without a password: there afterwards" "$out" "rc=0"
has "sudo without a password: apt runs as root" "$calls" "apt-get install -y -qq acl \[DEBIAN_FRONTEND=noninteractive\] \[as=root\]"
hasnt "sudo is never run in a way that could ask" "$calls" "would ask for a password"

# 4. Not root and sudo would ask: nothing is tried, the caller is told (1), nothing hangs.
stubs "$T/h4" 1000 ok asks
out=$(run "$T/h4"); calls=$(cat "$T/calls")
has "sudo that asks: 1" "$out" "rc=1"
hasnt "sudo that asks: apt is not called" "$calls" "apt-get"

# 5. apt fails (no network, a lock): one refresh of the index and a second try, then 1.
stubs "$T/h5" 0 fail none
out=$(run "$T/h5"); calls=$(cat "$T/calls")
has "apt fails: 1" "$out" "rc=1"
has "apt fails: the index is refreshed once" "$calls" "apt-get update -qq"
is "apt fails: two calls, not a loop" "$(printf '%s\n' "$calls" | grep -c '^apt-get')" "2"

# 6. A host without apt: 1, and the files stay as they were (the note and the doctor say so).
stubs "$T/h6" 0 none none
out=$(run "$T/h6")
is "no apt: 1 and silent" "$out" "rc=1"

# The install's Chainlink step asks for it before it makes the first of the two files, and a
# host that gets its Docker from the installer gets the package with Docker's prerequisites.
SC="$ROOT/bin/setup-chainlink.sh"
l_ensure=$(grep -n '^ensure_setfacl ' "$SC" | head -1 | cut -d: -f1)
l_first=$(grep -n '^container_private_file ' "$SC" | head -1 | cut -d: -f1)
[ -n "$l_ensure" ] && [ -n "$l_first" ] && [ "$l_ensure" -lt "$l_first" ] && ok || bad "setup-chainlink.sh does not call ensure_setfacl before container_private_file ($l_ensure, $l_first)"
grep -q '^ensure_setfacl || ' "$SC" && ok || bad "a missing setfacl must not end the install: ensure_setfacl || ..."
prereq=$(awk '/sudo apt-get install -y \\$/{p=1; next} p&&/^[[:space:]]*$/{exit} p{print}' "$ROOT/bin/setup-environment.sh" | tr -d ' \\' | tr '\n' ' ')
has "Docker's prerequisites carry acl" " $prereq" " acl "
# An upgrade installs no package: it must not call this.
grep -q 'ensure_setfacl' "$ROOT/bin/upgrade-arbiter.sh" && bad "upgrade-arbiter.sh installs a package on a running node" || ok

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
