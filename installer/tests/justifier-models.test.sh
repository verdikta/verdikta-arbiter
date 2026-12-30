#!/bin/bash
# The justifier model of a node: what a release offers (installer/util/justifier-models.json,
# read through justifier-models.py), how the installer chooses (installer/lib/justifier.sh),
# what an unattended run's answer may be (validate-answers.sh), what the tools say of a model
# its provider retired (update-justifier-model.sh, the doctor's ai.justifier_model), and
# justifier-check.sh, which asks the running AI Node one question.
#
# In December 2026 the installer's first menu entry and unattended default was
# gpt-5-nano-2025-08-07, a model OpenAI had retired: a node installed, registered and then
# failed every code-review claim at the justifier. RETIRED below is that model; no other
# model name is written in this file, so the list can change without it.
#
# The REAL scripts. The AI Node is a stand-in that answers POST /api/generate; no provider is
# called. That the offered models are the ones @verdikta/common names is
# code-runner/test/unit/justifierModels.test.js, where common is installed.
# Run: bash installer/tests/justifier-models.test.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOL="$ROOT/util/justifier-models.py"
LIST="$ROOT/util/justifier-models.json"
CHECK="$ROOT/util/justifier-check.sh"
RETIRED="OpenAI:gpt-5-nano-2025-08-07"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }
has()   { if printf '%s\n' "$2" | grep -q -- "$3"; then ok; else bad "$1: no [$3] in: $(printf '%s\n' "$2" | tail -12)"; fi; }
hasnt() { if printf '%s\n' "$2" | grep -q -- "$3"; then bad "$1: unexpected [$3] in: $(printf '%s\n' "$2" | grep -- "$3" | head -3)"; else ok; fi; }
is()    { if [ "$2" = "$3" ]; then ok; else bad "$1: expected [$3], got [$2]"; fi; }

T=$(cd "$(mktemp -d)" && pwd -P); trap 'kill "${STUB_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT

############################################
# The list and its reader
############################################
out=$(python3 "$TOOL" check 2>&1); is "the list is well-formed" "$?" "0"
menu=$(python3 "$TOOL" menu)
count=$(printf '%s\n' "$menu" | wc -l | tr -d ' ')
[ "$count" -ge 3 ] && ok || bad "the menu offers $count models"
is "choices are 1 to N in order" "$(printf '%s\n' "$menu" | cut -f1 | tr '\n' ' ')" "$(seq 1 "$count" | tr '\n' ' ')"
hasnt "the retired model is not offered" "$menu" "gpt-5-nano-2025-08-07"
is "the retired model is known as retired" "$(python3 "$TOOL" resolve "$RETIRED" | cut -f3)" "retired"
python3 "$TOOL" retired "$RETIRED" >/dev/null; is "retired: exit 0" "$?" "0"
use=$(python3 "$TOOL" retired "$RETIRED" | cut -f2)
is "its replacement is an offered model" "$(python3 "$TOOL" resolve "$use" | cut -f3)" "offered"
first=$(printf '%s\n' "$menu" | head -1 | cut -f2,3 | tr '\t' ':')
python3 "$TOOL" retired "$first" >/dev/null; is "an offered model is not retired: exit 1" "$?" "1"

# The default follows the keys: the first model one of them serves, a local one with none.
pick() { python3 "$TOOL" resolve "$(python3 "$TOOL" default "$@")" | cut -f1; }
is "an OpenAI key: an OpenAI model" "$(pick VA_OPENAI_API_KEY)" "OpenAI"
is "an OpenRouter key alone: the first model" "$(python3 "$TOOL" default VA_OPENROUTER_API_KEY)" "1"
is "an Anthropic key alone: an Anthropic model" "$(pick VA_ANTHROPIC_API_KEY)" "Anthropic"
is "a Hyperbolic key alone: a Hyperbolic model" "$(pick VA_HYPERBOLIC_API_KEY)" "Hyperbolic"
is "an xAI key alone: an xAI model" "$(pick VA_XAI_API_KEY)" "xAI"
is "no key: a local model" "$(pick)" "Ollama"
for keys in "VA_OPENAI_API_KEY" "VA_OPENROUTER_API_KEY" "VA_ANTHROPIC_API_KEY" ""; do
    # shellcheck disable=SC2086
    d=$(python3 "$TOOL" resolve "$(python3 "$TOOL" default $keys)" | cut -f3)
    is "the default for [$keys] is an offered model" "$d" "offered"
done

