// The route /api/rank-and-justify is bundled by webpack, which fails a whole route on one module it cannot resolve,
// even inside a function nothing calls. unzipper 0.12 (through @verdikta/common from 1.10.0-beacon.2) requires
// '@aws-sdk/client-s3' in Open.s3_v3; with the pin moved and no external for it, every request answered 500 while
// the unit tests, which do not bundle, passed. This holds the externals in next.config.mjs to what unzipper names.
import fs from 'fs';
import path from 'path';

const ROOT = path.resolve(__dirname, '../../..');
const BUILTIN = new Set(require('module').builtinModules as string[]);

/** Every bare module name unzipper's own files require. */
function unzipperRequires(): string[] {
  const dir = path.dirname(require.resolve('unzipper/package.json'));
  const names = new Set<string>();
  const walk = (at: string) => {
    for (const entry of fs.readdirSync(at, { withFileTypes: true })) {
      if (entry.name === 'node_modules') continue;
      const file = path.join(at, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (entry.name.endsWith('.js')) {
        for (const m of fs.readFileSync(file, 'utf8').matchAll(/require\(\s*['"]([^'"./][^'"]*)['"]\s*\)/g)) names.add(m[1]);
      }
    }
  };
  walk(dir);
  return [...names].filter((name) => !BUILTIN.has(name.replace(/^node:/, '')));
}

const resolves = (name: string) => {
  try { require.resolve(name, { paths: [path.dirname(require.resolve('unzipper/package.json'))] }); return true; } catch { return false; }
};

describe('modules the bundled route names but does not have', () => {
  const config = fs.readFileSync(path.join(ROOT, 'next.config.mjs'), 'utf8');
  const missing = unzipperRequires().filter((name) => !resolves(name));

  it('unzipper names the optional S3 client, which is not installed', () => {
    expect(unzipperRequires().length).toBeGreaterThan(3);
    expect(missing).toContain('@aws-sdk/client-s3');
  });

  it('every module unzipper requires and this install lacks is a webpack external', () => {
    for (const name of missing) expect(config).toContain(`'${name}': 'commonjs ${name}'`);
  });
});
