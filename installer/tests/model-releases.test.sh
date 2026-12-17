#!/bin/bash
# Run the actual offer in each installer with a fake CLI. No paid calls or
# system state. Run under the upgrader's errexit and ERR trap semantics.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/site" "$tmp/config"
touch "$tmp/config/model-release.json"
cat > "$tmp/bin/node" <<'JS'
#!/bin/bash
echo "$*" >> "$TRACE"
case "$2" in
 preview) echo '0.400000 0.120000';;
 setup) exit "${FAIL:-0}";;
 *) exit 42;;
esac
JS
chmod +x "$tmp/bin/node"
export PATH="$tmp/bin:$PATH" TRACE="$tmp/trace"
export INSTALL_DIR="$tmp/site" TARGET_DIR="$tmp/site" CONFIG_DIR="$tmp/config" INSTALLER_DIR="$here"
run_offer() {
    : > "$TRACE"
    bash -c '
        set -e
        trap "echo ERROR-TRAP; exit 99" ERR
        source "$INSTALLER_DIR/lib/prompts.sh"
        source "$1"
        echo "reached restart with failure=$MODEL_SETUP_FAILED"
    ' _ "$tmp/offer" > "$tmp/result"
}
for script in install upgrade-arbiter; do
    awk '/^# Configure model releases before/{capture=1} /^# Ask if user wants to (re)?start /{if(capture) exit} capture' "$here/bin/$script.sh" > "$tmp/offer"
    grep -q configure_model_releases "$tmp/offer"
    VERDIKTA_UNATTENDED=1 run_offer </dev/null
    [ ! -s "$TRACE" ]
    printf '\n' | run_offer
    [ ! -s "$TRACE" ]
    printf 'y\n\n\n3.5\nn\n' | run_offer
    [ "$(wc -l < "$TRACE")" -eq 1 ]
    printf 'y\n\n\n3.5\ny\n' | run_offer
    grep -q 'setup .* 0.400000 3.5 0.120000' "$TRACE"
    VERDIKTA_UNATTENDED=1 VA_MODEL_UPDATES=y VA_MODEL_CAP_USD=1 VA_MODEL_DAILY_USD=2 VA_MODEL_PROBE_USD=3 FAIL=1 run_offer </dev/null
    grep -q 'setup .* 1 2 3' "$TRACE"
    grep -q 'reached restart with failure=1' "$tmp/result"
    mkdir -p "$INSTALL_DIR/model-policy"
    touch "$INSTALL_DIR/model-policy/profile.json"
    run_offer </dev/null
    grep -q 'operator.js setup$' "$TRACE"
    [ "$(wc -l < "$TRACE")" -eq 1 ]
    rm "$INSTALL_DIR/model-policy/profile.json"
done
echo 'Model release install and upgrade prompts passed.'