# A choice, or Provider:model: the provider normalised, the model name plain.
is "a choice" "$(python3 "$TOOL" resolve 1 | cut -f1,2 | tr '\t' ':')" "$first"
is "a provider in any case" "$(python3 "$TOOL" resolve "$(printf '%s' "$first" | tr '[:upper:]' '[:lower:]' | sed 's/:.*//'):${first#*:}" | cut -f1,2 | tr '\t' ':')" "$first"
is "a model that is not listed is the operator's own" "$(python3 "$TOOL" resolve 'Hyperbolic:Some/Model-1.5' | tr '\t' '|')" "Hyperbolic|Some/Model-1.5|unlisted"
is "an Ollama model keeps its tag" "$(python3 "$TOOL" resolve 'ollama:some-model:8b' | tr '\t' '|')" "Ollama|some-model:8b|unlisted"
for bad_value in "$((count + 1))" "0" "Nobody:model" "OpenAI:" ":model" "OpenAI:a b" 'OpenAI:a"b' 'OpenAI:a$(id)' "OpenAI:a;b" "plain"; do
    python3 "$TOOL" resolve "$bad_value" >/dev/null 2>&1; is "refused: [$bad_value]" "$?" "2"
done
out=$(python3 "$TOOL" resolve "$(printf 'OpenAI:a\nb')" 2>&1); is "a line break in a name is refused" "$?" "2"
[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] && ok || bad "the refusal is more than one line: $out"

# A list this script cannot vouch for is not half-read.
badlist() { printf '%s' "$1" > "$T/bad.json"; python3 "$TOOL" --file "$T/bad.json" check >/dev/null 2>&1; echo $?; }
is "not JSON" "$(badlist 'nope')" "2"
is "another schema" "$(badlist '{"schema":"x","models":[]}')" "2"
is "no model" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[]}')" "2"
is "a provider it does not route" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"Elsewhere","model":"m","anyOf":["VA_X_API_KEY"]}]}')" "2"
is "a model name with a quote" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"OpenAI","model":"m\"x","anyOf":["VA_OPENAI_API_KEY"]}]}')" "2"
is "choices out of order" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":2,"provider":"OpenAI","model":"m","anyOf":["VA_OPENAI_API_KEY"]}]}')" "2"
is "a model offered and retired at once" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"OpenAI","model":"m","anyOf":["VA_OPENAI_API_KEY"]}],"retired":[{"provider":"OpenAI","model":"m"}]}')" "2"
is "a replacement that is not offered" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"OpenAI","model":"m","anyOf":["VA_OPENAI_API_KEY"]}],"retired":[{"provider":"OpenAI","model":"old","use":"OpenAI:gone"}]}')" "2"
is "a cloud model that needs no key" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"OpenAI","model":"m","anyOf":[]}]}')" "2"
is "a well-formed one" "$(badlist '{"schema":"verdikta.justifier-models/1","models":[{"choice":1,"provider":"OpenAI","model":"m","anyOf":["VA_OPENAI_API_KEY"]}]}')" "0"

############################################
# The installer's question (installer/lib/justifier.sh)
############################################
# choose ANSWER KEY=VALUE...: the unattended question; prints "Provider:model" as its last line.
choose() {
    local answer="$1"; shift
    env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 ${answer:+VA_JUSTIFICATION_MODEL="$answer"} "$@" bash -c "
        source '$ROOT/lib/prompts.sh'; source '$ROOT/lib/justifier.sh'
        choose_justifier_model '$TOOL' || exit 9
        echo \"\$JUSTIFICATION_MODEL_PROVIDER:\$JUSTIFICATION_MODEL_NAME\"" 2>&1
}
out=$(choose "" OPENAI_API_KEY=k); is "no answer, an OpenAI key: ends well" "$?" "0"
is "no answer, an OpenAI key: the first model" "$(printf '%s\n' "$out" | tail -1)" "$first"
hasnt "the unattended default is not the retired model" "$out" "Selected: .*gpt-5-nano-2025-08-07"
has "the menu is shown" "$out" "  1) ${first#*:} (${first%%:*})"
out=$(choose "" ANTHROPIC_API_KEY=k)
has "an Anthropic key alone: an Anthropic model" "$(printf '%s\n' "$out" | tail -1)" "^Anthropic:"
has "a model without its key says so in the menu" "$out" "(needs a OpenAI or OpenRouter API key)"
out=$(choose "")
has "no key: a local model" "$(printf '%s\n' "$out" | tail -1)" "^Ollama:"
out=$(choose 2 OPENAI_API_KEY=k)
is "a choice number" "$(printf '%s\n' "$out" | tail -1)" "$(python3 "$TOOL" resolve 2 | cut -f1,2 | tr '\t' ':')"
out=$(choose "anthropic:some-model-9" ANTHROPIC_API_KEY=k)
is "Provider:model that is not listed" "$(printf '%s\n' "$out" | tail -1)" "Anthropic:some-model-9"
has "and says nothing vouches for it" "$out" "not in this release's list"
out=$(choose "OpenAI:${first#*:}")
has "a model with no key for it: a warning, not a promise of a fallback" "$out" "Without one the justifier cannot be called"
hasnt "no promise of a fallback" "$out" "fall back"
out=$(choose "$RETIRED" OPENAI_API_KEY=k); rc=$?
is "the retired model as an answer: the run stops (65)" "$rc" "65"
has "the retired model as an answer: why" "$out" "was retired by its provider"
out=$(choose "$((count + 1))" OPENAI_API_KEY=k); is "a choice that is not there: the run stops (65)" "$?" "65"
# The list cannot be read: the installer stops, it does not fall back to a name of its own.
out=$(env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 bash -c "source '$ROOT/lib/prompts.sh'; source '$ROOT/lib/justifier.sh'; choose_justifier_model '$T/nowhere.py'; echo rc=\$?" 2>&1)
has "no list: the chooser fails" "$out" "rc=1"
# A node configured by install-ai-node.sh alone takes the same default.
out=$(env -i PATH="$PATH" HOME="$T" ANTHROPIC_API_KEY=k bash -c "source '$ROOT/lib/justifier.sh'; justifier_default '$TOOL'" | tr '\t' ':')
has "justifier_default follows the keys" "$out" "^Anthropic:"
for f in bin/setup-environment.sh bin/install-ai-node.sh; do
    grep -q 'lib/justifier.sh' "$ROOT/$f" && ok || bad "$f does not use installer/lib/justifier.sh"
