#!/usr/bin/env node
'use strict';

require('dotenv').config();

const fs = require('fs');
const path = require('path');
const { program } = require('commander');
const chalk = require('chalk');
const { loadScenarios } = require('./scenario-loader');
const Reporter = require('./reporter');
const { runL2 } = require('./l2/run-l2');
const { runL4 } = require('./l4/run-l4');

const CONFIG_FILE = path.join(__dirname, '..', 'config', 'e2e-config.json');

/** Merge config file, environment overrides, and CLI options into one config. */
function buildConfig(cliOpts = {}) {
  const base = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
  return {
    ...base,
    adapterUrl: cliOpts.adapterUrl || process.env.ADAPTER_URL || base.adapterUrl,
    aiNodeUrl: process.env.AI_NODE_URL || base.aiNodeUrl,
    ipfs: {
      ...base.ipfs,
      // Try our own Pinata pin first (always immediately available since we
      // just uploaded it there), then public gateways as fallback — public
      // gateways can have propagation delay or rate-limit fresh pins.
      gateways: process.env.IPFS_GATEWAY ? [process.env.IPFS_GATEWAY] : base.ipfs.gateways,
      checkJustificationFetch: process.env.E2E_SKIP_IPFS_CHECK === 'true'
        ? false
        : base.ipfs.checkJustificationFetch,
    },
    mockAi: {
      ...base.mockAi,
      port: parseInt(process.env.MOCK_AI_PORT || base.mockAi.port, 10),
    },
  };
}

async function executeL2(cliOpts) {
  const cfg = buildConfig(cliOpts);
  const mock = cliOpts.real ? false : true; // default to mock unless --real given
  const ids = cliOpts.scenario ? cliOpts.scenario.split(',').map((s) => s.trim()) : null;
  const scenarios = loadScenarios(cliOpts.scenarios, ids, { allowClaim: true, suite: cliOpts.suite || null });

  console.log(chalk.bold(`\nVerdikta E2E — L2 (${mock ? 'mock' : 'real'} AI) — ${scenarios.length} scenario(s)\n`));

  const reporter = new Reporter();
  await runL2(cfg, scenarios, {
    mock,
    reporter,
    assertWinner: cliOpts.assertWinner,
    bootAdapter: cliOpts.bootAdapter,
  });
  reporter.printConsole();

  if (cliOpts.report) reporter.writeJson(cliOpts.report);
  if (cliOpts.junit) reporter.writeJUnit(cliOpts.junit);

  process.exit(reporter.failed === 0 ? 0 : 1);
}

async function executeL4(cliOpts) {
  const cfg = buildConfig(cliOpts);
  // CI passes the dispatch inputs as L4_* environment variables; flags win.
  const scenarioIds = cliOpts.scenario || process.env.L4_SCENARIO || '';
  const ids = scenarioIds ? scenarioIds.split(',').map((s) => s.trim()).filter(Boolean) : null;
  // manualOnly scenarios (paid juries, external packages) and L4 claim scenarios run here only
  // when named; the nightly names none, so it runs the project's own archives. runL4 holds a
  // claim scenario to the canary class before anything else.
  const scenarios = loadScenarios(cliOpts.scenarios, ids, { allowManualOnly: true, allowL4Claim: true });

  console.log(chalk.bold(`\nVerdikta E2E — L4 (live testnet) — ${scenarios.length} scenario(s)\n`));

  const reporter = new Reporter();
  await runL4(cfg, scenarios, {
    reporter,
    assertWinner: cliOpts.assertWinner,
    classId: cliOpts.classId,
    // the protocol and the aggregator: flags, then L4_PROTOCOL / L4_AGGREGATOR_ADDRESS (runL4 reads those)
    protocol: cliOpts.protocol,
    aggregator: cliOpts.aggregator,
    expectCommon: cliOpts.expectCommon || process.env.L4_EXPECT_COMMON || undefined,
    expectRelease: cliOpts.expectRelease || process.env.L4_EXPECT_RELEASE || undefined,
    expectFaultSwitch: cliOpts.expectFaultSwitch || process.env.L4_EXPECT_FAULT_SWITCH || undefined,
  });
  reporter.printConsole();

  if (cliOpts.report) reporter.writeJson(cliOpts.report);
  if (cliOpts.junit) reporter.writeJUnit(cliOpts.junit);

  process.exit(reporter.failed === 0 ? 0 : 1);
}

