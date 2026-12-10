#!/bin/bash
# The service credentials are private by what writes them, never by a process-wide umask.
#
# PR #210 first put `umask 077` at the top of install.sh, upgrade-arbiter.sh, configure-node.sh,
# install-adapter.sh and install-ai-node.sh. Every child inherits it: setup-chainlink.sh then makes
# ~/.chainlink-<net> 0700 and config.toml / secrets.toml 0600, and the Chainlink container, which
# runs as uid 14933 and reads that directory through a bind mount, cannot open its own config on a
# fresh install (on the hosts the files belong to root). The AI Node, the adapter and the code
# runner that start-arbiter.sh starts at the end of an upgrade would also run under 077 until the
# next boot, and under 022 after it. So: no global umask, and each file that holds a credential is
# 0600 from the tool that writes it. Both halves are held here.
# Run: bash installer/tests/credential-file-modes.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(dirname "$ROOT")"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# ── No installer entry point, and nothing it sources, sets a umask for the whole run ──
for f in "$ROOT"/bin/*.sh "$ROOT"/lib/*.sh "$ROOT"/util/start-arbiter.sh "$REPO"/ai-node/start.sh "$REPO"/external-adapter/start.sh; do
    [ -f "$f" ] || continue
    # A umask inside ( ... ) ends with the subshell; one at the start of a line is the script's.
    if grep -nE '^[[:space:]]*umask[[:space:]]' "$f" | grep -vE '\([[:space:]]*umask' >/dev/null; then
        bad "$(basename "$f") sets a umask for everything it starts: $(grep -nE '^[[:space:]]*umask[[:space:]]' "$f" | head -1)"
    else
        ok
    fi
done

# ── What setup-chainlink.sh writes for the container stays readable by the container ──
# The directory and config.toml are created with the caller's umask. secrets.toml and .api hold
# credentials: 0600 with an ACL entry for the container's uid, or 0644 as before where no ACL can
# be set (lib/private-files.sh; review 2026-12-09, M13). Never 0600 without the entry.
grep -qE '^mkdir -p "\$CHAINLINK_DIR"$' "$ROOT/bin/setup-chainlink.sh" && ok || bad "setup-chainlink.sh no longer creates \$CHAINLINK_DIR with a plain mkdir: check its mode for uid 14933"
for f in .api secrets.toml; do
    grep -qE "^container_private_file \"\\\$CHAINLINK_DIR/$f\" \|\| true\$" "$ROOT/bin/setup-chainlink.sh" && ok || bad "setup-chainlink.sh does not pass $f through container_private_file"
    grep -qE "^write_private_file \"\\\$CHAINLINK_DIR/$f\" << EOL\$" "$ROOT/bin/setup-chainlink.sh" && ok || bad "setup-chainlink.sh does not write $f with write_private_file"
done
grep -qE 'chmod 6[04]4 "\$CHAINLINK_DIR/\.api"' "$ROOT/bin/setup-chainlink.sh" && bad "setup-chainlink.sh sets .api's mode itself again" || ok

# shellcheck source=/dev/null
. "$ROOT/lib/private-files.sh"
P="$(mktemp -d)"
( umask 022; printf 'secret\n' | write_private_file "$P/a" )
[ "$(mode "$P/a")" = "600" ] && ok || bad "write_private_file under umask 022 gives $(mode "$P/a"), not 600"
[ "$(cat "$P/a")" = "secret" ] && ok || bad "write_private_file lost the content"
( umask 022; printf 'x\n' > "$P/old"; printf 'new\n' | write_private_file "$P/old" )
[ "$(mode "$P/old")" = "600" ] && ok || bad "write_private_file leaves an existing 0644 file at $(mode "$P/old")"
# With a Docker that maps uids (or none to ask) the file must stay readable: 0644, and a status of 1.
mkdir "$P/bin"; for tool in chmod cat; do ln -s "$(command -v $tool)" "$P/bin/$tool"; done
printf 'x\n' > "$P/api"; chmod 600 "$P/api"
( PATH="$P/bin"; container_private_file "$P/api" 2>/dev/null ); rc=$?
[ "$rc" = "1" ] && [ "$(mode "$P/api")" = "644" ] && ok || bad "without docker: status $rc, mode $(mode "$P/api") (want 1 and 644)"
# With host uids: private plus one entry for the container where ACLs work, else 0644. Nothing between.
printf 'x\n' > "$P/api2"
VERDIKTA_ASSUME_DOCKER_UIDS=host container_private_file "$P/api2" 2>/dev/null; rc=$?
if [ "$rc" = "0" ]; then
    getfacl -c "$P/api2" 2>/dev/null | grep -q '^user:14933:r--$' && ok || bad "container_private_file returned 0 without an entry for uid 14933"
    getfacl -c "$P/api2" 2>/dev/null | grep -q '^other::---$' && ok || bad "container_private_file left the file readable by others"
else
    [ "$(mode "$P/api2")" = "644" ] && ok || bad "no ACL possible, and the file is $(mode "$P/api2") instead of 644: the container cannot read it"
fi
# No setfacl at all: 0644.
printf 'x\n' > "$P/api3"
( PATH="$P/bin"; VERDIKTA_ASSUME_DOCKER_UIDS=host container_private_file "$P/api3" 2>/dev/null ); rc=$?
[ "$rc" = "1" ] && [ "$(mode "$P/api3")" = "644" ] && ok || bad "without setfacl: status $rc, mode $(mode "$P/api3") (want 1 and 644)"

# ── Second review 2026-12-09, item 3 ──
# write_private_file replaces the file, it does not rewrite it: a descriptor opened while the old
# file was 0644 keeps reading the OLD content, a link at the name is replaced, nothing is left over.
( umask 022; echo "old secret" > "$P/sec" ); chmod 644 "$P/sec"
exec 9< "$P/sec"
echo "NEW-KEYSTORE-PASSWORD" | write_private_file "$P/sec"
held="$(cat <&9)"; exec 9<&-
[ "$held" = "old secret" ] && ok || bad "a descriptor opened before the write reads: $held"
[ "$(cat "$P/sec")" = "NEW-KEYSTORE-PASSWORD" ] && [ "$(mode "$P/sec")" = "600" ] && ok || bad "write_private_file over an existing file: $(mode "$P/sec") $(cat "$P/sec")"
ln -s "$P/elsewhere" "$P/link"; echo x | write_private_file "$P/link"
[ ! -e "$P/elsewhere" ] && [ ! -L "$P/link" ] && [ "$(cat "$P/link")" = "x" ] && ok || bad "write_private_file wrote through a symbolic link"
mkdir "$P/dir"; echo x | write_private_file "$P/dir" 2>/dev/null && bad "write_private_file accepted a directory" || ok
echo x | write_private_file "$P/no-such-dir/f" 2>/dev/null && bad "write_private_file reported success without a directory" || ok
[ -z "$(find "$P" -maxdepth 1 -name '.*.??????' ! -name '.' )" ] && ok || bad "write_private_file left a temporary file: $(find "$P" -maxdepth 1 -name '.*.??????')"
grep -qE 'cat > "\$file"' "$ROOT/lib/private-files.sh" && bad "write_private_file writes into the existing file again" || ok

# container_private_file_state reads the EFFECTIVE right, and the report says each case plainly.
mkdir "$P/cl"; ( umask 022; echo k > "$P/cl/secrets.toml"; echo l > "$P/cl/.api" ); chmod 644 "$P/cl/secrets.toml" "$P/cl/.api"
[ "$(container_private_file_state "$P/cl/secrets.toml")" = "world" ] && ok || bad "a 0644 file is $(container_private_file_state "$P/cl/secrets.toml"), not world"
[ "$(container_private_file_state "$P/cl/none")" = "missing" ] && ok || bad "a missing file is not 'missing'"
out="$(report_container_private_files "$P/cl" "setfacl is not installed")"; rc=$?
[ "$rc" = "1" ] && ok || bad "the report returns $rc for two 0644 files"
grep -q "secrets.toml is readable by EVERY user of this host" <<<"$out" && grep -q "keystore password and the database password" <<<"$out" && ok || bad "the report does not say what a 0644 secrets.toml means: $out"
grep -q "\.api is readable by EVERY user" <<<"$out" && grep -q "login of the Chainlink node" <<<"$out" && ok || bad "the report does not say what a 0644 .api means"
grep -q "setfacl is not installed" <<<"$out" && grep -q "private-files.sh apply $P/cl" <<<"$out" && ok || bad "the report gives neither the reason nor the command"
# Without setfacl the reason is named, and the tool's own exit status says "not private".
out="$( PATH="$P/bin"; VERDIKTA_ASSUME_DOCKER_UIDS=host container_private_file "$P/cl/.api" 2>&1; echo "why=$PRIVATE_FILE_WHY" )"
grep -q "why=setfacl is not installed" <<<"$out" && ok || bad "no setfacl: the reason is not kept: $out"
chmod 600 "$P/cl/secrets.toml" "$P/cl/.api"; command -v setfacl >/dev/null 2>&1 && setfacl -b "$P/cl/secrets.toml" "$P/cl/.api" 2>/dev/null
[ "$(container_private_file_state "$P/cl/.api")" = "closed" ] && ok || bad "0600 without an entry is $(container_private_file_state "$P/cl/.api"), not closed"
if VERDIKTA_ASSUME_DOCKER_UIDS=host container_private_file "$P/cl/secrets.toml" 2>/dev/null; then
    [ "$(container_private_file_state "$P/cl/secrets.toml")" = "private" ] && ok || bad "after container_private_file: $(container_private_file_state "$P/cl/secrets.toml")"
    chmod 600 "$P/cl/secrets.toml"   # the mask goes to ---, the entry stays listed
    [ "$(container_private_file_state "$P/cl/secrets.toml")" = "masked" ] && ok || bad "chmod 600 after the ACL is $(container_private_file_state "$P/cl/secrets.toml"), not masked"
    out="$(report_container_private_files "$P/cl")"
    grep -q "no longer grants anything" <<<"$out" && grep -q "will not start the next time" <<<"$out" && ok || bad "the report does not explain a masked entry: $out"
    out="$(VERDIKTA_ASSUME_DOCKER_UIDS=host bash "$ROOT/lib/private-files.sh" apply "$P/cl" 2>&1)"; rc=$?
    [ "$rc" = "0" ] && grep -q "private (you and the Chainlink container)" <<<"$out" && ok || bad "apply: rc=$rc $out"
    bash "$ROOT/lib/private-files.sh" check "$P/cl" >/dev/null && ok || bad "check does not pass after apply"
else
    [ "$(mode "$P/cl/secrets.toml")" = "644" ] && ok || bad "no ACL possible here, and secrets.toml is $(mode "$P/cl/secrets.toml")"
    bash "$ROOT/lib/private-files.sh" check "$P/cl" >/dev/null && bad "check passes with a 0644 file" || ok
fi
bash "$ROOT/lib/private-files.sh" 2>/dev/null; [ "$?" = "2" ] && ok || bad "the tool without a command does not exit 2"

# The upgrade applies it to the node's own Chainlink directory (it reached fresh installs only),
# under the ERR trap, and repeats a fallback in its summary; install and setup say it as well.
U="$ROOT/bin/upgrade-arbiter.sh"
grep -qE '^source "\$INSTALLER_DIR/lib/private-files.sh"$' "$U" && ok || bad "upgrade-arbiter.sh does not source lib/private-files.sh"
block="$(awk '/^CREDENTIAL_FILES_NOTE=""$/{p=1} /^# This node.s API credentials, not whichever/{p=0} p{print}' "$U")"
[ -n "$block" ] && ok || bad "could not extract the upgrade's credential-file block"
progress=$(grep -nE '^UPGRADE_IN_PROGRESS=0$' "$U" | tail -1 | cut -d: -f1); at=$(grep -nE '^CREDENTIAL_FILES_NOTE=""$' "$U" | cut -d: -f1)
[ -n "$at" ] && [ "$at" -lt "$progress" ] && ok || bad "the credential-file block is not inside the upgrade"
grep -qE '^if \[ -n "\$\{CREDENTIAL_FILES_NOTE:-\}" \]; then$' "$U" && ok || bad "the upgrade's summary does not repeat the credential-file note"
upgrade_block() { # upgrade_block HOME [PATH] -> the block's output under the script's trap semantics
    HOME="$1" NETWORK_TYPE=testnet TARGET_DIR="/opt/node" VERDIKTA_ASSUME_DOCKER_UIDS=host bash -c '
        [ -n "$4" ] && PATH="$4"
        set -e
        trap "echo TRAP-FIRED; exit 9" ERR
        GREEN= YELLOW= RED= BLUE= NC=
        . "$1/lib/private-files.sh"
        eval "$2"
        echo "NOTE=[$CREDENTIAL_FILES_NOTE]"
        echo "REACHED-END"
    ' _ "$ROOT" "$block" "" "${2:-}" 2>&1
}
mkdir -p "$P/home/.chainlink-testnet"; ( umask 022; echo k > "$P/home/.chainlink-testnet/secrets.toml"; echo l > "$P/home/.chainlink-testnet/.api" )
mkdir "$P/tools"; for tool in bash chmod cat stat grep cut head basename dirname ls mktemp mv rm; do ln -s "$(command -v $tool)" "$P/tools/$tool"; done
out="$(upgrade_block "$P/home" "$P/tools")"    # no setfacl on this PATH: the fallback
grep -q "REACHED-END" <<<"$out" && ! grep -q "TRAP-FIRED" <<<"$out" && ok || bad "upgrade, no setfacl: the block ended the upgrade: $out"
grep -q "readable by EVERY user" <<<"$out" && grep -q "setfacl is not installed" <<<"$out" && ok || bad "upgrade, no setfacl: not said plainly: $out"
grep -q "bash /opt/node/installer/lib/private-files.sh apply" <<<"$out" && ok || bad "upgrade: the command names another copy of the tool: $out"
grep -q "^NOTE=\[WARNING" <<<"$out" && ok || bad "upgrade, no setfacl: nothing kept for the summary"
[ "$(mode "$P/home/.chainlink-testnet/.api")" = "644" ] && ok || bad "upgrade, no setfacl: .api is $(mode "$P/home/.chainlink-testnet/.api"): the container could not read it"
out="$(upgrade_block "$P/home")"
grep -q "REACHED-END" <<<"$out" && ! grep -q "TRAP-FIRED" <<<"$out" && ok || bad "upgrade: the block ended the upgrade: $out"
if [ "$(container_private_file_state "$P/home/.chainlink-testnet/secrets.toml")" = "private" ]; then
    [ "$(container_private_file_state "$P/home/.chainlink-testnet/.api")" = "private" ] && ok || bad "upgrade: .api was not made private"
    grep -q "^NOTE=\[\]$" <<<"$out" && grep -q "private to you and the Chainlink container" <<<"$out" && ok || bad "upgrade: private files, and a note all the same: $out"
else
    grep -q "^NOTE=\[WARNING" <<<"$out" && ok || bad "upgrade: files not private and nothing said: $out"
fi
out="$(upgrade_block "$P/no-home")"
grep -q "REACHED-END" <<<"$out" && grep -q "^NOTE=\[\]$" <<<"$out" && ok || bad "upgrade without a Chainlink directory: $out"
grep -qE '^CREDENTIAL_FILES_NOTE="\$\(report_container_private_files "\$CHAINLINK_DIR" ' "$ROOT/bin/setup-chainlink.sh" && ok || bad "setup-chainlink.sh does not report the credential files at its end"
grep -qE 'report_container_private_files "\$HOME/\.chainlink-\$\{NETWORK_TYPE\}"' "$ROOT/bin/install.sh" && ok || bad "install.sh's summary does not report the credential files"
rm -rf "$P"

# ── The credential files are 0600 under an ordinary umask ──
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/ai-node" "$T/external-adapter"
# An existing, world-readable config, as every install before this release has.
( umask 022; printf 'JUSTIFIER_MODEL=example:model\n' > "$T/ai-node/.env.local"; printf 'PORT=8080\n' > "$T/external-adapter/.env" )
[ "$(mode "$T/external-adapter/.env")" = "644" ] && ok || bad "fixture: .env should start 644, is $(mode "$T/external-adapter/.env")"
( umask 022; node "$ROOT/util/configure-service-auth.cjs" configure "$T" >/dev/null ) && ok || bad "configure-service-auth.cjs configure failed"
[ "$(mode "$T/ai-node/.env.local")" = "600" ] && ok || bad "ai-node/.env.local is $(mode "$T/ai-node/.env.local") under umask 022, not 600"
[ "$(mode "$T/external-adapter/.env")" = "600" ] && ok || bad "external-adapter/.env is $(mode "$T/external-adapter/.env") under umask 022, not 600"
grep -q '^JUSTIFIER_MODEL=example:model$' "$T/ai-node/.env.local" && grep -q '^PORT=8080$' "$T/external-adapter/.env" && ok || bad "the other settings were not kept"
( umask 022; cp "$REPO/chainlink-node/basicJobSpec" "$T/job.toml"; node "$ROOT/util/configure-service-auth.cjs" render-job "$T" "$T/job.toml" >/dev/null ) && ok || bad "render-job failed"
[ "$(mode "$T/job.toml")" = "600" ] && ok || bad "a rendered job is $(mode "$T/job.toml") under umask 022, not 600"
grep -q '{EA_API_TOKEN}' "$T/job.toml" && bad "the rendered job still has the placeholder" || ok
# The files the tool wrote are the only ones it made private: nothing else in the tree changed mode.
( umask 022; : > "$T/other" ); [ "$(mode "$T/other")" = "644" ] && ok || bad "an unrelated file is $(mode "$T/other")"

# The copies of the two env files and the installer's own credential files become private with them.
mkdir -p "$T/installer" "$T/chainlink-node"
( umask 022
  for f in ai-node/.env.local.bak ai-node/.env.local.bak.20260101-000000 external-adapter/.env.bak external-adapter/.env.backup \
           installer/.env installer/.api_keys installer/.postgres installer/.chainlink chainlink-node/info.txt \
           external-adapter/.env.example external-adapter/package.json; do printf 'KEY=secret\n' > "$T/$f"; done
  ln -s "$T/external-adapter/package.json" "$T/external-adapter/.env.bak.link"
  node "$ROOT/util/configure-service-auth.cjs" configure "$T" >/dev/null ) && ok || bad "configure failed with copies present"
for f in ai-node/.env.local.bak ai-node/.env.local.bak.20260101-000000 external-adapter/.env.bak external-adapter/.env.backup \
         installer/.env installer/.api_keys installer/.postgres installer/.chainlink chainlink-node/info.txt; do
    [ "$(mode "$T/$f")" = "600" ] && ok || bad "$f is $(mode "$T/$f") after configure, not 600"
done
for f in external-adapter/.env.example external-adapter/package.json; do
    [ "$(mode "$T/$f")" = "644" ] && ok || bad "$f is not a credential file and became $(mode "$T/$f")"
done

# setup-environment.sh's save_env_var: .env stays 0600 through a rewrite, with no world-readable copy.
SAVE_ENV_VAR="$(sed -n '/^    save_env_var() {$/,/^    }$/p' "$ROOT/bin/setup-environment.sh")"
[ -n "$SAVE_ENV_VAR" ] && ok || bad "save_env_var not found in setup-environment.sh"
eval "$SAVE_ENV_VAR"
( umask 022; printf 'PRIVATE_KEY="0xabc"\nBASE_SEPOLIA_RPC_URL="old"\n' > "$T/env"; chmod 600 "$T/env"
  save_env_var BASE_SEPOLIA_RPC_URL "https://rpc.example/v2/key?a=1&b=2" "$T/env" )
[ "$(mode "$T/env")" = "600" ] && ok || bad "save_env_var leaves .env at $(mode "$T/env") under umask 022 (the private key is in it)"
grep -q '^PRIVATE_KEY="0xabc"$' "$T/env" && grep -q '^BASE_SEPOLIA_RPC_URL="https://rpc.example/v2/key?a=1&b=2"$' "$T/env" && ok || bad "save_env_var lost a line"
[ "$(grep -c '^BASE_SEPOLIA_RPC_URL=' "$T/env")" = "1" ] && ok || bad "save_env_var kept the old value"
[ -z "$(find "$T" -maxdepth 1 -name 'env.*')" ] && ok || bad "save_env_var left a temporary copy: $(find "$T" -maxdepth 1 -name 'env.*')"
( umask 022; save_env_var NEW_VAR value "$T/env-new" ); [ "$(mode "$T/env-new")" = "600" ] && ok || bad "save_env_var creates .env at $(mode "$T/env-new")"
grep -q '"\${env_file}\.tmp"' <<<"$(grep -v '^[[:space:]]*#' <<<"$SAVE_ENV_VAR")" && bad "save_env_var writes through a fixed .tmp name again" || ok

# ── Nothing a script keeps in /tmp has a fixed or guessable name (review 2026-12-09, M13) ──
for f in "$ROOT"/bin/configure-node.sh "$ROOT"/bin/create-chainlink-job.sh; do
    code="$(grep -v '^[[:space:]]*#' "$f")"
    grep -nE '/tmp/(chainlink_cookies|job_spec_escaped|reauth_keys)' <<<"$code" >/dev/null && bad "$(basename "$f") uses a fixed name in /tmp: $(grep -nE '/tmp/(chainlink_cookies|job_spec_escaped|reauth_keys)' <<<"$code" | head -1)" || ok
    grep -qE '^PRIVATE_TMP="\$\(mktemp -d ' "$f" && ok || bad "$(basename "$f") has no mktemp -d directory"
    grep -qE "rm -rf \"\\\$PRIVATE_TMP\"" "$f" && grep -qE '^trap .* EXIT$' "$f" && ok || bad "$(basename "$f") does not remove its temporary directory on exit"
    grep -qE '\$\$' <<<"$code" && bad "$(basename "$f") builds a name from its pid" || ok
done
grep -qE 'TEMP_REAUTH_DIR="\$PRIVATE_TMP/' "$ROOT/bin/configure-node.sh" && ok || bad "the re-authorization copy (owner key, hardhat config) is not inside the private directory"
grep -qE -- '-d "\{\\"email\\"' "$ROOT/bin/create-chainlink-job.sh" && bad "create-chainlink-job.sh passes the login as a curl argument" || ok
# The keystore password is not copied into info.txt; .postgres and .chainlink are written private.
grep -qE '^Keystore Password: \$KEYSTORE_PASSWORD' "$ROOT/bin/setup-chainlink.sh" && bad "setup-chainlink.sh writes the keystore password to info.txt" || ok
grep -qE 'write_private_file "\$INFO_DIR/info.txt"' "$ROOT/bin/setup-chainlink.sh" && ok || bad "info.txt (the node's login) is not written private"
grep -qE 'write_private_file "\$INSTALLER_DIR/\.chainlink"' "$ROOT/bin/setup-chainlink.sh" && ok || bad ".chainlink (keystore password) is not written private"
grep -qE '^\( umask 077; echo "POSTGRES_PASSWORD=.* > "\$INSTALLER_DIR/\.postgres" \)$' "$ROOT/bin/setup-docker.sh" && ok || bad ".postgres is not written private"

# configure-node.sh makes each rendered job private itself as well, and never prints one.
grep -qE 'render-job .*"\$JOB_SPEC_FILE_ARBITER"' "$ROOT/bin/configure-node.sh" && grep -qE '^[[:space:]]*chmod 600 "\$JOB_SPEC_FILE_ARBITER"' "$ROOT/bin/configure-node.sh" && ok || bad "configure-node.sh does not render and chmod 600 each job file"
grep -qE 'temp_json="\$\(mktemp ' "$ROOT/bin/configure-node.sh" && ok || bad "configure-node.sh's JSON copy of a job is not a mktemp file (0600)"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
