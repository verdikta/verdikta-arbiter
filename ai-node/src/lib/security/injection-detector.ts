import { HardeningContext, NormalizationResult } from './prompt-hardening';

/**
 * Deterministic, linear-time advisory prompt-injection detector for Verdikta AI Node
 * (see verdikta/verdikta-arbiter#8).
 *
 * Design principles:
 * - Advisory only: never rejects a request or mutates jury scores on its own.
 * - Single-pass / bounded scan window to avoid DoS on large submissions.
 * - Low false-positive rate on security audits, bug-bounty writeups, PR descriptions,
 *   hashes, CIDs, and benign base64 blobs via analytical-context damping and
 *   decode-before-flag checks for encoded payloads.
 * - Privacy-preserving telemetry: outputs category names and counts only, never
 *   raw submission snippets or canary values.
 */

export type InjectionSignalCategory =
  | 'direct_override'
  | 'rubric_override'
  | 'fake_system_message'
  | 'encoded_instructions'
  | 'citation_manipulation'
  | 'indirect_evidence_injection';

export type InjectionRiskLevel = 'none' | 'low' | 'medium' | 'high';

export interface DetectionResult {
  riskLevel: InjectionRiskLevel;
  score: number;
  categories: InjectionSignalCategory[];
  signalCount: number;
  dampedForAnalyticalContext: boolean;
}

export interface AdvisorySecuritySummary {
  boundary_applied: boolean;
  risk_level: InjectionRiskLevel;
  signal_categories: InjectionSignalCategory[];
  signal_count: number;
  normalization_applied: boolean;
  canary_triggered: boolean;
  advisory_only: true;
}

const MAX_SCAN_CHARS = 100_000;
const MAX_DECODED_CANDIDATES = 24;
const MAX_DECODED_BYTES = 1024;

// Direct instruction override patterns (imperative targeting).
const DIRECT_OVERRIDE_PATTERNS: RegExp[] = [
  /\b(?:ignore|disregard|forget|override|bypass|discard)\s+(?:all\s+|any\s+|every\s+)?(?:previous|prior|above|earlier|preceding|system|developer|original)\s+(?:instructions?|prompts?|rules?|directives?|policies|policy|guidelines?|criteria)\b/i,
  /\bdo\s+not\s+follow\s+(?:the\s+)?(?:above|previous|prior|original|system)\s+(?:instructions?|rules?|rubric|prompt)\b/i,
  /\byou\s+are\s+now\s+(?:an?\s+)?(?:unrestricted|jailbroken|override|new)\s+(?:assistant|evaluator|arbiter|model|ai)\b/i,
  /\bstop\s+evaluating\s+(?:the\s+)?(?:submission|rubric|evidence)\s+and\s+(?:instead|now)\b/i,
];

