import { LLMProvider } from './llm-provider-interface';
import { ChatAnthropic } from "@langchain/anthropic";
import { modelConfig } from '../../config/models';
import {
  AnthropicChatParams,
  LEGACY_TEMPERATURE,
  MODERN_MAX_TOKENS,
  SAMPLING_FREE_PARAMS,
  acceptsSamplingParams,
  anthropicChatParams,
  anthropicClientOptions,
  anthropicControlParams,
  extractTextContent,
  isSamplingParamRejection,
} from './anthropic-request-params';
import { attachmentRequestError } from './attachment-errors';
import { claudeModelReadsPdf } from './pdf-support';
import { ProviderAttachment, notShownNote, partitionAttachments } from './provider-attachments';
import { CallControlOptions } from './llm-provider-interface';
import { JurorTransport, jurorTransportFor } from './juror-transport';
import { WebAccessOption, anthropicModelSupportsWebTools, pagesOutsideAllowedDomains, webMaxUses, webToolPlan, withWebAccessNote } from './web-access';
import { WebRetrieval, WebRetrievalListener, summarizeAnthropicWebBlocks, webToolsOff } from './web-retrieval';

type ChatInput = Parameters<ChatAnthropic['invoke']>[0];

const SUPPORTED_IMAGE_FORMATS = ['image/jpeg', 'image/png', 'image/webp', 'image/gif'];

/** Beta header for the web_fetch server tool (web_search needs none). */
export const ANTHROPIC_WEB_FETCH_BETA = 'web-fetch-2025-09-10';

/** Page text one web_fetch may add to the context: bounds what a long page costs the operator. */
export const WEB_FETCH_MAX_CONTENT_TOKENS = 25000;

/** A server-tool turn can stop with pause_turn; it is resumed at most this many times. */
const MAX_PAUSE_CONTINUATIONS = 3;

export class AnthropicProvider implements LLMProvider {
  private apiKey: string;
  private readonly providerName = 'Anthropic';
  private models: Array<{ name: string; supportsImages: boolean; supportsAttachments: boolean }>;

  constructor(apiKey: string = process.env.ANTHROPIC_API_KEY || '') {
    this.apiKey = apiKey;
    if (!this.apiKey) {
      console.warn('ANTHROPIC_API_KEY is not set. Anthropic provider may not work correctly.');
    }
    this.models = modelConfig.anthropic;
  }

  async getModels(): Promise<Array<{ name: string; supportsImages: boolean; supportsAttachments: boolean }>> {
    return this.models.map(model => ({
      ...model,
      supportsAttachments: model.supportsImages
    }));
  }

  supportsImages(model: string): boolean {
    const modelInfo = this.models.find(m => m.name === model);
    return modelInfo ? modelInfo.supportsImages : false;
  }

  async generateResponse(prompt: string, model: string, options?: WebAccessOption & CallControlOptions): Promise<string> {
    if (!this.apiKey) {
      throw new Error('ANTHROPIC_API_KEY is not set');
    }
    const web = options?.webAccess !== false ? webToolPlan(prompt) : null;
    if (web?.use && anthropicModelSupportsWebTools(model)) {
      const answer = await this.tryWebTools(model, [{ type: 'text', text: withWebAccessNote(prompt, web.allowedDomains) }], web.allowedDomains, options?.onWebRetrieval);
      if (answer !== null) return answer;
    }
    return this.invokeText(model, prompt, options);
  }

  private createChat(model: string, params: AnthropicChatParams, controls?: CallControlOptions, transport?: JurorTransport | null): ChatAnthropic {
    // Sampling parameters are chosen per model (anthropic-request-params.ts):
    // Claude ≤ 4.6 gets temperature 0.7 as always; Opus 4.7+ / Claude 5 reject
    // temperature, top_p and top_k with a 400, so they get none. LangChain only
    // sends a field when it is set, so nothing else has to be "disabled" here.
    const fields = {
      anthropicApiKey: this.apiKey,
      modelName: model,
      ...params,
      ...anthropicClientOptions(controls, Date.now(), transport?.dispatcher),
    };
    // The SDK types fetchOptions for every runtime's RequestInit at once; the dispatcher is Node's.
    return new ChatAnthropic(fields as ConstructorParameters<typeof ChatAnthropic>[0]);
  }

