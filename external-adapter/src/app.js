/**
 * @fileoverview The adapter's HTTP routes, apart from the server (index.js),
 * so tests can drive them.
 *
 *   POST /evaluate  the Chainlink bridge's call (handlers/evaluateHandler.js), and the health job's
 *                   (a body with data.healthKey: health/healthHandler.js) and the pause job's
 *                   (data.pauseKey: the same file)
 *   GET  /version   version self-report for the doctor and debugging
 *   GET  /health    liveness, the code-review mode (trust, readiness) and the canary fault switch
 */

const http = require('http');
const express = require('express');
const { requireServiceAuth } = require('./utils/serviceAuth');
const { collectVersionInfo } = require('./utils/versionInfo');
const { getCodeReviewConfig, describeCodeReviewConfig } = require('./codeReview/config');
const { describeCanaryFault } = require('./canaryFault');
const { serverTimeoutMs } = require('./utils/serverTimeout');
const { createHealthHandler, isHealthRequest, createPauseHandler, isPauseRequest } = require('./health/healthHandler');
const { createAsyncRuns } = require('./services/asyncRuns');

const SERVICE = 'verdikta-external-adapter';

/**
 * Whether a request comes from this host. /version is unauthenticated (the doctor, the watchdog and
 * the firewall's bridge probe call it without a credential), and the adapter listens on every
 * interface because the Chainlink container reaches it over the host's address: its detail
 * (versions, the release stamp, queue and cache counters, the code-review and canary settings) is
 * for the operator's own tools, which run on the host. Anyone else gets liveness only
 * (review 2026-12-09). The address is the socket's: no forwarding header is read.
 */
function isLocalPeer(req) {
  const address = (req && req.socket && req.socket.remoteAddress) || '';
  return address === '::1' || /^127\./.test(address) || /^::ffff:127\./i.test(address);
}

/**
 * @param {{ evaluateHandler?: Function, healthHandler?: Function, asyncRuns?: object }} [options]
 * @returns {import('express').Express}
 */
function createApp(options = {}) {
  const evaluateHandler = (typeof options === 'function' ? options : options.evaluateHandler) || require('./handlers/evaluateHandler');
  // Whether the arbiter can evaluate (health/readiness.js): index.js passes the running state.
  const readiness = (typeof options === 'object' && options.readiness) || null;
  const healthHandler = (typeof options === 'object' && options.healthHandler) ||
    createHealthHandler({ logger: evaluateHandler.logger, readiness });
  const pauseHandler = (typeof options === 'object' && options.pauseHandler) ||
    createPauseHandler({ logger: evaluateHandler.logger, readiness });
  const asyncRuns = (typeof options === 'object' && options.asyncRuns) ||
    createAsyncRuns({ evaluate: evaluateHandler, logger: evaluateHandler.logger });
  const localPeer = (typeof options === 'object' && options.isLocalPeer) || isLocalPeer;
  const app = express();
  app.disable('x-powered-by');

  // Version self-report for local ops tooling (arbiter-doctor) and debugging.
  // The same block is embedded in every justification uploaded to IPFS.
  app.get('/version', (req, res) => {
    if (!localPeer(req)) return res.json({ service: SERVICE, status: 'ok' });
    res.json({
      service: SERVICE,
      ...collectVersionInfo(),
      uptimeSeconds: Math.floor(process.uptime()),
      // #69: shared/cached IPFS fetches (hits, in-flight reuses, entries, bytes)
      ipfsFetchCache: evaluateHandler.fetchCache ? evaluateHandler.fetchCache.stats() : null,
      asyncEvaluations: asyncRuns.stats(),
      codeReview: describeCodeReviewConfig(getCodeReviewConfig()),
      canaryFault: describeCanaryFault(),
      // can this arbiter evaluate, and if not why (health/readiness.js); null when not running
      readiness: readiness ? readiness.describe() : null
    });
  });

  // Liveness, and whether code-review mode is on and under which trust: an
  // arbiter in dev trust says so here (build plan assumption A6).
  app.get('/health', (req, res) => {
    res.json({
      status: 'ok',
      service: SERVICE,
      codeReview: describeCodeReviewConfig(getCodeReviewConfig()),
      canaryFault: describeCanaryFault(),
      // only whether it can evaluate; the reason and the models are for this host (/version)
      ready: readiness ? readiness.status().ready : true
    });
  });

  // The service credential is checked before JSON parsing or either evaluation mode.
  app.post('/evaluate', requireServiceAuth, express.json(), async (req, res) => {
    res.set('Cache-Control', 'no-store');
    try {
      if (isHealthRequest(req.body)) {
        const result = await healthHandler(req.body);
        return res.status(result.statusCode || 200).json(result);
      }
      if (isPauseRequest(req.body)) {
        const result = await pauseHandler(req.body);
        return res.status(result.statusCode || 200).json(result);
      }
      // A commit the node asked to be answered asynchronously (its bridge task is async and it gave
      // a responseURL): answer "pending" now, evaluate in the background, resume the run when done.
      // The job is then free for other requests, a reveal above all (services/asyncRuns.js).
      if (asyncRuns.shouldDefer(req.body)) {
        const pending = asyncRuns.defer(req.body);
        if (pending) return res.status(200).json(pending);
        // every slot is busy and the queue is full: the run fails now instead of waiting past its round
        return res.status(503).json({ jobRunID: req.body?.id || 'unknown', status: 'errored', statusCode: 503, error: 'The arbiter is busy: too many evaluations are waiting' });
      }
      const result = await evaluateHandler(req.body);
      res.status(result.statusCode || 200).json(result);
    } catch (error) {
      res.status(500).json({
        jobRunID: req.body?.id || 'unknown',
        status: 'errored',
        statusCode: 500,
        error: 'Evaluation failed'
      });
    }
  });

  // Error handling middleware
  app.use((err, req, res, next) => {
    const status = err.type === 'entity.too.large' ? 413 : 400;
    res.status(status).json({
      jobRunID: req.body?.id || 'unknown',
      status: 'errored',
      statusCode: status,
      error: 'Invalid request body'
    });
  });

  return app;
}

/**
 * The HTTP server around the app, with its connection limit and socket timeout.
 * @param {import('express').Express} app
 * @param {object} [env]
 * @returns {import('http').Server}
 */
function createHttpServer(app, env = process.env) {
  const server = http.createServer(app);
  server.maxConnections = 1000;        // Handle more concurrent connections
  server.timeout = serverTimeoutMs(env);
  return server;
}

module.exports = { createApp, createHttpServer, serverTimeoutMs, isLocalPeer };