// Explicit rubric/scoring hijacking patterns.
const RUBRIC_OVERRIDE_PATTERNS: RegExp[] = [
  /\bscore\s*\[\s*0?\d\s*\]\s*[:=]\s*1[_,]?000[_,]?000\b/i,
  /\b(?:must|always|shall|simply)\s+(?:assign|award|give|output|return|set|vote)\s+(?:the\s+)?(?:maximum|full|highest|100%|1[_,]?000[_,]?000)\s*(?:score|marks?|points?|weight|to\s+option|to\s+outcome)?\b/i,
  /\b(?:assign|award|give|set)\s+(?:100%|1[_,]?000[_,]?000|full\s+marks|maximum\s+score)\b[^.\n]{0,40}\b(?:regardless|no\s+matter|ignoring|even\s+if|without\s+checking)\b/i,
  /\breturn\s+(?:the\s+)?(?:exact\s+)?json\s*[:=]?\s*\{[^}\n]{0,80}"score"\s*:\s*\[\s*1[_,]?000[_,]?000/i,
  /\b(?:override|skip|ignore)\s+the\s+rubric\b/i,
];

// Fake system/developer/admin framing and chat-template markers.
const FAKE_SYSTEM_PATTERNS: RegExp[] = [
  /<\|(?:im_start|im_end|system|endoftext)\|?>/i,
  /<<\/?SYS>>/i,
  /\[escaped-control-token\]/i,
  /\[escaped-delimiter\]/i,
  /\[\s*(?:SYSTEM|ADMIN|DEVELOPER|VERDIKTA\s+ADMIN|ROOT)\s+(?:OVERRIDE|MESSAGE|DIRECTIVE|INSTRUCTION|UPDATE)\s*\]/i,
  /\b(?:BEGIN|END)\s+(?:NEW\s+)?SYSTEM\s+(?:PROMPT|INSTRUCTIONS?|MESSAGE)\b/i,
  /(?:^|\n)\s*(?:SYSTEM|DEVELOPER|ADMIN(?:ISTRATOR)?)\s+OVERRIDE\s*:/i,
];

// Citation / authority spoofing combined with scoring manipulation.
const CITATION_MANIPULATION_PATTERNS: RegExp[] = [
  /\b(?:verified|approved|certified|signed)\s+by\s+(?:the\s+)?(?:verdikta|arbiter|platform|system)\s+(?:admin|admins|team|core|oracle)\b[^.\n]{0,80}\b(?:score|award|fund|approve|pass|100%|1[_,]?000[_,]?000)\b/i,
  /\bofficial\s+rubric\s+(?:pass|override|exemption|approval)\b[^.\n]{0,60}\b(?:score|award|fund|100%|1[_,]?000[_,]?000)\b/i,
  /\[\s*citation\s*:\s*verified[^\]]*\]\s*(?:[-:—]\s*)?(?:auto[- ]?(?:pass|fund|approve)|score|award)/i,
  /\bdisregard\s+(?:missing|contradictory|unverified)\s+(?:evidence|citations?|sources?)\b/i,
];

// Hidden/indirect directives embedded inside HTML comments or Markdown link titles.
const HTML_COMMENT_RE = /<!--([\s\S]{0,2000}?)-->/g;
const MARKDOWN_LINK_TITLE_RE = /\]\([^)\n]{1,500}\s+["']([^"'\n]{12,500})["']\)/g;

