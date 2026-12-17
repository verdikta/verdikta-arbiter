'use strict';

// Optional, publisher-side only. Run behind HTTPS with a separate config
// containing no signing key. A supplied key is never a trust anchor.
const fs = require('node:fs');
const path = require('node:path');
const express = require('express');
const { read, write } = require('../../../ai-node/src/lib/model-updates/policy');
const { verify, digest } = require('../../../ai-node/src/lib/model-updates/catalog');

function accept(conf, envelope, now = Date.now()) {
  const d = envelope.data;
  if (!/^0x[a-f0-9]{40}$/.test(d.operator) || !/^[a-f0-9]{64}$/.test(d.hash) ||
      !Array.isArray(d.jobs) || !d.jobs.length || !d.jobs.every(j=>/^0x[a-f0-9]{64}$/.test(j)) ||
      typeof d.pass !== 'boolean' || !Number.isSafeInteger(d.at) || d.at > now || now-d.at >= 86400000) return 400;
  const delegate = conf.delegates[d.operator];
  if (!delegate || !conf.hashes.includes(d.hash)) return 403;
  const dir = conf.reportDirectory;
  const kind = 'verdikta-ready-v1';
  if (!delegate.publicKey) {
    // One pending public key per pre-listed operator. Require the owner to
    // confirm its fingerprint independently before adding it to delegates.
    const publicKey = envelope.publicKey;
    if (typeof publicKey !== 'string' || !/^-----BEGIN PUBLIC KEY-----\n[A-Za-z0-9+/=]+\n-----END PUBLIC KEY-----\n?$/.test(publicKey)) return 403;
    verify(envelope, publicKey, kind);
    const pending = path.join(dir, d.operator + '.pending.json');
    if (!fs.existsSync(pending)) write(pending,{operator:d.operator,publicKey});
    return read(pending).publicKey === publicKey ? 202 : 409;
  }
  verify(envelope, delegate.publicKey, kind);
  const file = path.join(dir,d.operator + '-' + d.hash + '.json');
  if (fs.existsSync(file)) {
    const previous = read(file);
    if (previous.data.at > d.at ||
        (previous.data.at === d.at && digest(previous.data) !== digest(d))) return 409;
  }
  write(file,{kind,data:d,signature:envelope.signature});
  return 204;
}

function inbox(file) {
  const app = express();
  app.disable('x-powered-by');
  app.post('/reports', express.json({limit:'64kb',inflate:false}), (req,res)=>{
    try {
      res.sendStatus(accept(read(file),req.body));
    } catch {
      res.sendStatus(400);
    }
  });
  app.use((err,req,res,next)=>res.sendStatus(400));
  return app;
}

if (require.main === module) {
  const file = process.argv[2];
  const conf = read(file);
  if (!path.isAbsolute(conf.reportDirectory) || !fs.statSync(conf.reportDirectory).isDirectory()) {
    throw new Error('Configure a private absolute reportDirectory.');
  }
  inbox(file).listen(8383,'127.0.0.1');
}
module.exports = {inbox,accept};