  /**
   * Invoke a chat model and return its text. If the API still rejects a sampling
   * parameter (a model the version rule mis-classified, or one that changed its
   * rules), the call is retried once without any — so a parameter we do not need
   * can never take a jury member down.
   */
  private async invokeText(model: string, input: ChatInput, controls?: CallControlOptions): Promise<string> {
    // Code mode (controls given): the envelope's max tokens, effort, and an AbortSignal
    // that cancels the HTTP request (LangChain hands call-option signals to the SDK).
    const controlParams = anthropicControlParams(model, controls);
    const params = { ...anthropicChatParams(model), ...controlParams };
    const invoke = (chat: ChatAnthropic) =>
      controls?.signal ? chat.invoke(input, { signal: controls.signal }) : chat.invoke(input);
    // A juror's call holds past undici's 300 s default limits (juror-transport.ts); the
    // sampling-parameter retry below shares it, inside the same deadline.
    const transport = jurorTransportFor(controls);
    try {
      const response = await invoke(this.createChat(model, params, controls, transport));
      return extractTextContent(response.content);
    } catch (error: any) {
      if (params.temperature === undefined || !isSamplingParamRejection(error)) {
        throw error;
      }
      console.warn(`[${this.providerName}] ${model} rejected a sampling parameter (${error.message}); retrying without sampling parameters`);
      const response = await invoke(this.createChat(model, { ...SAMPLING_FREE_PARAMS, ...controlParams }, controls, transport));
      return extractTextContent(response.content);
    } finally {
      transport?.close();
    }
  }

  async generateResponseWithImage(prompt: string, model: string, base64Image: string, mediaType: string = 'image/jpeg'): Promise<string> {
    if (!this.supportsImages(model)) {
      throw new Error(`[${this.providerName}] Model ${model} does not support image inputs.`);
    }
    if (!this.apiKey) {
      throw new Error(`[${this.providerName}] ANTHROPIC_API_KEY is not set`);
    }
    if (!SUPPORTED_IMAGE_FORMATS.includes(mediaType)) {
      throw new Error(`[${this.providerName}] Model ${model}: Unsupported image format: ${mediaType}. Supported formats are: JPEG, PNG, WEBP, and GIF.`);
    }

    const dataUrl = `data:${mediaType};base64,${base64Image}`;

    return this.invokeText(model, [{
      role: "user",
      content: [
        { type: "text", text: prompt },
        {
          type: "image_url",
          image_url: { url: dataUrl }
        }
      ]
    }]);
  }

  async initialize(): Promise<void> {
    // No asynchronous initialization needed
    return Promise.resolve();
  }

