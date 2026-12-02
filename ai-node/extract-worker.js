'use strict';
/**
 * Runs one document parser on one file, in a process of its own.
 *
 * Started by src/lib/text-extraction/isolated.ts, which says why: mammoth, pdf-parse and textract
 * do their work synchronously and in memory, on a file a stranger wrote, so they run here, where a
 * freeze or an out-of-memory abort ends this process and not the AI node.
 *
 *   node extract-worker.js <mammoth|pdf-parse|pdf-pages|textract> <mime type>
 *   stdin: the file's bytes        fd 3: one JSON object, {ok: true, text, numpages?} or {ok: false, error}
 *
 * The answer goes to fd 3 because the libraries print to stdout. This file is plain JavaScript,
 * read from the install directory at run time: it is not part of the Next.js build.
 */
const fs = require('fs');
const { promisify } = require('util');

const MAX_TEXT_CHARS = 2000000;   // 20 times what the extractor keeps (types.ts maxExtractedLength)

function answer(value) {
  try { fs.writeSync(3, JSON.stringify(value)); } catch (_error) { /* the parent is gone */ }
}

async function run(library, mimeType, buffer) {
  if (library === 'mammoth') {
    const result = await require('mammoth').extractRawText({ buffer });
    return { text: result.value };
  }
  if (library === 'pdf-parse' || library === 'pdf-pages') {
    // by its library file, and as a plain Uint8Array: format-handlers/pdf-handler.ts says why
    const pdfParse = require('pdf-parse/lib/pdf-parse.js');
    const bytes = new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.length);
    const options = library === 'pdf-pages' ? { max: 1, pagerender: async () => '' } : { max: 0 };
    const data = await pdfParse(bytes, options);
    return { text: library === 'pdf-pages' ? '' : data.text, numpages: data.numpages };
  }
  if (library === 'textract') {
    const textract = require('textract');
    return { text: await promisify(textract.fromBufferWithMime)(mimeType, buffer) };
  }
  throw new Error(`unknown library ${library}`);
}

(async () => {
  const [library, mimeType] = process.argv.slice(2);
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  const out = await run(library, mimeType, Buffer.concat(chunks));
  out.text = String(out.text === undefined || out.text === null ? '' : out.text).slice(0, MAX_TEXT_CHARS);
  answer({ ok: true, ...out });
})().catch((error) => {
  answer({ ok: false, error: String((error && error.message) || error).slice(0, 500) });
}).finally(() => process.exit(0));