program
  .name('verdikta-e2e')
  .description('End-to-end tests for the Verdikta Arbiter node');

program
  .command('l2')
  .description('L2: off-chain arbiter pipeline (External Adapter → AI Node → IPFS)')
  .option('--mock', 'use the bundled deterministic mock AI Node (default)')
  .option('--real', 'use a real AI Node behind the External Adapter')
  .option('--boot-adapter', 'spawn the External Adapter automatically (turnkey; requires external-adapter deps + Pinata JWT)')
  .option('--adapter-url <url>', 'External Adapter base URL')
  .option('--scenario <ids>', 'comma-separated scenario ids to run')
  .option('--scenarios <file>', 'path to a scenarios JSON file')
  .option('--suite <name>', 'run a whole suite instead of naming scenarios (claim: the local claim pipeline; needs Docker, no secret)')
  .option('--assert-winner', 'in --real mode, also assert the winning outcome index')
  .option('--report <file>', 'write JSON report to file')
  .option('--junit <file>', 'write JUnit XML report to file')
  .action((opts) => executeL2(opts).catch((err) => {
    console.error(chalk.red(`\nL2 run failed: ${err.message}\n`));
    process.exit(1);
  }));

program
  .command('smoke')
  .description('Quick single-scenario check against the LIVE pipeline (real AI Node, structural assertions only) for post-deploy verification')
  .option('--adapter-url <url>', 'External Adapter base URL')
  .option('--scenario <id>', 'scenario id to run', 'canonical-vuln')
  .action((opts) => executeL2({
    real: true, // hit the real running arbiter, not the mock
    adapterUrl: opts.adapterUrl,
    scenario: opts.scenario,
  }).catch((err) => {
    console.error(chalk.red(`\nSmoke run failed: ${err.message}\n`));
    process.exit(1);
  }));

program
  .command('l4')
  .description('L4: live testnet acceptance (on-chain requestAIEvaluationWithApproval → getEvaluation; on v2 L4 also draws, closes and promotes its own rounds)')
  .option('--scenario <ids>', 'comma-separated scenario ids to run')
  .option('--scenarios <file>', 'path to a scenarios JSON file')
  .option('--assert-winner', 'also assert the winning outcome index (needs expectedWinnerIndex)')
  .option('--protocol <v1|v2>', 'the aggregator protocol (default: L4_PROTOCOL env, then config.l4.protocol). v2 is the dispatcher beacon branch: L4 sends drawJury / closeCommits / promote itself')
  .option('--aggregator <address>', 'the aggregator (default: L4_AGGREGATOR_ADDRESS env, then on a v1 run AGGREGATOR_ADDRESS env, then config.l4.aggregatorAddresses[protocol]); it must answer the protocol\'s interface or nothing is sent')
  .option('--class-id <id>', 'requested class (default: L4_CLASS_ID env, then config.l4.classId; the testnet canary class is 5555, and a claim scenario runs on nothing else)')
  .option('--expect-common <version>', 'fail unless every revealing arbiter reports this @verdikta/common version (default: L4_EXPECT_COMMON env)')
  .option('--expect-release <commit>', 'fail unless every revealing arbiter reports this release commit, prefix match (default: L4_EXPECT_RELEASE env)')
  .option('--expect-fault-switch <state>', 'a claim run: the canary fault switch every revealing arbiter must report, off (the default) or armed; a fault scenario needs armed (default: L4_EXPECT_FAULT_SWITCH env)')
  .option('--report <file>', 'write JSON report to file')
  .option('--junit <file>', 'write JUnit XML report to file')
  .action((opts) => executeL4(opts).catch((err) => {
    console.error(chalk.red(`\nL4 run failed: ${err.message}\n`));
    process.exit(1);
  }));

program.parseAsync(process.argv);