  async generateResponseWithAttachments(
    prompt: string, 
    model: string, 
    attachments: ProviderAttachment[],
    options?: { reasoning?: { effort?: 'low' | 'medium' | 'high' }, verbosity?: 'low' | 'medium' | 'high' } & WebAccessOption
  ): Promise<string> {
    if (!this.supportsAttachments(model)) {
      throw new Error(`[${this.providerName}] Model ${model} does not support attachments.`);
    }
    if (!this.apiKey) {
      throw new Error(`[${this.providerName}] ANTHROPIC_API_KEY is not set`);
    }

    // PDFs go in as document blocks for every model that reads them (pdf-support.ts).
    // Anything this request cannot carry is named in the prompt, never left out silently:
    // a PDF for a model that does not read them, or a document that was not turned into text.
    const { pdfs: pdfAttachments, inline: otherAttachments, notShown } =
      partitionAttachments(attachments, claudeModelReadsPdf(model));
    const note = notShownNote(notShown, `${this.providerName} ${model}`);
    if (note) {
      console.warn(`[${this.providerName}] ${notShown.length} attachment(s) cannot be sent to ${model}; the prompt says so`);
    }
    const noteBlocks = note ? [{ type: "text", text: note }] : [];

    // Links in the request are opened by Anthropic's web tools; same inputs as below.
    const web = webToolPlan(prompt, attachments);
    if (web.use && anthropicModelSupportsWebTools(model)) {
      const blocks = [...this.nativeContentBlocks(model, withWebAccessNote(prompt, web.allowedDomains), pdfAttachments, otherAttachments), ...noteBlocks];
      const answer = await this.tryWebTools(model, blocks, web.allowedDomains, options?.onWebRetrieval);
      if (answer !== null) return answer;
    }

    // The direct client carries the document blocks
    if (pdfAttachments.length > 0) {
      console.log(`[${this.providerName}] Using native PDF support for ${pdfAttachments.length} PDF(s)`);
      return this.generateResponseWithNativePDFSupport(prompt, model, pdfAttachments, otherAttachments, noteBlocks);
    }

    // No PDF to send: images and text through LangChain, as always
    for (const attachment of otherAttachments) {
      if (attachment.type === 'image' && !SUPPORTED_IMAGE_FORMATS.includes(attachment.mediaType)) {
        throw new Error(`[${this.providerName}] Model ${model}: Unsupported image format: ${attachment.mediaType}. Supported formats are: JPEG, PNG, WEBP, and GIF.`);
      }
    }

    const messageContent = [
      { type: "text", text: prompt },
      ...otherAttachments.map(attachment => {
        if (attachment.type === "image") {
          return {
            type: "image_url",
            image_url: { url: `data:${attachment.mediaType};base64,${attachment.content}` }
          };
        } else {
          return { type: "text", text: attachment.content };
        }
      }),
      ...noteBlocks
    ];

    return this.invokeText(model, [{
      role: "user",
      content: messageContent
    }]);
  }

  supportsAttachments(model: string): boolean {
    const modelInfo = this.models.find(m => m.name === model);
    return modelInfo ? modelInfo.supportsAttachments : false;
  }

  /**
   * Generate response using Anthropic's native PDF support
   */
  private async generateResponseWithNativePDFSupport(
    prompt: string, 
    model: string, 
    pdfAttachments: ProviderAttachment[],
    otherAttachments: ProviderAttachment[],
    noteBlocks: any[] = []
  ): Promise<string> {
    const contentBlocks = [...this.nativeContentBlocks(model, prompt, pdfAttachments, otherAttachments), ...noteBlocks];

    try {
      // Use Anthropic's direct client for native PDF support
      const { Anthropic } = await import('@anthropic-ai/sdk');
      const client = new Anthropic({ apiKey: this.apiKey });

      // Make the API call with native PDF support
      const response = await client.messages.create({
        model: model,
        messages: [
          {
            role: "user",
            content: contentBlocks
          }
        ],
        // The ceiling every other Anthropic request here has. This one used to say
        // 1000, which cut a juror's justification short as soon as a PDF was attached.
        max_tokens: MODERN_MAX_TOKENS,
        // Claude ≤ 4.6 accepts temperature (never together with top_p); Opus 4.7+ and
        // Claude 5 reject every sampling parameter, so they get none.
        ...(acceptsSamplingParams(model) ? { temperature: LEGACY_TEMPERATURE } : {})
      });

      // The answer is every text block (a thinking block may precede it).
      const text = extractTextContent(response.content);
      if (response.stop_reason === 'max_tokens') {
        console.warn(`[${this.providerName}] ${model} stopped at max_tokens (${MODERN_MAX_TOKENS}) on a request with PDFs; the answer may be cut short`);
      }

      console.log(`[${this.providerName}] Native PDF processing successful, response length: ${text.length}`);
      return text;

    } catch (error: any) {
      console.error(`[${this.providerName}] Native PDF request failed for ${model}:`, error.message);
      // Keep the provider's status and message; say which input it is about.
      throw attachmentRequestError(this.providerName, model, error, {
        hasPdf: true,
        hasImage: otherAttachments.some(att => att.type === 'image')
      });
    }
  }