done
# No script writes a model name of its own as a default again.
named=$(grep -nE '(JUSTIFIER_MODEL|JUSTIFICATION_MODEL_NAME)="?[A-Za-z]+:?[a-z0-9]' "$ROOT/bin/"*.sh "$ROOT/util/"*.sh "$ROOT/lib/"*.sh | grep -v '\$' || true)
[ -z "$named" ] && ok || bad "a model name is written into a script: $named"
# (The one line left is update-justifier-model.sh's copy of the AI Node's OpenRouter name table.)
REPO="$(cd "$ROOT/.." && pwd)"
leftover=$(grep -rn 'gpt-5-nano-2025-08-07' "$ROOT/bin" "$ROOT/util" "$ROOT/lib" "$ROOT/config" "$REPO/ai-node/.env.local.example" "$REPO/ai-node/MIGRATION.md" | grep -v 'util/justifier-models\.\(json\|py\):' | grep -v 'EFFECTIVE="openai/gpt-5-nano"' || true)
[ -z "$leftover" ] && ok || bad "the retired model is still named: $leftover"
# Whatever an example or template file of the repository sets as the justifier is a model this
# release offers (review 2026-12-30: ai-node/.env.local.example still named the retired one, and
# the search above looked in the installer's folders only).
examples=$(cd "$REPO" && { git ls-files 2>/dev/null || find . -type f; } | grep -E '(^|/)[^/]*\.example$|(^|/)\.env[^/]*\.(example|sample|template)$' | grep -v node_modules || true)
[ -n "$examples" ] && ok || bad "no example file was found to check"
seen=0
while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$REPO/$f" ] || continue
    while IFS= read -r value; do
        [ -n "$value" ] || continue
        seen=$((seen + 1))
        is "$f: JUSTIFIER_MODEL=$value is a model this release offers" "$(python3 "$TOOL" resolve "$value" 2>&1 | cut -f3)" "offered"
    done < <(grep -E '^[[:space:]]*#?[[:space:]]*JUSTIFIER_MODEL=' "$REPO/$f" | sed -E 's/^[^=]*=//; s/["'"'"']//g; s/[[:space:]].*$//')
done <<< "$examples"
[ "$seen" -ge 1 ] && ok || bad "no example file sets JUSTIFIER_MODEL: this check looked at nothing"

############################################
# The answer of an unattended run (validate-answers.sh)
############################################
va() { env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 "$@" bash "$ROOT/bin/validate-answers.sh" install 2>&1 | grep -i 'JUSTIFICATION' || true; }
hasnt "a choice passes" "$(va VA_JUSTIFICATION_MODEL=1)" "✗"
is "Provider:model passes" "$(va "VA_JUSTIFICATION_MODEL=$first")" ""
is "an unlisted Provider:model passes" "$(va 'VA_JUSTIFICATION_MODEL=Hyperbolic:Some/Model')" ""
has "the retired model is refused before anything is installed" "$(va "VA_JUSTIFICATION_MODEL=$RETIRED")" "names a model its provider has retired"
has "a choice that is not there is refused" "$(va "VA_JUSTIFICATION_MODEL=$((count + 1))")" "is not a choice of this release"
has "an unknown provider is refused" "$(va 'VA_JUSTIFICATION_MODEL=Nobody:m')" "the provider must be one of"
# The refusal says exactly what to change: an answers file written for an earlier release can
# name the retired model, and this is where its run ends.
has "retired: the model to set in its place" "$(va "VA_JUSTIFICATION_MODEL=$RETIRED")" "Set VA_JUSTIFICATION_MODEL=\"$use\" (what this release offers in its place), or leave VA_JUSTIFICATION_MODEL out"
# A number is a position in this release's list, which is not the earlier release's: what it
# stands for now is said, and the run goes on (the numbers 1 to 5, 7 and 8 changed in 2026-12).
out=$(env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 VA_JUSTIFICATION_MODEL=1 bash "$ROOT/bin/validate-answers.sh" install 2>&1)
has "a number: what it is in this release" "$out" "^Note: VA_JUSTIFICATION_MODEL=1 is $first in this release"
has "a number: how to pin the model" "$out" "write VA_JUSTIFICATION_MODEL=\"$first\" to keep that model whatever the release"
hasnt "a number is not a problem" "$out" "✗ VA_JUSTIFICATION_MODEL"
out=$(env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 "VA_JUSTIFICATION_MODEL=$first" bash "$ROOT/bin/validate-answers.sh" install 2>&1)
hasnt "a name gets no such note" "$out" "^Note: VA_JUSTIFICATION_MODEL"
vu() { env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 "$@" bash "$ROOT/bin/validate-answers.sh" upgrade 2>&1 | grep -i 'JUSTIFIER' || true; }
has "the upgrade's answer too" "$(vu VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$RETIRED")" "names a model its provider has retired"
has "the upgrade's answer: the two ways out" "$(vu VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$RETIRED")" "Set VA_JUSTIFIER_MODEL=\"$use\" (what this release offers in its place), or set VA_UPGRADE_UPDATE_JUSTIFIER=n to upgrade with the model the node has"
env -i PATH="$PATH" HOME="$T" VERDIKTA_UNATTENDED=1 VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$RETIRED" bash "$ROOT/bin/validate-answers.sh" upgrade >/dev/null 2>&1
is "the upgrade's answer: the run ends before it starts (exit 65)" "$?" "65"
is "the upgrade: an offered model passes" "$(vu VA_UPGRADE_UPDATE_JUSTIFIER=y "VA_JUSTIFIER_MODEL=$first")" ""

############################################
# A node that has the retired model
############################################
N="$T/node"; mkdir -p "$N/ai-node" "$N/installer/util" "$N/installer/lib"
cp "$TOOL" "$LIST" "$N/"; cp "$ROOT/lib/"*.sh "$N/installer/lib/"
TOKEN=abcdefghijklmnopqrstuvwxyzABCDEF0123456789
printf 'JUSTIFIER_MODEL=%s\nAI_NODE_API_TOKEN=%s\nOPENAI_API_KEY=k\n' "$RETIRED" "$TOKEN" > "$N/ai-node/.env.local"
# As the installer writes it: every provider's line, empty where no key was given.
printf 'OPENAI_API_KEY="k"\nANTHROPIC_API_KEY=""\nHYPERBOLIC_API_KEY=""\nXAI_API_KEY=""\nOPENROUTER_API_KEY=""\n' > "$N/installer/.api_keys"

