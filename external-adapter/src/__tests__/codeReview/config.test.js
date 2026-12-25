// Operator configuration of code-review mode: off unless enabled with a
// runner, production trust unless dev trust is asked for explicitly, and dev
// trust never on Base mainnet (or on a chain the adapter cannot name).

const fs = require('fs');
const os = require('os');
const path = require('path');
const { codeReview } = require('@verdikta/common');
const { codeReviewConfigFromEnv, describeCodeReviewConfig, readCommonVersions } = require('../../codeReview/config');

const PINNED = '1.10.0-beacon.2';

const DEV_KEY = codeReview.createDevBuilderKey();
const TOKEN = 'runner-token-0123456789abcdef0123456789abcdef';
const READY = {
  CODE_REVIEW_ENABLED: 'true',
  CODE_RUNNER_URL: 'http://127.0.0.1:8090',
  CODE_RUNNER_TOKEN: TOKEN
};
const DEV = {
  ...READY,
  CODE_REVIEW_TRUST: 'dev',
  CODE_REVIEW_DEV_KEYS: DEV_KEY.publicKey,
  NETWORK_CHAIN_ID: '84532'
};

describe('code-review config', () => {
  it('is off by default and refuses code mode', () => {
    const config = codeReviewConfigFromEnv({});
    expect(config.enabled).toBe(false);
    expect(config.ready).toBe(false);
    expect(config.trust.mode).toBe('production');
    expect(config.problems.join(' ')).toMatch(/CODE_REVIEW_ENABLED/);
  });

  it('only the exact value "true" enables it', () => {
    for (const value of ['1', 'yes', 'TRUE ', 'on', '']) {
      expect(codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_ENABLED: value }).enabled).toBe(value.trim().toLowerCase() === 'true');
    }
    expect(codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_ENABLED: 'yes' }).ready).toBe(false);
  });

  it('is ready with CODE_REVIEW_ENABLED=true and a configured runner, in production trust', () => {
    const config = codeReviewConfigFromEnv(READY);
    expect(config.ready).toBe(true);
    expect(config.runner.configured).toBe(true);
    expect(config.trust).toEqual({ mode: 'production', devKeys: [], refused: null });
    expect(config.problems).toEqual([]);
  });

  it.each([
    ['no runner URL', { CODE_RUNNER_URL: undefined }],
    ['a runner URL that is not http(s)', { CODE_RUNNER_URL: 'ftp://127.0.0.1:8090' }],
    ['an unparseable runner URL', { CODE_RUNNER_URL: 'not a url' }],
    ['no runner token', { CODE_RUNNER_TOKEN: undefined }]
  ])('enabled but %s → not ready', (_label, change) => {
    const config = codeReviewConfigFromEnv({ ...READY, ...change });
    expect(config.enabled).toBe(true);
    expect(config.runner.configured).toBe(false);
    expect(config.ready).toBe(false);
    expect(config.problems.join(' ')).toMatch(/CODE_RUNNER/);
  });

  describe('the runner token', () => {
    let dir;
    beforeAll(() => { dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ea-token-')); });
    afterAll(() => { fs.rmSync(dir, { recursive: true, force: true }); });
    const tokenFile = (name, contents) => {
      const file = path.join(dir, name);
      fs.writeFileSync(file, contents);
      return file;
    };
    const withFile = (file) => codeReviewConfigFromEnv({ ...READY, CODE_RUNNER_TOKEN: undefined, CODE_RUNNER_TOKEN_FILE: file });

    it('accepts CODE_RUNNER_TOKEN_FILE holding a token (a trailing newline is fine)', () => {
      expect(withFile(tokenFile('good', `${TOKEN}\n`)).runner.configured).toBe(true);
    });

    it.each([
      ['an empty file', ''],
      ['a whitespace-only file', '  \n\t\n'],
      ['a short token', 'tooshort\n'],
      ['a token with a space in it', `${TOKEN.slice(0, 20)} ${TOKEN.slice(20)}`]
    ])('refuses CODE_RUNNER_TOKEN_FILE holding %s', (label, contents) => {
      const config = withFile(tokenFile(label.replace(/\W/g, '_'), contents));
      expect(config.runner.configured).toBe(false);
      expect(config.ready).toBe(false);
      expect(config.problems.join(' ')).toMatch(/CODE_RUNNER_TOKEN_FILE/);
      expect(config.problems.join(' ')).not.toContain(TOKEN);
    });

    it('refuses CODE_RUNNER_TOKEN_FILE naming a directory or nothing', () => {
      expect(withFile(dir).runner.configured).toBe(false);
      expect(withFile(path.join(dir, 'absent')).runner.configured).toBe(false);
    });

    it('refuses a short inline CODE_RUNNER_TOKEN', () => {
      const config = codeReviewConfigFromEnv({ ...READY, CODE_RUNNER_TOKEN: 'short' });
      expect(config.runner.configured).toBe(false);
      expect(config.problems.join(' ')).toMatch(/CODE_RUNNER_TOKEN/);
    });

    it('refuses both the token and the file', () => {
      expect(codeReviewConfigFromEnv({ ...READY, CODE_RUNNER_TOKEN_FILE: tokenFile('both', TOKEN) }).runner.configured).toBe(false);
    });
  });

  describe('the @verdikta/common release', () => {
    it('reads the pin, the installed copy and the AI Node\'s copy from this checkout', () => {
      expect(readCommonVersions()).toMatchObject({ pinned: PINNED, installed: PINNED });
    });

    it.each([
      ['the adapter runs another release than it pins (an install replaced it)', { pinned: PINNED, installed: '1.8.0', aiNode: '1.8.0' }, /adapter runs @verdikta\/common 1\.8\.0/],
      ['the AI Node beside it runs another release', { pinned: PINNED, installed: PINNED, aiNode: '1.8.0' }, /AI Node runs @verdikta\/common 1\.8\.0/],
      ['the installed release cannot be read', { pinned: PINNED, installed: null, aiNode: null }, /unknown/]
    ])('code mode is off when %s', (_label, versions, pattern) => {
      const config = codeReviewConfigFromEnv(READY, { versions });
      expect(config.ready).toBe(false);
      expect(config.problems.join(' ')).toMatch(pattern);
    });

    it('an AI Node that is not beside the adapter (split deployment) does not block it', () => {
      expect(codeReviewConfigFromEnv(READY, { versions: { pinned: PINNED, installed: PINNED, aiNode: null } }).ready).toBe(true);
    });

    it('a mismatch is not reported while code review is off', () => {
      const config = codeReviewConfigFromEnv({}, { versions: { pinned: PINNED, installed: '1.8.0', aiNode: null } });
      expect(config.problems).toEqual(['CODE_REVIEW_ENABLED is not true']);
    });
  });

  describe('trust mode', () => {
    it('CODE_REVIEW_TRUST=dev adds the caller-supplied dev keys on a test chain', () => {
      const config = codeReviewConfigFromEnv(DEV);
      expect(config.trust.mode).toBe('dev');
      expect(config.trust.refused).toBeNull();
      expect(config.trust.devKeys).toEqual([{ publicKey: DEV_KEY.publicKey }]);
      expect(config.ready).toBe(true);
    });

    it('accepts several comma-separated dev keys', () => {
      const other = codeReview.createDevBuilderKey();
      const config = codeReviewConfigFromEnv({ ...DEV, CODE_REVIEW_DEV_KEYS: ` ${DEV_KEY.publicKey} , ${other.publicKey}` });
      expect(config.trust.devKeys.map((k) => k.publicKey)).toEqual([DEV_KEY.publicKey, other.publicKey]);
    });

    it.each([
      ['Base mainnet by chain id', { NETWORK_CHAIN_ID: '8453' }],
      ['Base mainnet by network name', { DEPLOYMENT_NETWORK: 'base_mainnet' }],
      ['Base mainnet by name, whatever the chain id says', { DEPLOYMENT_NETWORK: 'base_mainnet', NETWORK_CHAIN_ID: '84532' }],
      ['an unknown chain (no NETWORK_CHAIN_ID)', { NETWORK_CHAIN_ID: undefined }],
      ['a chain id that is not a test chain', { NETWORK_CHAIN_ID: '1' }],
      ['an unparseable chain id', { NETWORK_CHAIN_ID: '84532abc' }]
    ])('dev trust is refused on %s: code mode is off', (_label, change) => {
      const config = codeReviewConfigFromEnv({ ...DEV, ...change });
      expect(config.trust.mode).toBe('dev');
      expect(config.trust.refused).toEqual(expect.any(String));
      expect(config.trust.devKeys).toEqual([]);
      expect(config.ready).toBe(false);
    });

    it('dev trust without keys is refused', () => {
      const config = codeReviewConfigFromEnv({ ...DEV, CODE_REVIEW_DEV_KEYS: '' });
      expect(config.trust.refused).toMatch(/CODE_REVIEW_DEV_KEYS/);
      expect(config.ready).toBe(false);
    });

    it('dev trust with a key common cannot read is refused', () => {
      const config = codeReviewConfigFromEnv({ ...DEV, CODE_REVIEW_DEV_KEYS: 'not-a-key' });
      expect(config.trust.refused).toMatch(/CODE_REVIEW_DEV_KEYS/);
      expect(config.ready).toBe(false);
    });

    it('dev keys without CODE_REVIEW_TRUST=dev are ignored (production trust never takes caller keys)', () => {
      const config = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_DEV_KEYS: DEV_KEY.publicKey });
      expect(config.trust).toEqual({ mode: 'production', devKeys: [], refused: null });
    });

    it('an unknown trust mode refuses code mode rather than guessing', () => {
      const config = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_TRUST: 'devel' });
      expect(config.trust.refused).toMatch(/CODE_REVIEW_TRUST/);
      expect(config.ready).toBe(false);
    });

    it('CODE_REVIEW_TRUST=production is the default spelled out', () => {
      expect(codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_TRUST: 'production' }).trust.mode).toBe('production');
    });
  });

  describe('the deadline and the server timeout (A4b)', () => {
    it('the deadline is 780 s and the AI Node the default URL unless set', () => {
      const config = codeReviewConfigFromEnv(READY);
      expect(config.deadlineMs).toBe(780000);
      expect(config.aiNode.url).toBe('http://localhost:3000/');
      expect(config.ready).toBe(true);
    });

    // Dispatcher TODO item 16: a commit may work longer when its round says there is time, up to this.
    it('CODE_REVIEW_MAX_DEADLINE_MS: 7,140 s when unset (the longest round less the commit reserve), a ceiling from the fixed deadline to a day less the commit reserve when set', () => {
      expect(codeReviewConfigFromEnv({ ...READY }).maxDeadlineMs).toBe(7140000);
      expect(codeReviewConfigFromEnv({ ...READY }).ready).toBe(true);
      expect(codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_DEADLINE_MS: '600000' }).maxDeadlineMs).toBe(7140000);
      const lowered = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_MAX_DEADLINE_MS: '780000' });
      expect(lowered.maxDeadlineMs).toBe(780000);
      expect(lowered.deadlineMs).toBe(780000);
      expect(lowered.ready).toBe(true);
      expect(codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_MAX_DEADLINE_MS: '86340000' }).maxDeadlineMs).toBe(86340000);
      for (const bad of ['779999', '86340001', 'long', '-1', '1e7', ' ']) {
        const config = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_MAX_DEADLINE_MS: bad });
        expect(config.maxDeadlineMs).toBe(7140000);
        if (bad.trim() !== '') {
          expect(config.ready).toBe(false);
          expect(config.problems.join(' ')).toMatch(/CODE_REVIEW_MAX_DEADLINE_MS/);
        }
      }
    });

    it('CODE_REVIEW_DEADLINE_MS and AI_NODE_URL set them', () => {
      const config = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_DEADLINE_MS: '600000', AI_NODE_URL: 'http://127.0.0.1:3000' });
      expect(config.deadlineMs).toBe(600000);
      expect(config.aiNode.url).toBe('http://127.0.0.1:3000/');
      expect(config.ready).toBe(true);
    });

    it.each([
      ['not a number', 'soon'],
      ['zero', '0'],
      ['negative', '-5'],
      ['a fraction', '1.5'],
      ['with a unit', '780s'],
      ['past the job\'s 840 s less the commit reserve, whatever SERVER_TIMEOUT says', '780001']
    ])('a deadline that is %s refuses code mode, never a guess', (_label, value) => {
      const config = codeReviewConfigFromEnv({ ...READY, CODE_REVIEW_DEADLINE_MS: value, SERVER_TIMEOUT: '900000' });
      expect(config.ready).toBe(false);
      expect(config.problems.join(' ')).toMatch(/CODE_REVIEW_DEADLINE_MS/);
    });

    it('an AI_NODE_URL that is not a URL refuses code mode', () => {
      const config = codeReviewConfigFromEnv({ ...READY, AI_NODE_URL: 'nope' });
      expect(config.ready).toBe(false);
      expect(config.problems.join(' ')).toMatch(/AI_NODE_URL/);
    });

    it('SERVER_TIMEOUT below the deadline plus the 60 s commit reserve refuses code mode: the socket would close first', () => {
      const config = codeReviewConfigFromEnv({ ...READY, SERVER_TIMEOUT: '300000' });
      expect(config.ready).toBe(false);
      expect(config.problems.join(' ')).toMatch(/SERVER_TIMEOUT/);
      expect(codeReviewConfigFromEnv({ ...READY, SERVER_TIMEOUT: '839999' }).ready).toBe(false);
      expect(codeReviewConfigFromEnv({ ...READY, SERVER_TIMEOUT: '840000' }).ready).toBe(true);
    });

    it('a shorter deadline fits a shorter SERVER_TIMEOUT', () => {
      expect(codeReviewConfigFromEnv({ ...READY, SERVER_TIMEOUT: '360000', CODE_REVIEW_DEADLINE_MS: '300000' }).ready).toBe(true);
    });

    it('none of it is a problem while code review is off', () => {
      const config = codeReviewConfigFromEnv({ SERVER_TIMEOUT: '300000', CODE_REVIEW_DEADLINE_MS: 'soon' });
      expect(config.problems).toEqual(['CODE_REVIEW_ENABLED is not true']);
    });

    it('the token is read at the call and never kept on the object', () => {
      const config = codeReviewConfigFromEnv(READY);
      expect(config.runner.readToken()).toBe(TOKEN);
      expect(JSON.stringify(config)).not.toContain(TOKEN);
    });
  });

  describe('describeCodeReviewConfig (for /health)', () => {
    it('reports the trust mode, readiness and problems without secrets', () => {
      const description = describeCodeReviewConfig(codeReviewConfigFromEnv(DEV));
      expect(description).toEqual({
        enabled: true,
        ready: true,
        runnerConfigured: true,
        commonVersion: PINNED,
        trust: 'dev',
        devKeyCount: 1,
        chainId: 84532,
        network: null,
        deadlineMs: 780000,
        maxDeadlineMs: 7140000,
        problems: []
      });
      const text = JSON.stringify(description);
      expect(text).not.toContain(TOKEN);
      expect(text).not.toContain('127.0.0.1');
    });

    it('shows refused dev trust as "dev-refused"', () => {
      const description = describeCodeReviewConfig(codeReviewConfigFromEnv({ ...DEV, NETWORK_CHAIN_ID: '8453' }));
      expect(description.trust).toBe('dev-refused');
      expect(description.ready).toBe(false);
      expect(description.problems.join(' ')).toMatch(/mainnet/);
    });
  });
});