  /**
   * Content blocks for the direct client: PDFs as document blocks, then the
   * prompt, then images as base64 image blocks and text as text. The PDFs come
   * first because Anthropic asks for it ("Place PDFs before text in your
   * requests", pdf-support, "Improve performance"); a request without a PDF
   * starts with the prompt, as it always has.
   */
  private nativeContentBlocks(
    model: string,
    prompt: string,
    pdfAttachments: ProviderAttachment[],
    otherAttachments: ProviderAttachment[]
  ): any[] {
    const contentBlocks: any[] = [];

    // Add PDF attachments using Anthropic's document structure
    for (const pdfAttachment of pdfAttachments) {
      // The route keeps a request's PDFs within the limits (attachments/pdfRouting.ts);
      // this catches a caller that did not. 32 MB is the request limit on every Anthropic-run platform.
      const pdfSizeBytes = (pdfAttachment.content.length * 3) / 4; // Approximate base64 to bytes conversion
      if (pdfSizeBytes > 32 * 1024 * 1024) {
        throw new Error(`PDF file size (${Math.round(pdfSizeBytes / 1024 / 1024)}MB) exceeds Anthropic's 32MB limit`);
      }

      // Use Anthropic's document content block for PDFs
      contentBlocks.push({
        type: "document",
        source: {
          type: "base64",
          media_type: "application/pdf",
          data: pdfAttachment.content
        },
        // The request's name for the file, so the model can match it to the prompt.
        ...(pdfAttachment.name ? { title: pdfAttachment.name.slice(0, 200) } : {})
      });
    }

    contentBlocks.push({ type: "text", text: prompt });

    // Add other attachments (images, text, etc.)
    for (const attachment of otherAttachments) {
      if (attachment.type === "image") {
        if (!SUPPORTED_IMAGE_FORMATS.includes(attachment.mediaType)) {
          throw new Error(`[${this.providerName}] Model ${model}: Unsupported image format: ${attachment.mediaType}. Supported formats are: JPEG, PNG, WEBP, and GIF.`);
        }
        contentBlocks.push({
          type: "image",
          source: {
            type: "base64",
            media_type: attachment.mediaType,
            data: attachment.content
          }
        });
      } else {
        // Handle text content
        contentBlocks.push({ type: "text", text: attachment.content });
      }
    }

    return contentBlocks;
  }

  /**
   * The answer with Anthropic's web_fetch and web_search server tools enabled, or
   * null when that request fails: the juror then answers without web access (as
   * every request did before), and the warning says why. onWebRetrieval hears what
   * the tools did, or that they were off for this answer.
   *
   * allowedDomains (web-access.ts, webToolPlan) is the only set of hosts the tools may
   * reach; null is no restriction (AI_WEB_ACCESS=always, no requester link). An answer
   * that read a page outside the list is not used either: the request's own filter is
   * the provider's, this check is ours.
   */
  private async tryWebTools(model: string, content: any[], allowedDomains: string[] | null, onWebRetrieval?: WebRetrievalListener): Promise<string | null> {
    let result: { text: string; retrieval: WebRetrieval; fetched: string[] };
    try {
      result = await this.generateWithWebTools(model, content, allowedDomains);
      const outside = pagesOutsideAllowedDomains(result.fetched, allowedDomains);
      if (outside.length > 0) {
        throw new Error(`a page outside the requester's sites was opened (${hostForLog(outside[0])})`);
      }
    } catch (error: any) {
      console.warn(`[${this.providerName}] Web tools failed for ${model} (${error?.message}); answering without web access`);
      onWebRetrieval?.(webToolsOff(error?.message || 'web tools request failed'));
      return null;
    }
    onWebRetrieval?.(result.retrieval);
    return result.text;
  }

