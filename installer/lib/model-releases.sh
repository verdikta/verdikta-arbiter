# Sourced by the normal install and upgrade before the usual service start.
# No default paid enrollment. Existing automatic setups keep their original
# trust anchor and budgets even if a new release ships a different profile.
configure_model_releases() {
    local root="$1" ctl="$1/external-adapter/scripts/model-releases/operator.js"
    local profile="${VA_MODEL_PROFILE:-$CONFIG_DIR/model-release.json}"
    local limits suggested_cap suggested_probes cap daily probes
    if [ -f "$root/model-policy/profile.json" ]; then
        node "$ctl" setup
        return $?
    fi
    if ! ask_yes_no "Set up automatic model updates? Includes paid API checks every six hours" n VA_MODEL_UPDATES n; then
        return 0
    fi
    if [ ! -f "$profile" ] && ! unattended_mode; then
        prompt_value "Path to the trusted publisher profile (blank to skip): " profile
        [ -n "$profile" ] || return 0
    fi
    if [ ! -r "$profile" ]; then
        echo "A trusted publisher profile is required. No paid checks started." >&2
        return 1
    fi
    limits=$(node "$ctl" preview "$profile") || return 1
    read -r suggested_cap suggested_probes <<< "$limits" || return 1
    if unattended_mode; then
        cap="${VA_MODEL_CAP_USD:-}"
        daily="${VA_MODEL_DAILY_USD:-}"
        probes="${VA_MODEL_PROBE_USD:-}"
    else
        echo "Daily evaluation and access-check limits are separate. The suggested check limit covers eight current checks, allowing for overlapping releases."
        prompt_value "Maximum per evaluation in USD [$suggested_cap]: " cap
        cap=${cap:-$suggested_cap}
        prompt_value "Daily access-check limit in USD [$suggested_probes]: " probes
        probes=${probes:-$suggested_probes}
        prompt_value "Daily evaluation limit in USD (blank to cancel): " daily
        [ -n "$daily" ] || return 0
        ask_yes_no "Allow up to USD $daily/day for evaluations plus USD $probes/day for checks, and send signed readiness?" n || return 0
    fi
    node "$ctl" setup "$profile" "$cap" "$daily" "$probes"
}
