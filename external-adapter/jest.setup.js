// Load environment variables from .env file (if it exists)
try {
  require('dotenv').config();
} catch (e) {
  // .env file might not exist in repository folder, that's ok
}

// Set required environment variables for testing
process.env.OPERATOR_ADDR = process.env.OPERATOR_ADDR || '0xD47932CaC22d4F5557733619b83114CF82e3bF52';
process.env.TEST_MODE = 'false';

// Test fixtures only; production has no missing-token bypass.
process.env.AI_NODE_API_TOKEN = process.env.AI_NODE_API_TOKEN || 'test-ai-token-'.padEnd(64, 'a');
process.env.EA_API_TOKEN = process.env.EA_API_TOKEN || 'test-ea-token-'.padEnd(64, 'e');

// The commit store is on disk: each test file gets its own empty directory, never the repository's.
if (!process.env.COMMIT_STORE_DIR) {
  const os = require('os'); const fs = require('fs'); const path = require('path');
  process.env.COMMIT_STORE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'ea-commit-store-test-'));
}

// Tests of failed fetches expect the failure at once; production keeps trying for 60 s
// (services/persistentFetch.js, tested on its own with an injected clock).
process.env.EA_FETCH_PERSIST_MS = process.env.EA_FETCH_PERSIST_MS || '0';