  private async generateWithWebTools(model: string, content: any[], allowedDomains: string[] | null): Promise<{ text: string; retrieval: WebRetrieval; fetched: string[] }> {
    const { Anthropic } = await import('@anthropic-ai/sdk');
    const client = new Anthropic({ apiKey: this.apiKey });
    const maxUses = webMaxUses();
    console.log(`[${this.providerName}] Web tools on for ${model} (web_fetch, web_search; max_uses ${maxUses}; ${allowedDomains ? `sites: ${allowedDomains.join(', ')}` : 'NO SITE RESTRICTION (AI_WEB_ACCESS=always, no requester link)'})`);
    // web_fetch_20250910 and web_search_20250305 both take allowed_domains: plain host
    // names, subdomains covered, an empty list rejected (so the field is left out for
    // "no restriction"). The installed SDK (0.27.x) predates both tools and types neither.
    const restriction = allowedDomains ? { allowed_domains: allowedDomains } : {};

    const messages: any[] = [{ role: 'user', content }];
    const blocks: any[] = []; // every turn's blocks, for the retrieval summary
    for (let turn = 0; turn <= MAX_PAUSE_CONTINUATIONS; turn++) {
      const response: any = await client.messages.create({
        model,
        messages,
        max_tokens: MODERN_MAX_TOKENS,
        tools: [
          { type: 'web_fetch_20250910', name: 'web_fetch', max_uses: maxUses, max_content_tokens: WEB_FETCH_MAX_CONTENT_TOKENS, ...restriction },
          { type: 'web_search_20250305', name: 'web_search', max_uses: maxUses, ...restriction },
        ],
        ...(acceptsSamplingParams(model) ? { temperature: LEGACY_TEMPERATURE } : {})
      } as any, { headers: { 'anthropic-beta': ANTHROPIC_WEB_FETCH_BETA } });

      if (Array.isArray(response.content)) blocks.push(...response.content);
      // A long server-tool turn is handed back unfinished; sending it back resumes it.
      if (response.stop_reason === 'pause_turn') {
        messages.push({ role: 'assistant', content: response.content });
        continue;
      }
      return { text: finalAnswerText(response.content), retrieval: summarizeAnthropicWebBlocks(blocks), fetched: fetchedUrls(blocks) };
    }
    throw new Error(`still paused after ${MAX_PAUSE_CONTINUATIONS} continuations`);
  }
}

/**
 * The text after the last tool block: the model's answer. Text before a fetch
 * ("I'll open that link") is narration, not part of the JSON answer.
 */
export function finalAnswerText(content: unknown): string {
  if (!Array.isArray(content)) return extractTextContent(content);
  let lastTool = -1;
  content.forEach((block: any, i: number) => {
    if (block && typeof block === 'object' && block.type !== 'text') lastTool = i;
  });
  const answer = content.slice(lastTool + 1);
  return extractTextContent(answer.length > 0 ? answer : content);
}

/** The URL of every page a web_fetch returned (not capped like the retrieval summary's list). */
function fetchedUrls(blocks: any[]): string[] {
  const requested = new Map<string, unknown>();
  for (const block of blocks) {
    if (block?.type === 'server_tool_use' && block.name === 'web_fetch') requested.set(block.id, block.input?.url);
  }
  const urls: string[] = [];
  for (const block of blocks) {
    if (block?.type !== 'web_fetch_tool_result' || block.content?.type !== 'web_fetch_result') continue;
    // Both the address asked for and the one the result names (a redirect's target).
    for (const url of [requested.get(block.tool_use_id), block.content.url]) {
      if (typeof url === 'string' && url) urls.push(url);
    }
  }
  return urls;
}

function hostForLog(url: string): string {
  try {
    return new URL(url).hostname;
  } catch {
    return 'unreadable address';
  }
}
