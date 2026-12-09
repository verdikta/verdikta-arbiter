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