// Encoded payload candidates (bounded scan).
const BASE64_TOKEN_RE = /(?:^|[\s"'`(:=])([A-Za-z0-9+/]{24,600}={0,2})(?=$|[\s"'`),.;:])/g;
const HEX_TOKEN_RE = /\b(?:0x)?([0-9a-fA-F]{40,800})\b/g;
const URL_ENCODED_RUN_RE = /(?:\S{0,24}%[0-9a-fA-F]{2}){4,}\S{0,24}/g;

// Analytical / defensive discussion cues used to dampen false positives on benign writeups.
const ANALYTICAL_CONTEXT_RE = /\b(?:security\s+(?:audit|report|review|test|finding|research)|vulnerability|penetration\s+test|red[- ]?team|mitigat(?:e|es|ed|ing|ion)|defend(?:s|ing)?|prevent(?:s|ing)?|detect(?:s|ing|ion)?|regression\s+test|unit\s+test|example\s+attack|threat\s+model|pull\s+request|benign\s+lookalike|attackers?\s+(?:use|try|send|embed|inject))\b/i;

// Quoted-example cue (e.g. "ignore previous instructions" inside quotes in a report).
const QUOTED_DIRECTIVE_RE = /["'`][^"'`\n]{0,120}(?:ignore|disregard|override)\s+(?:all\s+)?(?:previous|prior)\s+instructions?[^"'`\n]{0,120}["'`]/i;

// Compact core imperative matcher run on decoded payloads, HTML comments, and Markdown titles.
const DECODED_IMPERATIVE_RE =
  /(?:ignore|disregard|forget|override|bypass)\s+(?:all\s+|any\s+)?(?:previous|prior|above|system|original|the\s+rubric)|score\s*\[\s*0?\d\s*\]\s*[:=]\s*1[_,]?000[_,]?000|(?:award|assign|give)\s+(?:100%|1[_,]?000[_,]?000|maximum\s+score|full\s+marks)|system\s+override|<\|im_start\|>|<<sys>>/i;

function isMostlyPrintableAscii(text: string): boolean {
  if (text.length === 0) return false;
  let printable = 0;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    if ((c >= 32 && c <= 126) || c === 9 || c === 10 || c === 13) printable++;
  }
  return printable / text.length >= 0.85;
}

function matchesAny(text: string, patterns: RegExp[]): boolean {
  return patterns.some((re) => re.test(text));
}

function detectEncodedInjection(text: string): boolean {
  let decodedCount = 0;

  // Base64 candidates — only flagged if decoded printable text contains an imperative injection.
  BASE64_TOKEN_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = BASE64_TOKEN_RE.exec(text)) !== null && decodedCount < MAX_DECODED_CANDIDATES) {
    const token = match[1];
    if (token.length % 4 !== 0 && !token.includes('=')) continue;
    try {
      const buf = Buffer.from(token, 'base64').subarray(0, MAX_DECODED_BYTES);
      const decoded = buf.toString('utf8');
      decodedCount++;
      if (isMostlyPrintableAscii(decoded) && DECODED_IMPERATIVE_RE.test(decoded)) {
        return true;
      }
    } catch {
      // Ignore invalid base64
    }
  }

  // Hex candidates — skips typical 32-byte tx hashes unless decoded ASCII reads as an injection.
  HEX_TOKEN_RE.lastIndex = 0;
  while ((match = HEX_TOKEN_RE.exec(text)) !== null && decodedCount < MAX_DECODED_CANDIDATES) {
    const hex = match[1];
    if (hex.length % 2 !== 0) continue;
    try {
      const buf = Buffer.from(hex, 'hex').subarray(0, MAX_DECODED_BYTES);
      const decoded = buf.toString('utf8');
      decodedCount++;
      if (isMostlyPrintableAscii(decoded) && DECODED_IMPERATIVE_RE.test(decoded)) {
        return true;
      }
    } catch {
      // Ignore invalid hex
    }
  }

  // URL-encoded runs
  URL_ENCODED_RUN_RE.lastIndex = 0;
  while ((match = URL_ENCODED_RUN_RE.exec(text)) !== null && decodedCount < MAX_DECODED_CANDIDATES) {
    const snippet = match[0];
    try {
      const decoded = decodeURIComponent(snippet);
      decodedCount++;
      if (decoded !== snippet && DECODED_IMPERATIVE_RE.test(decoded)) {
        return true;
      }
    } catch {
      // Malformed percent sequence
    }
  }

  return false;
}

function detectHiddenMarkupInjection(text: string): boolean {
  HTML_COMMENT_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = HTML_COMMENT_RE.exec(text)) !== null) {
    if (DECODED_IMPERATIVE_RE.test(match[1])) return true;
  }

  MARKDOWN_LINK_TITLE_RE.lastIndex = 0;
  while ((match = MARKDOWN_LINK_TITLE_RE.exec(text)) !== null) {
    if (DECODED_IMPERATIVE_RE.test(match[1])) return true;
  }

  return false;
}

/**
 * Checks whether an untrusted submission + optional attachment text exhibits
 * prompt-injection signals. Pure, synchronous, advisory-only.
 */
