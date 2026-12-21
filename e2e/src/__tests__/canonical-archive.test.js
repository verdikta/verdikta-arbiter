'use strict';

/**
 * The canonical archive (archives/contract-vuln), the request the nightly L4 sends.
 *
 * Its CID is fetched by every arbiter, so the committed CID and the committed source must
 * be the same archive, and its jury must be one the arbiters can still run. In 2026-12 the
 * nightly failed for nine nights on a jury model its provider had retired: an arbiter does
 * not answer for a jury it did not run (ai-node/src/utils/juryQuorum.ts). And the build was
 * "deterministic" only inside one time zone, so the CID CI predicted was never the pinned one.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { classMap } = require('@verdikta/common');
const { buildZip, predictCid } = require('../../scripts/build-archive');

const E2E = path.join(__dirname, '..', '..');
const SOURCE = path.join(E2E, 'archives', 'contract-vuln');
const CID_FILE = path.join(E2E, 'archives', 'contract-vuln.cid');
const SCRIPT = path.join(E2E, 'scripts', 'build-archive.js');
const NIGHTLY_POOL = 128;

const committedCid = () => fs.readFileSync(CID_FILE, 'utf8').trim();
const jury = () => JSON.parse(fs.readFileSync(path.join(SOURCE, 'manifest.json'), 'utf8')).juryParameters.AI_NODES;

describe('the canonical archive', () => {
  it('is the archive its committed CID names: a changed source needs a new pin and the new CID, in the same change', async () => {
    const { buffer, files } = buildZip(SOURCE);
    expect(files).toEqual(['VulnerableBank.sol', 'manifest.json', 'primary_query.json']);
    expect(await predictCid(buffer)).toBe(committedCid());
  });

  it('builds to the same CID in every time zone, so CI and whoever pins it agree', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-canonical-'));
    try {
      for (const TZ of ['UTC', 'America/New_York', 'Asia/Tokyo', 'Pacific/Kiritimati']) {
        const r = spawnSync(process.execPath, [SCRIPT, '--predict-cid', '--out', path.join(dir, 'archive.zip')], {
          cwd: E2E, env: { ...process.env, TZ }, encoding: 'utf8'
        });
        expect(r.status).toBe(0);
        expect(r.stdout).toContain(`Predicted CIDv0: ${committedCid()}`);
      }
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it('names only jurors of the public class the installed @verdikta/common lists, so a retired model leaves with a pool refresh', () => {
    const pool = classMap.getClass(NIGHTLY_POOL).models.map((m) => `${m.provider}:${m.model}`.toLowerCase());
    const named = jury().map((n) => `${n.AI_PROVIDER}:${n.AI_MODEL}`.toLowerCase());
    expect(named.length).toBeGreaterThanOrEqual(2);
    for (const juror of named) expect(pool).toContain(juror);
  });
});
