/**
 * @jest-environment node
 */
// Review 2026-12-02: mammoth, pdf-parse and textract ran inside the server. A 62 KB DOCX froze every
// request for 13 s and added 1.3 GiB, a 245 KB one aborted the process, and the extraction timeout
// could not fire while the parser held the event loop. They now run in a child process with a
// memory and time limit (src/lib/text-extraction/isolated.ts, extract-worker.js).

import JSZip from 'jszip';
import { textExtractor } from '../../src/lib/text-extraction/text-extractor';
import { runIsolated, extractionLimits } from '../../src/lib/text-extraction/isolated';
import { pdfPageCount } from '../../src/lib/attachments/pdfInfo';
import { buildPdf } from '../../test-support/pdf-fixture';

const DOCX = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';

/** A minimal DOCX whose body is `paragraphs` (each already XML). */
async function buildDocx(body: string): Promise<Buffer> {
  const zip = new JSZip();
  zip.file('[Content_Types].xml', '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>' +
    '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>');
  zip.file('_rels/.rels', '<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
    '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>');
  zip.file('word/document.xml', '<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' +
    body + '</w:body></w:document>');
  return zip.generateAsync({ type: 'nodebuffer', compression: 'DEFLATE', compressionOptions: { level: 9 } });
}
const paragraph = (text: string) => `<w:p><w:r><w:t>${text}</w:t></w:r></w:p>`;

/** The longest the event loop went without running a 20 ms timer while `work` was pending. */
async function longestStall<T>(work: Promise<T>): Promise<{ stall: number; outcome: T | Error }> {
  let last = Date.now();
  let stall = 0;
  const probe = setInterval(() => { const now = Date.now(); stall = Math.max(stall, now - last); last = now; }, 20);
  const outcome = await work.catch((error: Error) => error);
  clearInterval(probe);
  return { stall, outcome };
}

jest.setTimeout(120_000);

describe('document parsers run in a child process', () => {
  beforeAll(() => {
    jest.spyOn(console, 'log').mockImplementation(() => {});
    jest.spyOn(console, 'warn').mockImplementation(() => {});
    jest.spyOn(console, 'error').mockImplementation(() => {});
  });
  afterAll(() => jest.restoreAllMocks());

  test('an ordinary DOCX and an ordinary PDF are read as before', async () => {
    const docx = await textExtractor.extractText(await buildDocx(paragraph('The work was delivered on time.')), DOCX);
    expect(docx.success).toBe(true);
    expect(docx.content).toBe('The work was delivered on time.');

    const pdf = buildPdf(['Page one of the report', 'Page two of the report']);
    const read = await textExtractor.extractText(pdf, 'application/pdf');
    expect(read.success).toBe(true);
    expect(read.content).toContain('Page one of the report');
    expect(read.content).toContain('Page two of the report');
    await expect(pdfPageCount(pdf)).resolves.toBe(2);
    await expect(pdfPageCount(Buffer.from('%PDF-1.4 not really'))).resolves.toBeNull();
  });

  test('a small DOCX that unpacks to 24 MiB of XML ends its own process, not this one', async () => {
    const bomb = await buildDocx(paragraph('A').repeat(700_000));         // about 24 MiB of XML
    expect(bomb.length).toBeLessThan(200 * 1024);
    const limits = { ...extractionLimits({}), heapMb: 64, timeoutMs: 60_000 };
    const { stall, outcome } = await longestStall(runIsolated('mammoth', bomb, DOCX, limits));
    expect(outcome).toBeInstanceOf(Error);
    expect((outcome as Error).message).toMatch(/ended without an answer|was stopped/);
    expect(stall).toBeLessThan(2000);                                      // this process kept answering throughout
  });

  test('the extractor reports such a file as one whose text could not be extracted', async () => {
    const before = { ...process.env };
    process.env.AI_NODE_EXTRACT_HEAP_MB = '64';
    try {
      const result = await textExtractor.extractText(await buildDocx(paragraph('A').repeat(700_000)), DOCX);
      expect(result.success).toBe(false);
      expect(result.content).toMatch(/^Unable to extract text from /);
    } finally {
      process.env = before;
    }
  });

  test('a parser still running at the time limit is killed', async () => {
    const pdf = buildPdf(['slow']);
    const started = Date.now();
    await expect(runIsolated('pdf-parse', pdf, 'application/pdf', { ...extractionLimits({}), timeoutMs: 1 }))
      .rejects.toThrow(/took longer than 1 ms and was stopped/);
    expect(Date.now() - started).toBeLessThan(5000);
  });

  test('a parser over the memory limit is killed', async () => {
    const bomb = await buildDocx(paragraph('A').repeat(700_000));
    await expect(runIsolated('mammoth', bomb, DOCX, { ...extractionLimits({}), rssMb: 80, heapMb: 2048, timeoutMs: 60_000 }))
      .rejects.toThrow(/used more than 80 MiB of memory and was stopped/);
  });

  test('more files than AI_NODE_EXTRACT_CONCURRENCY wait their turn and are all read', async () => {
    const limits = { ...extractionLimits({}), concurrency: 2 };
    const docs = await Promise.all([1, 2, 3, 4, 5].map(n => buildDocx(paragraph(`document ${n}`))));
    const texts = await Promise.all(docs.map(doc => runIsolated('mammoth', doc, DOCX, limits).then(r => r.text.trim())));
    expect(texts).toEqual([1, 2, 3, 4, 5].map(n => `document ${n}`));
  });

  test('the limits come from the environment, with defaults', () => {
    expect(extractionLimits({})).toEqual({ heapMb: 512, rssMb: 1024, timeoutMs: 60_000, concurrency: 2 });
    expect(extractionLimits({ AI_NODE_EXTRACT_HEAP_MB: '256', AI_NODE_EXTRACT_RSS_MB: 'lots', AI_NODE_EXTRACT_TIMEOUT_MS: '0', AI_NODE_EXTRACT_CONCURRENCY: '4' }))
      .toEqual({ heapMb: 256, rssMb: 1024, timeoutMs: 60_000, concurrency: 4 });
  });
});
