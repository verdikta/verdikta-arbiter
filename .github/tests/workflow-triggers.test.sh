#!/bin/bash
# The stake-attestation build lands its node PRs in the integration branch
# claude/stake-attestation, not main, so the arbiter's CI must run on PRs into
# (and pushes to) that branch too — issue #105. This pins those triggers, the
# e2e path filter, and the parts that must not move: the nightly L4, the
# dispatch inputs, and the fork-PR secret gates.
# Run: bash .github/tests/workflow-triggers.test.sh   (needs ruby for YAML)
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WF="$ROOT/.github/workflows"
INTEGRATION=claude/stake-attestation
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL: $1"; }

# q FILE EXPR -> EXPR evaluated in Ruby against the parsed workflow, as JSON.
# `w` is the workflow, `on` its triggers (YAML 1.1 reads the key `on` as true).
q() {
    ruby -ryaml -rjson -e 'w = YAML.safe_load(File.read(ARGV[0])); on = w["on"] || w[true] || {}
puts JSON.generate(eval(ARGV[1]))' "$WF/$1" "$2"
}
is() { # is FILE EXPR EXPECTED_JSON MESSAGE
    local got; got=$(q "$1" "$2" 2>&1)
    [ "$got" = "$3" ] && ok || bad "$1: $4 (got $got)"
}

for f in e2e.yml repo-policy.yml secret-scan.yml code-runner.yml code-runner-calibration.yml installer.yml external-adapter.yml; do
    [ -f "$WF/$f" ] && ok || { bad "$f is missing"; continue; }
    for ev in pull_request push; do
        for b in main master "$INTEGRATION"; do
            is "$f" "on.dig('$ev', 'branches').to_a.include?('$b')" true "$ev does not run for branch $b"
        done
    done
    # pull_request_target runs fork code with the base repository's secrets.
    is "$f" "on.key?('pull_request_target')" false "uses pull_request_target"
    is "$f" "w['permissions']" '{"contents":"read"}' "token permissions changed"
done

# The policy and secret scans run on every PR, whatever it touches.
for f in repo-policy.yml secret-scan.yml; do
    for ev in pull_request push; do
        is "$f" "(on['$ev'] || {}).keys & ['paths', 'paths-ignore', 'branches-ignore']" '[]' "$ev has a path or branch-ignore filter"
    done
done

# e2e: the path filter covers the existing components plus code-runner and
# testing-tool (the stake-attestation runner and the claim scenarios), and
# code-review-check.js, whose juror routes an AI Node test holds to the gateway (A14).
# It is the same for PRs and pushes.
for ev in pull_request push; do
    for p in 'e2e/**' 'external-adapter/**' 'ai-node/**' 'code-runner/**' 'testing-tool/**' 'installer/util/code-review-check.js' '.github/workflows/e2e.yml'; do
        is e2e.yml "on.dig('$ev', 'paths').to_a.include?('$p')" true "$ev paths miss $p"
    done
done
is e2e.yml "on.dig('pull_request', 'paths') == on.dig('push', 'paths')" true "pull_request and push path filters differ"

# code-runner: its unit and Docker jobs run for every change to code-runner/.
for ev in pull_request push; do
    for p in 'code-runner/**' '.github/workflows/code-runner.yml'; do
        is code-runner.yml "on.dig('$ev', 'paths').to_a.include?('$p')" true "$ev paths miss $p"
    done
done
is code-runner.yml "w['jobs'].keys" '["unit","docker"]' "jobs added or removed (check their secret gates)"
is code-runner.yml "w.dig('jobs', 'docker', 'strategy', 'matrix', 'runtime')" '["runc","runsc"]' "Docker tests no longer run under both runtimes"

# Unchanged: the nightly L4 and the dispatch inputs.
is e2e.yml "on['schedule']" '[{"cron":"0 7 * * *"}]' "nightly schedule changed"
is e2e.yml "on.dig('workflow_dispatch', 'inputs').map { |k, v| [k, v['type'], v['default']] }" \
    '[["run_l4","boolean",false],["class_id","string","5555"],["expect_common","string",""],["expect_release","string",""],["scenario","string",""],["expect_fault_switch","string",""],["l4_listing_requests","string",""]]' \
    "dispatch inputs changed"
