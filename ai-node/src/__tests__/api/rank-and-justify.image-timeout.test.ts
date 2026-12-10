/**
 * @jest-environment node
 */
// Image normalization that runs out of time fails the request as a timeout: no scores, no
// jury call, and never the images as received (review 2026-12-09, second round, item 2).

import { POST } from '../../app/api/rank-and-justify/route';
import { LLMFactory } from '../../lib/llm/llm-factory';
import { ImageNormalizationTimeoutError, normalizeImageAttachments } from '../../lib/attachments/normalizeImages';

jest.mock('../../lib/llm/llm-factory');
jest.mock('../../lib/service-auth', () => ({ requireServiceAuth: () => null }));
jest.mock('../../lib/attachments/normalizeImages', () => ({
  ...jest.requireActual('../../lib/attachments/normalizeImages'),
  normalizeImageAttachments: jest.fn(),
}));
jest.mock('next/server', () => ({
  NextResponse: {
    json: jest.fn((data, options) => ({
      status: options?.status || 200,
      json: jest.fn().mockResolvedValue(data),
    })),
  },
}));

const PNG_1X1 = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

describe('POST /api/rank-and-justify when image normalization runs out of time', () => {
  beforeEach(() => {
    jest.spyOn(console, 'log').mockImplementation(() => {});
    jest.spyOn(console, 'warn').mockImplementation(() => {});
    jest.spyOn(console, 'error').mockImplementation(() => {});
  });

  afterEach(() => {
    jest.restoreAllMocks();
  });

  test('408 with timeout: true and no scores; no provider is called', async () => {
    (normalizeImageAttachments as jest.Mock).mockRejectedValueOnce(new ImageNormalizationTimeoutError(60_000, 61_234));
    const provider = { generateResponse: jest.fn(), supportsAttachments: jest.fn().mockReturnValue(true), generateResponseWithAttachments: jest.fn() };
    (LLMFactory.getProvider as jest.Mock).mockResolvedValue(provider);

    const response = await POST({
      json: async () => ({
        prompt: 'Does the screenshot show the feature?',
        outcomes: ['DONT_FUND', 'FUND'],
        models: [{ provider: 'OpenAI', model: 'gpt-5.6-sol', weight: 1 }],
        attachments: [PNG_1X1],
      }),
    } as unknown as Request);
    const body = await response.json();

    expect(response.status).toBe(408);
    expect(body).toMatchObject({
      error: 'Image normalization exceeded its 60000 ms time budget (elapsed: 61234 ms)',
      scores: [],
      justification: '',
      timeout: true, // the External Adapter does not retry a timeout (aiClient.js, retryable)
      error_type: 'image_normalization_timeout',
      timeoutLimit: 60_000,
    });
    expect(provider.generateResponse).not.toHaveBeenCalled();
    expect(provider.generateResponseWithAttachments).not.toHaveBeenCalled();
  });
});