# update-justifier-model.sh refuses to set it, and sets an offered one. (Standard input is closed:
# the tool asks at a terminal when it is given no model, and a broken list must fail here, not wait.)
out=$(bash "$ROOT/util/update-justifier-model.sh" --install-dir "$N" --dry-run --model "$RETIRED" </dev/null 2>&1); rc=$?
is "the tool refuses the retired model" "$rc" "1"
has "the tool says why" "$out" "was retired by its provider"
has "the tool names the replacement" "$out" "$use"
out=$(bash "$ROOT/util/update-justifier-model.sh" --install-dir "$N" --dry-run --model "$first" </dev/null 2>&1); rc=$?
is "the tool takes an offered model" "$rc" "0"
out=$(printf '\n' | bash "$ROOT/util/update-justifier-model.sh" --install-dir "$N" --dry-run 2>&1)
has "the tool lists what this release offers" "$out" "$first"

# The tool writes every place the installer reads the choice from, not the AI Node's file alone.
# 2026-12-29: a node's justifier was changed with this tool, and the checkout's ai-node/.env.local
# and installer/.env in both places still named the retired model; install.sh
# --resume-registration would have copied it back over the node's.
H="$T/home"; IN="$H/verdikta-arbiter-node"; CO="$H/verdikta-arbiter"
mkdir -p "$IN/ai-node" "$IN/installer" "$CO/ai-node" "$CO/installer"
cp "$TOOL" "$LIST" "$IN/"
for d in "$IN" "$CO"; do
    printf 'JUSTIFIER_MODEL=%s\nOPENAI_API_KEY=k\nLOG_LEVEL=info\n' "$RETIRED" > "$d/ai-node/.env.local"
    printf 'DEPLOYMENT_NETWORK="base_sepolia"\nJUSTIFICATION_MODEL_PROVIDER="OpenAI"\nJUSTIFICATION_MODEL_NAME="%s"\nNETWORK_TYPE="testnet"\n' "${RETIRED#*:}" > "$d/installer/.env"
    chmod 600 "$d/installer/.env" "$d/ai-node/.env.local"
done
printf 'OPENAI_API_KEY="k"\nANTHROPIC_API_KEY=""\nHYPERBOLIC_API_KEY=""\nXAI_API_KEY=""\nOPENROUTER_API_KEY=""\n' > "$IN/installer/.api_keys"
tool() { env -i PATH="$PATH" HOME="$H" bash "$ROOT/util/update-justifier-model.sh" --install-dir "$IN" --no-restart "$@" </dev/null 2>&1; }
out=$(tool --dry-run --model "$first")
has "dry run: names the AI Node's file" "$out" "$IN/ai-node/.env.local: JUSTIFIER_MODEL: replace"
has "dry run: names the install's record" "$out" "$IN/installer/.env: JUSTIFICATION_MODEL_PROVIDER"
has "dry run: names the checkout's record" "$out" "$CO/installer/.env: JUSTIFICATION_MODEL_PROVIDER"
has "dry run: names the checkout's copy" "$out" "$CO/ai-node/.env.local: JUSTIFIER_MODEL="
has "dry run: changes nothing" "$(cat "$IN/ai-node/.env.local" "$CO/installer/.env")" "${RETIRED#*:}"
out=$(tool --model "$first"); is "the tool ends well" "$?" "0"
for f in "$IN/ai-node/.env.local" "$CO/ai-node/.env.local"; do
    is "written: $f" "$(grep '^JUSTIFIER_MODEL=' "$f")" "JUSTIFIER_MODEL=$first"
    has "the rest of $f is kept" "$(cat "$f")" "^LOG_LEVEL=info$"
done
for f in "$IN/installer/.env" "$CO/installer/.env"; do
    is "written: $f provider" "$(grep '^JUSTIFICATION_MODEL_PROVIDER=' "$f")" "JUSTIFICATION_MODEL_PROVIDER=\"${first%%:*}\""
    is "written: $f model" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$f")" "JUSTIFICATION_MODEL_NAME=\"${first#*:}\""
    has "the rest of $f is kept" "$(cat "$f")" '^NETWORK_TYPE="testnet"$'
    is "$f keeps its mode" "$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")" "600"
done
left=$(grep -rl "${RETIRED#*:}" "$IN/ai-node/.env.local" "$IN/installer/.env" "$CO/ai-node/.env.local" "$CO/installer/.env" || true)
is "the old model is named in none of them" "$left" ""
# What install-ai-node.sh would apply from the record is the new model.
is "the record reads back as the new model" "$(bash -c ". '$CO/installer/.env'; echo \"\$JUSTIFICATION_MODEL_PROVIDER:\$JUSTIFICATION_MODEL_NAME\"")" "$first"
# A model name with a slash, as the Hyperbolic ones have, is written whole.
out=$(env -i PATH="$PATH" HOME="$H" HYPERBOLIC_API_KEY= bash -c "sed -i.b 's/^HYPERBOLIC_API_KEY=.*/HYPERBOLIC_API_KEY=\"k\"/' '$IN/installer/.api_keys'; bash '$ROOT/util/update-justifier-model.sh' --install-dir '$IN' --no-restart --model 'Hyperbolic:Org/Some-Model-1.5'" </dev/null 2>&1)
is "a slash in the name: the record" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$CO/installer/.env")" 'JUSTIFICATION_MODEL_NAME="Org/Some-Model-1.5"'
is "a slash in the name: the AI Node's file" "$(grep '^JUSTIFIER_MODEL=' "$IN/ai-node/.env.local")" "JUSTIFIER_MODEL=Hyperbolic:Org/Some-Model-1.5"
# No checkout to be found: the node's own two files are written, and the tool says there was nothing else.
rm -rf "$CO"
out=$(tool --model "$first")
has "no checkout: said" "$out" "no checkout found"
is "no checkout: the install's record is written" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$IN/installer/.env")" "JUSTIFICATION_MODEL_NAME=\"${first#*:}\""
# A directory of that name outside HOME, or without an installer env of its own, is not written to.
mkdir -p "$T/elsewhere/verdikta-arbiter-node/ai-node" "$T/elsewhere/verdikta-arbiter-node/installer" "$T/elsewhere/verdikta-arbiter/installer"
cp "$TOOL" "$LIST" "$T/elsewhere/verdikta-arbiter-node/"; cp "$IN/installer/.api_keys" "$T/elsewhere/verdikta-arbiter-node/installer/"
printf 'JUSTIFIER_MODEL=%s\n' "$RETIRED" > "$T/elsewhere/verdikta-arbiter-node/ai-node/.env.local"
printf 'DEPLOYMENT_NETWORK="base_sepolia"\nJUSTIFICATION_MODEL_NAME="untouched"\n' > "$T/elsewhere/verdikta-arbiter/installer/.env"
env -i PATH="$PATH" HOME="$H" bash "$ROOT/util/update-justifier-model.sh" --install-dir "$T/elsewhere/verdikta-arbiter-node" --no-restart --model "$first" </dev/null >/dev/null 2>&1
is "a checkout outside HOME is left alone" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$T/elsewhere/verdikta-arbiter/installer/.env")" 'JUSTIFICATION_MODEL_NAME="untouched"'