is e2e.yml "w.dig('jobs', 'l4-testnet', 'if')" \
    "\"github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && inputs.run_l4)\"" \
    "L4 now runs on other events"
is e2e.yml "w.dig('jobs', 'l4-testnet', 'environment')" '"e2e"' "L4 left the e2e environment"

# Unchanged: secrets stay out of fork PRs. l2-mock is the only PR job that reads one.
is e2e.yml "w.dig('jobs', 'l2-mock', 'if')" \
    "\"github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository\"" \
    "L2's same-repo gate changed"
is e2e.yml "w['jobs'].keys" '["l2-mock","l2-claim","l4-listings","l4-testnet","nightly-notice"]' "jobs added or removed (check their secret gates)"

# The nightly notice: a red scheduled run opens an issue (or comments on the open one), a
# green one closes it. It is the only job with a write permission, and that one is issues
# alone; it reads no secret, sits in no environment, checks nothing out and runs no action,
# so the permission never shares a job with a key or with code from the repository. It runs
# on the schedule only, whatever the other jobs did, and waits for the three nightly jobs.
is e2e.yml "w.dig('jobs', 'nightly-notice', 'if')" "\"always() && github.event_name == 'schedule'\"" "the nightly notice runs on other events, or not after a failure"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'needs')" '["l2-mock","l2-claim","l4-testnet"]' "the nightly notice no longer waits for the nightly's jobs"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'permissions')" '{"issues":"write"}' "the nightly notice's token permissions changed"
is e2e.yml "w['jobs'].reject { |k, _| k == 'nightly-notice' }.values.map { |j| j['permissions'] }.compact" '[]' "another job sets token permissions of its own"
is e2e.yml "JSON.generate(w.dig('jobs', 'nightly-notice')).include?('secrets.')" false "the nightly notice reads a secret"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'environment')" 'null' "the nightly notice runs in an environment"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'steps').any? { |s| s.key?('uses') }" false "the nightly notice runs an action: it must stay one script with no checkout"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'continue-on-error')" 'null' "a notice that cannot be posted must fail its job"
# Its text is fixed but for the three job results and the run's link, and each reaches the
# script through the environment, never pasted into it.
is e2e.yml "w.dig('jobs', 'nightly-notice', 'steps', 0, 'run').include?('\${{')" false "the nightly notice pastes an expression into its script"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'steps', 0, 'env').keys" '["GH_TOKEN","GH_REPO","RUN_URL","L2_MOCK","L2_CLAIM","L4","TITLE"]' "the nightly notice's inputs changed"
is e2e.yml "w.dig('jobs', 'nightly-notice', 'steps', 0, 'env').values_at('L2_MOCK', 'L2_CLAIM', 'L4')" '["${{ needs.l2-mock.result }}","${{ needs.l2-claim.result }}","${{ needs.l4-testnet.result }}"]' "the nightly notice no longer reports the three jobs' results"

# The L4 listings' check (node A9): no secret, no environment, and never on the nightly. A dispatch runs it
# only with requests; it measures what a production statement says, so it runs the runner under runsc.
is e2e.yml "w.dig('jobs', 'l4-listings', 'if')" \
    "\"github.event_name == 'pull_request' || github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && inputs.l4_listing_requests != '')\"" \
    "the listing check runs on other events"
is e2e.yml "JSON.generate(w.dig('jobs', 'l4-listings')).include?('secrets.')" false "the listing check reads a secret"
is e2e.yml "w.dig('jobs', 'l4-listings', 'environment')" 'null' "the listing check runs in an environment"
is e2e.yml "w.dig('jobs', 'l4-listings', 'env', 'CODE_RUNNER_RUNTIME')" '"runsc"' "the listing check left gVisor"
is e2e.yml "w.dig('jobs', 'l4-listings', 'runs-on')" '"ubuntu-latest"' "the listing check left the amd64 runner"
is e2e.yml "w.dig('jobs', 'l4-listings', 'steps').any? { |s| s.dig('with', 'name') == 'l4-listing-measurement' }" true "the measurement is not uploaded under the name prepare downloads"
is e2e.yml "w.dig('jobs', 'l4-listings', 'steps').find { |s| s['run'].to_s.include?('check --requests') }.dig('env', 'REQUESTS')" '"${{ inputs.l4_listing_requests }}"' "the requests reach the script other than through the environment"