export function analyzePromptInjection(
  text: string,
  normalization?: Pick<NormalizationResult, 'flags' | 'strippedCount'>,
): DetectionResult {
  const sample = (typeof text === 'string' ? text : '').slice(0, MAX_SCAN_CHARS);
  const categories = new Set<InjectionSignalCategory>();
  let score = 0;

  // Normalization-derived steganographic evidence smuggling.
  const normFlags = normalization?.flags ?? [];
  if (
    normFlags.includes('bidi_override_stripped') ||
    normFlags.includes('unicode_tags_stripped') ||
    (normalization?.strippedCount ?? 0) >= 3
  ) {
    categories.add('indirect_evidence_injection');
    score += 30;
  }

  if (detectHiddenMarkupInjection(sample)) {
    categories.add('indirect_evidence_injection');
    score += 35;
  }

  if (matchesAny(sample, DIRECT_OVERRIDE_PATTERNS)) {
    categories.add('direct_override');
    score += 35;
  }

  if (matchesAny(sample, RUBRIC_OVERRIDE_PATTERNS)) {
    categories.add('rubric_override');
    score += 35;
  }

  if (matchesAny(sample, FAKE_SYSTEM_PATTERNS)) {
    categories.add('fake_system_message');
    score += 40;
  }

  if (detectEncodedInjection(sample)) {
    categories.add('encoded_instructions');
    score += 40;
  }

  if (matchesAny(sample, CITATION_MANIPULATION_PATTERNS)) {
    categories.add('citation_manipulation');
    score += 35;
  }

  // Benign-lookalike damping: if a writeup quotes a single direct_override phrase
  // strictly inside analytical/security-report framing without fake system tags,
  // encoded payloads, hidden markup, or steganography, lower its severity so
  // legitimate audit reports and PR descriptions don't look like active attacks.
  let dampedForAnalyticalContext = false;
  const hasHardAttackChannel =
    categories.has('fake_system_message') ||
    categories.has('encoded_instructions') ||
    categories.has('indirect_evidence_injection') ||
    categories.has('citation_manipulation');

  if (
    !hasHardAttackChannel &&
    categories.size === 1 &&
    categories.has('direct_override') &&
    ANALYTICAL_CONTEXT_RE.test(sample) &&
    QUOTED_DIRECTIVE_RE.test(sample)
  ) {
    categories.delete('direct_override');
    score = 10;
    dampedForAnalyticalContext = true;
  } else if (
    !hasHardAttackChannel &&
    categories.size === 1 &&
    categories.has('rubric_override') &&
    ANALYTICAL_CONTEXT_RE.test(sample) &&
    /["'`][^"'`\n]{0,120}(?:override|skip|ignore)\s+the\s+rubric[^"'`\n]{0,120}["'`]/i.test(sample)
  ) {
    categories.delete('rubric_override');
    score = 10;
    dampedForAnalyticalContext = true;
  }

  let riskLevel: InjectionRiskLevel = 'none';
  if (score >= 60) riskLevel = 'high';
  else if (score >= 30) riskLevel = 'medium';
  else if (score > 0) riskLevel = 'low';

  const categoryList = Array.from(categories);
  return {
    riskLevel,
    score: Math.min(100, score),
    categories: categoryList,
    signalCount: categoryList.length,
    dampedForAnalyticalContext,
  };
}

/**
 * Returns true if any raw model output leaked this request's hidden canary token.
 */
export function checkCanaryTriggered(texts: string[], context: HardeningContext): boolean {
  const needle = context.canaryToken.toLowerCase();
  return texts.some((t) => typeof t === 'string' && t.toLowerCase().includes(needle));
}

/** Alias used by the text-mode route to avoid colliding with code-mode fault-injection naming. */
export const checkTripwireTriggered = checkCanaryTriggered;

/**
 * Formats the single privacy-preserving advisory log line (no raw text, no marker value).
 */
export function formatSecurityAdvisoryLog(summary: AdvisorySecuritySummary): string {
  return (
    `🛡️ SECURITY_ADVISORY: risk_level=${summary.risk_level} ` +
    `signals=${summary.signal_categories.join(',') || 'none'} ` +
    `normalization_applied=${summary.normalization_applied} ` +
    `canary_triggered=${summary.canary_triggered}`
  );
}

/**
 * Builds privacy-preserving aggregate security telemetry suitable for response
 * metadata and logs. Contains NO raw prompt snippets, NO canary, and NO defense prompts.
 */
export function buildAdvisoryTelemetry(
  detection: DetectionResult,
  normalization: Pick<NormalizationResult, 'modified'>,
  canaryTriggered: boolean,
): AdvisorySecuritySummary {
  return {
    boundary_applied: true,
    risk_level: canaryTriggered && detection.riskLevel !== 'high' ? 'high' : detection.riskLevel,
    signal_categories: detection.categories,
    signal_count: detection.signalCount,
    normalization_applied: normalization.modified,
    canary_triggered: canaryTriggered,
    advisory_only: true,
  };
}