# A model name is written into files the installer reads as shell (installer/.env), so it is held
# to the characters model names have before anything is written. Review 2026-12-30: it was only
# tested for being empty, and JUSTIFICATION_MODEL_NAME="$(...)" runs at the next `source`.
mkdir -p "$CO/ai-node" "$CO/installer"
printf 'JUSTIFIER_MODEL=%s\n' "$first" > "$CO/ai-node/.env.local"
printf 'DEPLOYMENT_NETWORK="base_sepolia"\nPRIVATE_KEY="stand-in-for-a-key"\nJUSTIFICATION_MODEL_PROVIDER="%s"\nJUSTIFICATION_MODEL_NAME="%s"\n' "${first%%:*}" "${first#*:}" > "$CO/installer/.env"
printf 'DEPLOYMENT_NETWORK="base_sepolia"\nPRIVATE_KEY="stand-in-for-a-key"\nJUSTIFICATION_MODEL_PROVIDER="%s"\nJUSTIFICATION_MODEL_NAME="%s"\n' "${first%%:*}" "${first#*:}" > "$IN/installer/.env"
chmod 600 "$CO/installer/.env" "$IN/installer/.env"
sums() { cat "$IN/ai-node/.env.local" "$IN/installer/.env" "$CO/ai-node/.env.local" "$CO/installer/.env" | cksum; }
before=$(sums)
for name in 'x$(touch '"$T"'/RAN-1)' 'x`touch '"$T"'/RAN-2`' 'a b' 'a;touch '"$T"'/RAN-3' 'a"b' "a'b" 'a\b' '-x' "$(printf 'y%.0s' $(seq 1 101))"; do
    out=$(tool --model "OpenAI:$name"); rc=$?
    is "a name that is not a model name is refused: [$name]" "$rc" "1"
    has "it says which characters a name may hold: [$name]" "$out" "may hold letters, digits and \. _ : / - only"
done
is "nothing was written for any of them" "$(sums)" "$before"
[ -z "$(ls "$T" | grep '^RAN-' || true)" ] && ok || bad "a command inside a model name was run"
# ... and the files still read as shell without running anything.
( . "$IN/installer/.env" && . "$CO/installer/.env" ) >/dev/null 2>&1 && ok || bad "an installer env file no longer reads as shell"
# The names real models have still pass: a slash, a colon and a tag, dots, a date.
for name in 'Org/Some-Model-1.5' 'gpt-5.6-terra' 'model-2026-01-02'; do
    out=$(tool --dry-run --model "Hyperbolic:$name" 2>&1); hasnt "a real name passes the rule: [$name]" "$out" "may hold letters"
done
# The write goes through a temporary file in the same folder and a rename: the mode is kept, no
# temporary file is left, and a folder that takes no new file (as a full disk would refuse the
# write) leaves the file whole. Before, the file was opened for writing in place: emptied first.
chmod 644 "$CO/ai-node/.env.local"   # a file that is not private keeps the mode it has, too
out=$(tool --model "$first"); is "a write: ends well" "$?" "0"
is "a write: a file of another mode keeps it" "$(stat -c '%a' "$CO/ai-node/.env.local" 2>/dev/null || stat -f '%Lp' "$CO/ai-node/.env.local")" "644"
for f in "$IN/installer/.env" "$CO/installer/.env"; do
    is "a write: $f keeps its mode" "$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f")" "600"
    has "a write: the rest of $f is there" "$(cat "$f")" '^PRIVATE_KEY="stand-in-for-a-key"$'