# The claim suite (node A6a) needs no secret and runs for everyone, forks included:
# no `if`, no secret anywhere in it, no way to pass by not running.
is e2e.yml "w.dig('jobs', 'l2-claim', 'if')" 'null' "the claim suite is gated: it must run whenever the workflow does"
is e2e.yml "w.dig('jobs', 'l2-claim', 'continue-on-error')" 'null' "the claim suite may fail without failing the workflow"
is e2e.yml "JSON.generate(w.dig('jobs', 'l2-claim')).include?('secrets.')" false "the claim suite reads a secret"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['continue-on-error'] }" false "a claim suite step may fail silently"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('exit 0') }" false "a claim suite step exits 0 by itself, as l2-mock does without its secret"
is e2e.yml "w.dig('jobs', 'l2-claim', 'runs-on')" '"ubuntu-latest"' "the claim suite left the amd64 runner: a report exists only on linux/amd64"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').find { |s| s['run'].to_s.include?('--suite claim') }.dig('env', 'E2E_CLAIM_REQUIRE_CLASS_PLATFORM')" '"1"' "CI must refuse the local report substitution"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('src/index.js l2 --mock --boot-adapter --suite claim') }" true "the claim suite is not run"
# It also keeps the contract test's route into code-runner/ working (A4b), and the harness's own tests.
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('runnerContract') }" true "the EA/runner contract test is not run"
# The Q63 jurors on both routes, and the doctor's juror routes against provider-config.ts (A14).
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('q63-juror-routes') && s['run'].to_s.include?('code-jurors-doctor') }" true "the Q63 route tests are not run"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('npm test') && s['working-directory'] == 'e2e' }" true "the harness's unit tests are not run"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('npm test') && s['working-directory'] == 'testing-tool' }" true "the testing tool's unit tests are not run"
is e2e.yml "w.dig('jobs', 'l2-claim', 'steps').any? { |s| s['run'].to_s.include?('npm ci') && s['working-directory'] == 'testing-tool' }" true "the claim suite's testing-tool mode needs the tool's deps"

# The nightly names no scenario, so it holds no claim scenario, and the only route to one is
# a dispatch input. Its class is 5555, set for the schedule alone (since 2026-12: on the
# public class a draw also takes other operators' arbiters, and half of that class was a
# silent operator). A dispatch keeps its own input: a blank one still resolves to
# config.l4.classId (128), where a claim is refused.
is e2e.yml "w.dig('jobs', 'l4-testnet', 'steps').find { |s| s['run'].to_s.include?('src/index.js l4') }['run'].lines.grep(/src\\/index\\.js l4/).map(&:strip)" \
    '["node src/index.js l4 --junit results/l4.xml --report results/l4.json"]' \
    "the L4 command line changed: the nightly must name no class and no scenario"
is e2e.yml "w.dig('jobs', 'l4-testnet', 'steps').find { |s| s['run'].to_s.include?('src/index.js l4') }.dig('env', 'L4_CLASS_ID')" "\"\${{ github.event_name == 'schedule' && '5555' || inputs.class_id }}\"" "L4_CLASS_ID is no longer 5555 on the schedule and the dispatch input otherwise"
is e2e.yml "w.dig('jobs', 'l4-testnet', 'steps').find { |s| s['run'].to_s.include?('src/index.js l4') }.dig('env', 'L4_SCENARIO')" '"${{ inputs.scenario }}"' "L4_SCENARIO is no longer only the dispatch input"

# installer: every change to the installer or to what it renders runs its tests,
# and the real Chainlink binary measures the job timeouts.
for ev in pull_request push; do
    for p in 'installer/**' 'chainlink-node/**' 'code-runner/**' '.github/workflows/installer.yml'; do
        is installer.yml "on.dig('$ev', 'paths').to_a.include?('$p')" true "$ev paths miss $p"
    done
