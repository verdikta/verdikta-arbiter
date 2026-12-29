#!/bin/bash
#
# Verdikta Arbiter installer: choosing the justifier model.
#
# The justifier writes the final justification of every request, and a code-review claim has
# no result without it. What a release offers is data, installer/util/justifier-models.json,
# read through justifier-models.py: the menu, the default for the keys the operator gave, and
# the models known to be retired. Until 2026-12-29 the menu was ten lines of
# setup-environment.sh, and its first line, the default of every unattended install, was a
# model its provider had retired: the node installed, registered and then failed every claim
# with CODE_REVIEW_JUSTIFIER_FAILED.
#
#   justifier_keys                 -> prints the VA_ names of the provider keys that are set
#                                     (OPENAI_API_KEY, ANTHROPIC_API_KEY, ... in the environment)
#   justifier_default TOOL         -> prints "Provider<TAB>model" for those keys; 1 when the
#                                     list cannot be read
#   choose_justifier_model TOOL    -> asks (prompt_value, key VA_JUSTIFICATION_MODEL: a choice
#                                     number or Provider:model) and sets
#                                     JUSTIFICATION_MODEL_PROVIDER and JUSTIFICATION_MODEL_NAME;
#                                     returns 1 when the list cannot be read
#
# TOOL is the path of justifier-models.py. Needs python3 and installer/lib/prompts.sh.

justifier_keys() {
    [ -n "${OPENAI_API_KEY:-}" ] && echo VA_OPENAI_API_KEY
    [ -n "${ANTHROPIC_API_KEY:-}" ] && echo VA_ANTHROPIC_API_KEY
    [ -n "${HYPERBOLIC_API_KEY:-}" ] && echo VA_HYPERBOLIC_API_KEY
    [ -n "${XAI_API_KEY:-}" ] && echo VA_XAI_API_KEY
    [ -n "${OPENROUTER_API_KEY:-}" ] && echo VA_OPENROUTER_API_KEY
    return 0
}

# _justifier_has_key PROVIDER -> 0 when the provider's own key or OpenRouter's is set, or the
# model is local.
_justifier_has_key() {
    case "$1" in
        OpenAI)     [ -n "${OPENAI_API_KEY:-}" ] || [ -n "${OPENROUTER_API_KEY:-}" ] ;;
        Anthropic)  [ -n "${ANTHROPIC_API_KEY:-}" ] || [ -n "${OPENROUTER_API_KEY:-}" ] ;;
        Hyperbolic) [ -n "${HYPERBOLIC_API_KEY:-}" ] || [ -n "${OPENROUTER_API_KEY:-}" ] ;;
        xAI)        [ -n "${XAI_API_KEY:-}" ] || [ -n "${OPENROUTER_API_KEY:-}" ] ;;
        *)          return 0 ;;
    esac
}

justifier_default() {
    local tool="$1" choice picked
    # shellcheck disable=SC2046
    choice="$(python3 "$tool" default $(justifier_keys))" || return 1
    picked="$(python3 "$tool" resolve "$choice")" || return 1
    printf '%s\n' "$picked" | cut -f1,2
}

choose_justifier_model() {
    local tool="$1" menu count default_choice choice picked standing n provider model label
    if ! menu="$(python3 "$tool" menu 2>&1)"; then
        echo "Error: the list of justifier models could not be read: $menu" >&2
        return 1
    fi
    count="$(printf '%s\n' "$menu" | wc -l | tr -d ' ')"
    # shellcheck disable=SC2046
    default_choice="$(python3 "$tool" default $(justifier_keys))" || return 1

    echo "Available justification models:"
    while IFS=$'\t' read -r n provider model label; do
        if _justifier_has_key "$provider"; then
            echo "  $n) $model ($provider) - $label"
        else
            echo "  $n) $model ($provider) - $label (needs a $provider or OpenRouter API key)"
        fi
    done <<< "$menu"
    echo "  Or type Provider:model for another model of a provider you have a key for. Nothing"
    echo "  vouches for a name that is not listed until the justifier is asked a question"
    echo "  (justifier-check.sh, after the services start)."
    echo ""
    echo "Recommended for the keys you gave: $default_choice"
    if [ -n "${JUSTIFICATION_MODEL_PROVIDER:-}" ] && [ -n "${JUSTIFICATION_MODEL_NAME:-}" ]; then
        echo "Current selection: ${JUSTIFICATION_MODEL_PROVIDER} - ${JUSTIFICATION_MODEL_NAME}"
    fi
    echo ""

    while true; do
        prompt_value "Select justification model (1-${count}, or Provider:model) [${default_choice}]: " choice VA_JUSTIFICATION_MODEL
        [ -z "$choice" ] && choice="$default_choice"
        if ! picked="$(python3 "$tool" resolve "$choice" 2>&1)"; then
            echo "Invalid choice: $picked"
            continue
        fi
        IFS=$'\t' read -r provider model standing <<< "$picked"
        if [ "$standing" = "retired" ]; then
            echo "$provider:$model was retired by its provider. A justifier that is refused writes no"
            echo "justification and fails every code-review claim. Choose another model."
            continue
        fi
        JUSTIFICATION_MODEL_PROVIDER="$provider"
        JUSTIFICATION_MODEL_NAME="$model"
        if [ "$standing" = "unlisted" ]; then
            echo "Selected: $provider:$model (not in this release's list: check it with justifier-check.sh once the services run)"
        else
            echo "Selected: $provider:$model"
        fi
        break
    done

    if ! _justifier_has_key "$JUSTIFICATION_MODEL_PROVIDER"; then
        echo "Warning: you selected a $JUSTIFICATION_MODEL_PROVIDER model, and gave neither a $JUSTIFICATION_MODEL_PROVIDER nor an OpenRouter API key."
        echo "Without one the justifier cannot be called: no justification is written and code-review claims fail."
    fi
    return 0
}