done
[ -z "$(find "$IN" "$CO" -name '.*.env*.*' ! -name '*.bak.*' ! -name '.env.local' ! -name '.env' ! -name '.api_keys*' 2>/dev/null)" ] && ok || bad "a temporary file was left: $(find "$IN" "$CO" -name '.*.env*.*' ! -name '*.bak.*')"
grep -q 'os.replace(tmp, path)' "$ROOT/util/update-justifier-model.sh" && ! grep -Eq 'open\(path, *"w"\)' "$ROOT/util/update-justifier-model.sh" && ok || bad "the tool writes an env file in place"
if [ "$(id -u)" != "0" ]; then
    second=$(printf '%s\n' "$menu" | sed -n 2p | cut -f2,3 | tr '\t' ':')
    chmod 500 "$IN/installer"
    out=$(tool --model "$second"); rc=$?
    chmod 700 "$IN/installer"
    has "a folder that takes no new file: said" "$out" "could not update $IN/installer/.env"
    has "a folder that takes no new file: the file is whole" "$(cat "$IN/installer/.env")" '^PRIVATE_KEY="stand-in-for-a-key"$'
    is "a folder that takes no new file: the old value stays in that file" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$IN/installer/.env")" "JUSTIFICATION_MODEL_NAME=\"${first#*:}\""
    # The AI Node's own file cannot be written: nothing at all is changed, and the tool fails.
    out=$(tool --model "$first" >/dev/null 2>&1; chmod 500 "$IN/ai-node"; tool --model "$second"; echo "rc=$?"; chmod 700 "$IN/ai-node")
    has "the AI Node's file cannot be written: exit 1" "$out" "rc=1"
    has "the AI Node's file cannot be written: said" "$out" "could not write $IN/ai-node/.env.local"
    is "the AI Node's file cannot be written: it is as it was" "$(grep '^JUSTIFIER_MODEL=' "$IN/ai-node/.env.local")" "JUSTIFIER_MODEL=$first"
    is "the AI Node's file cannot be written: no other copy was changed" "$(grep '^JUSTIFICATION_MODEL_NAME=' "$CO/installer/.env")" "JUSTIFICATION_MODEL_NAME=\"${first#*:}\""
fi
# The list the tool goes by is the one beside it: an upgrade runs the new release's tool against
# an install whose own list is older and does not know what was retired since.
OLDL="$T/oldlist/verdikta-arbiter-node"; mkdir -p "$OLDL/ai-node" "$OLDL/installer"
cp "$TOOL" "$OLDL/"; python3 - "$LIST" "$OLDL/justifier-models.json" <<'PY'
import json, sys
listing = json.load(open(sys.argv[1]))
listing["retired"] = []
json.dump(listing, open(sys.argv[2], "w"))
PY
printf 'JUSTIFIER_MODEL=%s\n' "$first" > "$OLDL/ai-node/.env.local"; cp "$IN/installer/.api_keys" "$OLDL/installer/"
out=$(env -i PATH="$PATH" HOME="$T/oldlist" bash "$ROOT/util/update-justifier-model.sh" --install-dir "$OLDL" --no-restart --model "$RETIRED" </dev/null 2>&1); rc=$?
is "the release's own list decides, not the install's older one" "$rc" "1"
has "the release's own list: said" "$out" "was retired by its provider"

# The doctor's ai.justifier_model: FAIL, with the command. Its real code, a stub emit.
DOCTOR="$ROOT/util/arbiter-doctor.sh"
fn=$(awk '/^_justifier_retired\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$DOCTOR")
[ -n "$fn" ] && ok || bad "could not extract _justifier_retired from $DOCTOR"
block=$(awk '/^    # JUSTIFIER_MODEL sanity\./{p=1} p{print} p&&/^    fi$/{exit}' "$DOCTOR")
[ -n "$block" ] && ok || bad "could not extract the doctor's justifier block"
doctor() { INSTALL_DIR="$1" bash -c 'emit() { printf "%s\t%s\t%s\t%s\n" "$@"; }; curl() { return 7; }; eval "$1"; f() { '"$block"'
}; f' _ "$fn" 2>&1; }
out=$(doctor "$N")
has "doctor: a retired justifier is a FAIL" "$out" "^FAIL	ai.justifier_model	JUSTIFIER_MODEL=$RETIRED was retired by its provider"
has "doctor: the hint is the command with the replacement" "$out" "update-justifier-model.sh --model \"$use\""
printf 'JUSTIFIER_MODEL=%s\nAI_NODE_API_TOKEN=%s\n' "$first" "$TOKEN" > "$N/ai-node/.env.local"
out=$(doctor "$N")
has "doctor: an offered justifier passes, and names the check that asks the provider" "$out" "^PASS	ai.justifier_model	JUSTIFIER_MODEL=$first .*justifier-check.sh"
# An install older than the list: no finding from a file that is not there.
O="$T/old"; mkdir -p "$O/ai-node"; printf 'JUSTIFIER_MODEL=%s\n' "$RETIRED" > "$O/ai-node/.env.local"
out=$(doctor "$O")
has "doctor: without the list the model is judged as before" "$out" "^PASS	ai.justifier_model"
# The doctor still calls no model for this.
printf '%s\n' "$fn" "$block" | grep -Eq 'api/generate|justifier-check.sh"? *(--|$)' && bad "the doctor's justifier check calls a model" || ok

# The read-only doctor that is copied to a node (remote-doctor.sh) has the same rule: until
# 2026-12-30 it passed a retired model.
printf 'JUSTIFIER_MODEL=%s\nAI_NODE_API_TOKEN=%s\n' "$RETIRED" "$TOKEN" > "$N/ai-node/.env.local"
RDOCTOR="$ROOT/util/remote-doctor.sh"
rfn=$(awk '/^_justifier_retired\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$RDOCTOR")
[ -n "$rfn" ] && ok || bad "could not extract _justifier_retired from $RDOCTOR"
rblock=$(awk '/^    # JUSTIFIER_MODEL sanity\./{p=1} p{print} p&&/^    fi$/{exit}' "$RDOCTOR")
[ -n "$rblock" ] && ok || bad "could not extract the remote doctor's justifier block"
rdoctor() { INSTALL_DIR="$1" bash -c 'emit() { printf "%s\t%s\t%s\t%s\n" "$@"; }; curl() { return 7; }; eval "$1"; f() { '"$rblock"'
}; f' _ "$rfn" 2>&1; }
out=$(rdoctor "$N")
has "remote doctor: a retired justifier is a FAIL" "$out" "^FAIL	ai.justifier_model	JUSTIFIER_MODEL=$RETIRED was retired by its provider"
has "remote doctor: the hint is the command with the replacement" "$out" "update-justifier-model.sh --model \"$use\""
printf 'JUSTIFIER_MODEL=%s\nAI_NODE_API_TOKEN=%s\n' "$first" "$TOKEN" > "$N/ai-node/.env.local"
has "remote doctor: an offered justifier passes" "$(rdoctor "$N")" "^PASS	ai.justifier_model	JUSTIFIER_MODEL=$first "
printf 'JUSTIFIER_MODEL=%s\n' "$RETIRED" > "$N/ai-node/.env.local"

# What an upgrade says and does about the justifier is installer/tests/upgrade-justifier.test.sh,
# which runs the real upgrade-arbiter.sh, unattended, from its first line. (This file used to run
# the upgrade's justifier lines by themselves, cut out with awk: they passed, and no upgrade that
# was not answered "yes, review my API keys" ever reached them. Review, 2026-12-30.)

############################################
# justifier-check.sh: one question to the AI Node
############################################
# The stand-in AI Node: POST /api/generate answers by the model it is asked for, and counts.
PORT_FILE="$T/port"; HITS="$T/hits"; : > "$HITS"
python3 - "$PORT_FILE" "$HITS" "$TOKEN" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port_file, hits, token = sys.argv[1:4]
SECRET = "sk-proj-SECRETSECRETSECRETSECRET"
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", "0"))).decode("utf-8", "replace")
        with open(hits, "a") as handle: handle.write(self.path + "\n")
        def send(status, payload):
            data = json.dumps(payload).encode()
            self.send_response(status); self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data))); self.end_headers(); self.wfile.write(data)
        if self.headers.get("authorization") != "Bearer " + token:
            return send(401, {"error": "Unauthorized"})
        if "served-model" in body: return send(200, {"result": "OK"})
        if "empty-model" in body: return send(200, {"result": "  "})
        if "gone-model" in body: return send(500, {"error": "404 The model `gone-model` does not exist or you do not have access to it. key " + SECRET})
        if "refused-key-model" in body: return send(500, {"error": "401 Incorrect API key provided: " + SECRET})
        if "router-key-model" in body: return send(500, {"error": "OpenRouter API error: User not found. " + SECRET})
        if "quota-model" in body: return send(500, {"error": "429 You exceeded your current quota " + SECRET})
        return send(500, {"error": "something else entirely " + SECRET})
server = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as handle: handle.write(str(server.server_address[1]))
server.serve_forever()
PY
STUB_PID=$!
disown "$STUB_PID" 2>/dev/null || true
for _ in $(seq 1 50); do [ -s "$PORT_FILE" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$PORT_FILE")"
ask() { # ask MODEL [justifier-check.sh arguments]
    local model="$1"; shift
    printf 'JUSTIFIER_MODEL=%s\nAI_NODE_API_TOKEN=%s\n' "$model" "$TOKEN" > "$N/ai-node/.env.local"
    VERDIKTA_AI_NODE_URL="$URL" bash "$CHECK" --install-dir "$N" --timeout 10 "$@" 2>&1
}
out=$(ask "OpenAI:served-model"); is "the provider answers: exit 0" "$?" "0"
has "the provider answers: PASS" "$out" "^JUSTIFIER PASS  OpenAI:served-model  the provider answered"
out=$(ask "OpenAI:gone-model"); is "a model the provider does not serve: exit 1" "$?" "1"
has "a model the provider does not serve: FAIL, in this script's words" "$out" "^JUSTIFIER FAIL  OpenAI:gone-model  the provider does not serve this model"
hasnt "the provider's message is not printed" "$out" "SECRETSECRET"
hasnt "nor any of its words" "$out" "does not exist or you do not have access"
out=$(ask "OpenAI:refused-key-model"); has "a refused key" "$out" "^JUSTIFIER FAIL  .*the provider refused the key"
hasnt "a refused key: the key is not printed" "$out" "SECRETSECRET"
out=$(ask "OpenAI:router-key-model"); has "OpenRouter's words for a key it does not know" "$out" "the provider refused the key"
out=$(ask "OpenAI:quota-model"); has "quota" "$out" "the provider refused for quota, rate or billing"
out=$(ask "OpenAI:other-model"); is "any other error: exit 1" "$?" "1"
has "any other error: where to look" "$out" "HTTP 500 from the AI Node"
hasnt "any other error: no provider text" "$out" "SECRETSECRET\|something else entirely"
out=$(ask "OpenAI:empty-model"); has "an empty answer is not an answer" "$out" "^JUSTIFIER FAIL  .*the answer was empty"
out=$(ask "Ollama:served-model:8b"); has "a local model keeps its tag in what is asked and shown" "$out" "^JUSTIFIER PASS  Ollama:served-model:8b"

# A model this release knows as retired: FAIL, and the AI Node is not asked.
before=$(wc -l < "$HITS" | tr -d ' ')
out=$(ask "$RETIRED"); is "the retired model: exit 1" "$?" "1"
has "the retired model: FAIL without a call" "$out" "^JUSTIFIER FAIL  $RETIRED  this release knows the model as retired by its provider"
has "the retired model: the replacement" "$out" "it offers $use in its place"
is "the retired model: no request was made" "$(wc -l < "$HITS" | tr -d ' ')" "$before"

# What cannot be asked is UNKNOWN (exit 2), never a pass.
printf 'JUSTIFIER_MODEL=OpenAI:served-model\nAI_NODE_API_TOKEN=%s\n' "wrongwrongwrongwrongwrongwrongwrongwrong" > "$N/ai-node/.env.local"
out=$(VERDIKTA_AI_NODE_URL="$URL" bash "$CHECK" --install-dir "$N" 2>&1); is "a token the AI Node refuses: exit 2" "$?" "2"
has "a token the AI Node refuses: UNKNOWN" "$out" "^JUSTIFIER UNKNOWN  .*refused the service token"
hasnt "the token is never printed" "$out" "wrongwrong"
printf 'JUSTIFIER_MODEL=OpenAI:served-model\n' > "$N/ai-node/.env.local"
out=$(VERDIKTA_AI_NODE_URL="$URL" bash "$CHECK" --install-dir "$N" 2>&1); is "no token: exit 2" "$?" "2"
has "no token: UNKNOWN" "$out" "AI_NODE_API_TOKEN is not set"
printf 'AI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$N/ai-node/.env.local"
out=$(VERDIKTA_AI_NODE_URL="$URL" bash "$CHECK" --install-dir "$N" 2>&1); is "no model set: exit 2" "$?" "2"
printf 'JUSTIFIER_MODEL=OpenAI:served-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$N/ai-node/.env.local"
out=$(VERDIKTA_AI_NODE_URL="http://127.0.0.1:1" bash "$CHECK" --install-dir "$N" 2>&1); is "no AI Node: exit 2" "$?" "2"
has "no AI Node: UNKNOWN, and what to do" "$out" "^JUSTIFIER UNKNOWN  .*is the arbiter started"
out=$(bash "$CHECK" --install-dir "$T/nowhere" 2>&1); is "no installation: exit 2" "$?" "2"

# Which node it judges, with no --install-dir: the install this copy lies in, else the install at
# its usual place, and never a checkout. Review 2026-12-30: run from a checkout it walked up to the
# checkout's own ai-node/.env.local and could say PASS for a model the node does not run.
CK="$T/ck"; CKH="$CK/home"; CKCO="$CKH/verdikta-arbiter"; CKIN="$CKH/verdikta-arbiter-node"
mkdir -p "$CKCO/installer/util" "$CKCO/ai-node" "$CKIN/ai-node"
cp "$CHECK" "$TOOL" "$LIST" "$CKCO/installer/util/"
printf 'JUSTIFIER_MODEL=OpenAI:gone-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$CKCO/ai-node/.env.local"       # the day of the install
printf 'JUSTIFIER_MODEL=OpenAI:served-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$CKIN/ai-node/.env.local"     # what the node runs
: > "$CKIN/start-arbiter.sh"
fromco() { env -i PATH="$PATH" HOME="$CKH" VERDIKTA_AI_NODE_URL="$URL" bash "$CKCO/installer/util/justifier-check.sh" --timeout 10 "$@" 2>&1; }
out=$(fromco); is "from a checkout: the node's own model is judged (exit 0)" "$?" "0"
has "from a checkout: PASS is for the node's model" "$out" "^JUSTIFIER PASS  OpenAI:served-model"
has "from a checkout: it says whose setting it judged" "$out" "^Judging the justifier of the node in $CKIN$"
hasnt "from a checkout: the checkout's model is not asked about" "$out" "gone-model"
# The node now has a model the provider does not serve, and the checkout an old one that it does.
printf 'JUSTIFIER_MODEL=OpenAI:served-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$CKCO/ai-node/.env.local"
printf 'JUSTIFIER_MODEL=OpenAI:gone-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$CKIN/ai-node/.env.local"
out=$(fromco); is "from a checkout: a node that fails is not passed on the checkout's file" "$?" "1"
has "from a checkout: FAIL is for the node's model" "$out" "^JUSTIFIER FAIL  OpenAI:gone-model"
# No install to be found: UNKNOWN, and the checkout's file is not judged in its place.
rm -rf "$CKIN"
out=$(fromco); is "from a checkout with no install: exit 2" "$?" "2"
has "from a checkout with no install: UNKNOWN, and what to do" "$out" "^JUSTIFIER UNKNOWN  .*no arbiter installation found: run the copy in the install directory, or name the directory with --install-dir"
# A checkout may still be named on purpose.
out=$(fromco --install-dir "$CKCO"); has "a directory named on purpose is judged" "$out" "^JUSTIFIER PASS  OpenAI:served-model"
# The installed copy judges the install it lies in, wherever that is.
OWN="$T/own/arbiter"; mkdir -p "$OWN/ai-node"; cp "$CHECK" "$TOOL" "$LIST" "$OWN/"; : > "$OWN/start-arbiter.sh"
printf 'JUSTIFIER_MODEL=OpenAI:served-model\nAI_NODE_API_TOKEN=%s\n' "$TOKEN" > "$OWN/ai-node/.env.local"
out=$(env -i PATH="$PATH" HOME="$CKH" VERDIKTA_AI_NODE_URL="$URL" bash "$OWN/justifier-check.sh" --timeout 10 2>&1)
has "the installed copy judges its own install" "$out" "^Judging the justifier of the node in $OWN$"
out=$(env -i PATH="$PATH" HOME="$CKH" VERDIKTA_AI_NODE_URL="$URL" bash "$OWN/justifier-check.sh" --timeout 10 --json 2>&1)
is "--json stays one line whoever is judged" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "1"

# --json: one object, the same verdict.
out=$(ask "OpenAI:gone-model" --json); is "--json: exit 1 for a FAIL" "$?" "1"
is "--json: one line" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "1"
is "--json: the fields" "$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["schema"], d["verdict"], d["justifier"], d["httpStatus"])')" "verdikta.justifier-check/1 fail OpenAI:gone-model 500"
hasnt "--json: no provider text" "$out" "SECRETSECRET"
# The token goes to curl on standard input, not on a command line another user could list.
grep -q 'curl --config -' "$CHECK" && ! grep -Eq 'curl .*-H +"?Authorization' "$CHECK" && ok || bad "the service token is on curl's command line"

# Both copy lists put the list, its reader and the check into an install's root.
for f in bin/install.sh bin/upgrade-arbiter.sh; do
    for name in justifier-models.py justifier-models.json justifier-check.sh; do
        grep -q "$name" "$ROOT/$f" && ok || bad "$f does not copy $name into the install"
    done
done

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