done
is installer.yml "w['jobs'].keys" '["tests","chainlink-2-23","code-review-sandbox"]' "jobs added or removed (check their secret gates)"
is installer.yml "w.dig('jobs', 'code-review-sandbox', 'runs-on')" '"ubuntu-latest"' "the sandbox's run left the Linux host"
is installer.yml "w.dig('jobs', 'code-review-sandbox', 'steps').any? { |s| s['run'].to_s.include?('code-review-sandbox.integration.sh') }" true "the sandbox's integration test is not run"
is external-adapter.yml "w['jobs'].keys" '["unit"]' "jobs added or removed (check their secret gates)"
is external-adapter.yml "JSON.generate(w['jobs']).include?('secrets.')" false "the adapter's unit tests read a secret"
is installer.yml "JSON.generate(w['jobs']).include?('secrets.')" false "the installer jobs read a secret"
is installer.yml "w.dig('jobs', 'chainlink-2-23', 'runs-on')" '"ubuntu-latest"' "the Chainlink measure left amd64: the image has no arm64 variant"
is installer.yml "w.dig('jobs', 'chainlink-2-23', 'steps').any? { |s| s['run'].to_s.include?('job-timeouts.integration.sh') }" true "the Chainlink measure is not run"

# The weekly solc-releases check and its notice. The check reads the public release lists and
# nothing else: no secret, a read-only token, no pull_request_target. Its notice is held as the
# nightly's is: a red run on main opens an issue (or comments on the open one), a green one
# closes it; the only write permission is issues, in a job with no secret, no environment, no
# checkout and no action; the check's result and the run's link reach the script through the
# environment. It runs for the schedule, and for a run started by hand only on main: another
# branch's table says nothing about main's. Before 2026-12 the check was red for five runs
# and nothing said so.
[ -f "$WF/solc-releases.yml" ] && ok || bad "solc-releases.yml is missing"
is solc-releases.yml "on.keys.sort" '["schedule","workflow_dispatch"]' "runs on other events (a pull_request trigger would need the notice's gate read again)"
is solc-releases.yml "on['schedule']" '[{"cron":"17 6 * * 1"}]' "weekly schedule changed"
is solc-releases.yml "w['permissions']" '{"contents":"read"}' "token permissions changed"
is solc-releases.yml "w['jobs'].keys" '["check","notice"]' "jobs added or removed (check their secret gates)"
is solc-releases.yml "JSON.generate(w['jobs']).include?('secrets.')" false "reads a secret"
is solc-releases.yml "w.dig('jobs', 'check', 'permissions')" 'null' "the check sets token permissions of its own"
is solc-releases.yml "w.dig('jobs', 'check', 'continue-on-error')" 'null' "the check may fail without failing the workflow"
is solc-releases.yml "w.dig('jobs', 'check', 'steps').any? { |s| s['continue-on-error'] }" false "a step of the check may fail silently"
is solc-releases.yml "w.dig('jobs', 'check', 'steps').any? { |s| s['run'].to_s.include?('node scripts/solc-releases.js --check') && s['working-directory'] == 'code-runner' }" true "the check is not run"
is solc-releases.yml "w.dig('jobs', 'notice', 'if')" "\"always() && (github.event_name == 'schedule' || github.ref == 'refs/heads/main')\"" "the notice runs for other branches, or not after a failure"
is solc-releases.yml "w.dig('jobs', 'notice', 'needs')" '["check"]' "the notice no longer waits for the check"
is solc-releases.yml "w.dig('jobs', 'notice', 'permissions')" '{"issues":"write"}' "the notice's token permissions changed"
is solc-releases.yml "w.dig('jobs', 'notice', 'environment')" 'null' "the notice runs in an environment"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps').length" '1' "the notice must stay one script"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps').any? { |s| s.key?('uses') }" false "the notice runs an action: it must stay one script with no checkout"
is solc-releases.yml "w.dig('jobs', 'notice', 'continue-on-error')" 'null' "a notice that cannot be posted must fail its job"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps', 0, 'continue-on-error')" 'null' "a notice that cannot be posted must fail its job"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps', 0, 'run').include?('\${{')" false "the notice pastes an expression into its script"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps', 0, 'env').keys" '["GH_TOKEN","GH_REPO","RUN_URL","CHECK","TITLE"]' "the notice's inputs changed"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps', 0, 'env', 'CHECK')" '"${{ needs.check.result }}"' "the notice no longer reports the check's result"
is solc-releases.yml "w.dig('jobs', 'notice', 'steps', 0, 'env', 'GH_TOKEN')" '"${{ github.token }}"' "the notice uses another token than the workflow's own"

echo "pass=$pass fail=$fail"; [ "$fail" = "0" ]
