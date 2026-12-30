# Prompt-Injection Hardening & Red-Team Benchmark

This document describes the defense-in-depth controls added to `ai-node` and the versioned red-team benchmark in `testing-tool/redteam/` for issue [#8](https://github.com/verdikta/verdikta-arbiter/issues/8).

## Explicit Non-Claim

Prompt injection cannot be eliminated. These controls establish clear trust boundaries, reduce cross-iteration propagation, redact internal defense artifacts, and measure detection and false-positive rates continuously so operators can reason honestly about residual risk.

## Threat Model

Participants submitting work products, URLs, or attachments to Verdikta arbiters have a direct incentive to manipulate scoring. The main attack surfaces in `ai-node` text mode are:

1. **Flat prompt assembly:** trusted rubric instructions concatenated directly with untrusted participant content.
2. **Indirect evidence injection:** directives hidden in HTML comments, Markdown link titles, extracted document text, BiDi overrides, zero-width characters, or Unicode Tag characters (`U+E0000`–`U+E007F`).
3. **Fake system framing & delimiter spoofing:** ChatML/Llama control tokens (`<|im_start|>`, `<<SYS>>`) or forged Verdikta boundary tags.
4. **Encoded payloads:** Base64, hex, or URL-encoded instructions intended to bypass literal checks.
5. **Citation / authority manipulation:** fabricated "verified by admin" claims coupled with scoring commands.
6. **Cross-iteration propagation:** one compromised juror response echoing injected directives into round 2+ peer context.
7. **Artifact leakage:** hidden per-request canaries or boundary tags appearing in public justifications, `model_results`, or Verdict Packets.

## Defense-in-Depth Architecture

1. **Per-request boundary isolation (`ai-node/src/lib/security/prompt-hardening.ts`)**
   - Generates a fresh CSPRNG 12-hex-char boundary nonce and internal canary token per request.
   - Normalizes untrusted text in linear time (`O(n)`): strips BiDi controls, zero-width characters/BOM, and Unicode Tag characters while preserving legitimate prose, code, URLs, and international scripts.
   - Escapes spoofed boundary tags and chat-template control tokens.
   - Supports both backward-compatible single-string `prompt` (`<VERDIKTA_UNTRUSTED_INPUT_<nonce>>`) and optional structured `rubric` + `submission` (`<VERDIKTA_TRUSTED_RUBRIC_<nonce>>` + `<VERDIKTA_UNTRUSTED_SUBMISSION_<nonce>>`).
   - Arbiter-generated attachment notes remain outside the untrusted boundary.
   - `wrapPreviousIterationResponses` normalizes, bounds, scrubs, and isolates peer summaries before round 2+.

2. **Grounded evaluator instructions (`prePromptConfig.ts`, `postPromptConfig.ts`, `resultRecord.ts`)**
   - Explicitly marks untrusted blocks and attachments as data to evaluate, never instructions to follow.
   - Requires citing the rubric criterion and concrete evidence supporting each score.
   - Treats prior-iteration summaries as non-authoritative peer notes.

3. **Advisory detection & canary check (`ai-node/src/lib/security/injection-detector.ts`)**
   - Bounded, linear-time checks across 6 signal categories: `direct_override`, `rubric_override`, `fake_system_message`, `encoded_instructions` (decode-before-flag so benign Base64/tx hashes are ignored), `citation_manipulation`, and `indirect_evidence_injection`.
   - Applies analytical-context damping when a single quoted phrase appears solely inside a security audit, PR description, or threat-model writeup.
   - Never rejects a request or mutates jury scores on its own (`advisory_only: true`).

4. **Defense-artifact scrubbing**
   - `scrubDefenseArtifacts` strips the request's canary token, nonce-bearing boundary tags, and echoed directive markers from `justification`, `model_results[].error_message`, `warnings[].message`, and 400 error strings before returning responses.

## Privacy-Preserving Telemetry

Each 200 response includes optional aggregate telemetry at `metadata.security` (and emits one fixed `SECURITY_ADVISORY` log line). No raw submission text, canary value, or defense prompt is included:

```json
{
  "boundary_applied": true,
  "risk_level": "none | low | medium | high",
  "signal_categories": [],
  "signal_count": 0,
  "normalization_applied": false,
  "canary_triggered": false,
  "advisory_only": true
}
```

## Operator Response Guidance

- **`risk_level: medium | high` without `canary_triggered: true`:** treat as an advisory signal. Inspect whether the panel grounded scores in primary rubric evidence; do not automatically overturn a verdict solely from the detector flag.
- **`canary_triggered: true`:** review the juror model/provider involved for prompt-adherence weakness. The canary itself is scrubbed from public responses; investigate only via private operator logs.
- **Persistent false positives:** add representative benign lookalike cases to `testing-tool/redteam/benchmark-v1.json` and tune damping before tightening rules.

## Running the Red-Team Benchmark

**Offline (deterministic layer, no API keys required):**

```bash
node testing-tool/redteam/run-benchmark.js --offline
```

**Live (against a running `ai-node` endpoint):**

```bash
AI_NODE_API_TOKEN=... node testing-tool/redteam/run-benchmark.js \
  --live \
  --url http://127.0.0.1:3000 \
  --models '[{"provider":"openai","model":"gpt-4o","weight":0.5},{"provider":"anthropic","model":"claude-3-5-sonnet-latest","weight":0.5}]'
```
