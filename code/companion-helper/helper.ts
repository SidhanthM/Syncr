// The helper's side of the pipe: one JSON object per line each way. See `code/companion/README.md`, the pi-ai route.
// Nothing here writes to disk, and nothing logs a prompt, a note, a picture or a credential.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { StringDecoder } from 'node:string_decoder';
import { clampThinkingLevel, getSupportedThinkingLevels } from '@earendil-works/pi-ai';
import type { AuthPrompt, Credential, CredentialStore, MutableModels } from '@earendil-works/pi-ai';

export const PROTOCOL = 1;
export const VERSION = '0.1.0';
/** A request carries at most 12 MiB of pictures, which base64 makes 16. */
export const LINE_LIMIT = 20 * 1024 * 1024;

type Message = Record<string, any>;

/** pi-ai's store, kept by the app: every read and write is a question over the pipe. */
export class PipeStore implements CredentialStore {
  private pending = new Map<number, { resolve: (m: Message) => void; reject: (e: Error) => void }>();
  private queues = new Map<string, Promise<unknown>>();
  private next = 0;
  private send: (m: Message) => void;
  constructor(send: (m: Message) => void) { this.send = send; }

  private ask(message: Message): Promise<Message> {
    const req = ++this.next;
    return new Promise((resolve, reject) => {
      this.pending.set(req, { resolve, reject });
      this.send({ ...message, req });
    });
  }
  answer(message: Message) {
    const waiting = this.pending.get(message.req);
    this.pending.delete(message.req);
    if (message.error) waiting?.reject(new Error('The app could not use its Keychain.'));
    else waiting?.resolve(message);
  }
  /** One write at a time per provider, so two asks cannot both spend one refresh token. */
  private serial<T>(provider: string, work: () => Promise<T>): Promise<T> {
    const run = (this.queues.get(provider) ?? Promise.resolve()).then(work);
    this.queues.set(provider, run.catch(() => {}));
    return run;
  }

  async read(provider: string): Promise<Credential | undefined> {
    return (await this.ask({ type: 'cred_read', provider })).credential ?? undefined;
  }
  async list() {
    return (await this.ask({ type: 'cred_list' })).items ?? [];
  }
  modify(provider: string, change: (current: Credential | undefined) => Promise<Credential | undefined>) {
    return this.serial(provider, async () => {
      const current = await this.read(provider);
      const next = await change(current);
      if (next === undefined) return current;
      await this.ask({ type: 'cred_modify', provider, credential: next });
      return next;
    });
  }
  delete(provider: string) {
    return this.serial(provider, async () => { await this.ask({ type: 'cred_delete', provider }); });
  }
}

/** The fixed reasons a failed ask is given. The provider's own words stay here: they can quote the request. */
export function reasonFor(message: string): 'signed_out' | 'limit' | 'refused' | 'cut_off' | 'outdated' | 'other' {
  const m = message.toLowerCase();
  if (/\b401\b|unauthorized|authenticat|invalid.{0,12}(api.?key|x-api-key|token)|not configured|oauth|invalid_grant|sign in again|log ?in again/.test(m)) return 'signed_out';
  if (/\b429\b|rate.?limit|usage.?limit|quota|insufficient|credit balance|billing/.test(m)) return 'limit';
  if (/refus|content.?(filter|policy)|safety|sensitive/.test(m)) return 'refused';
  if (/not supported|unsupported|deprecated|unknown model|model.{0,40}(not found|does not exist)|not_found_error/.test(m)) return 'outdated';
  if (/stream (ended|closed)|premature|incomplete|terminated/.test(m)) return 'cut_off';
  return 'other';
}

const withoutArrayLimits = (schema: object) => JSON.parse(JSON.stringify(schema, (key, value) =>
  (key === 'minItems' || key === 'maxItems') && typeof value === 'number' ? undefined : value));

/** pi-ai holds only tool calls to a schema, so an ask's schema goes into the provider's own request field. */
export function strictPayload(api: string, payload: any, schema: object): object | undefined {
  const named = { name: 'ink_item', strict: true, schema };
  switch (api) {
    case 'openai-responses':
    case 'openai-codex-responses':
    case 'azure-openai-responses':
      return { ...payload, text: { ...payload.text, format: { type: 'json_schema', ...named } } };
    case 'openai-completions':
      return { ...payload, response_format: { type: 'json_schema', json_schema: named } };
    case 'anthropic-messages':
      // Anthropic refuses array limits.
      return { ...payload, output_config: { ...payload.output_config, format: { type: 'json_schema', schema: withoutArrayLimits(schema) } } };
    case 'google-generative-ai':
    case 'google-vertex':
      // The Google SDK takes the generation settings in `config`.
      return { ...payload, config: { ...payload.config, responseMimeType: 'application/json', responseJsonSchema: schema } };
  }
}

function piVersion(): string {
  return JSON.parse(readFileSync(new URL('./node_modules/@earendil-works/pi-ai/package.json', import.meta.url), 'utf8')).version;
}

export interface Pipes {
  input: NodeJS.ReadableStream;
  write: (line: string) => void;
  /** Called once, when input ends or the app says something this helper does not understand. */
  exit: (code: number) => void;
  models: (store: CredentialStore) => MutableModels;
}

export function serve(pipes: Pipes) {
  const send = (message: Message) => pipes.write(JSON.stringify(message) + '\n');
  const store = new PipeStore(send);
  const models = pipes.models(store);
  /** Asks and sign-ins in progress, by the app's ID. */
  const active = new Map<number, AbortController>();
  const prompts = new Map<number, (value: string) => void>();
  let nextPrompt = 0, greeted = false, over = false;

  function end(code: number) {
    if (over) return;
    over = true;
    for (const controller of active.values()) controller.abort();
    pipes.exit(code);
  }

  async function ask(m: Message, signal: AbortSignal) {
    const failed = (reason: string, detail?: string) => send({ type: 'failed', id: m.id, reason, ...(detail ? { detail } : {}) });
    // Only what was signed in to here: a key or login lying about on the machine never pays for an ask.
    if (!(await store.read(m.provider))) return failed('signed_out');
    if (!models.getModel(m.provider, m.model)) await models.refresh({ providers: [m.provider], signal });
    const model = models.getModel(m.provider, m.model);
    if (!model) return failed('outdated');
    const images: Message[] = m.images ?? [];
    // pi-ai drops pictures a model cannot take without a word, and the answer would be about nothing.
    if (images.length && !model.input.includes('image')) return failed('other', 'This model does not take pictures.');
    // "off" asks for the least the model takes.
    const level = clampThinkingLevel(model, m.reasoning ?? 'off');
    signal.throwIfAborted();
    let constrained = false, httpStatus = 0;
    const stream = models.streamSimple(model, {
      systemPrompt: m.system,
      messages: [{ role: 'user', timestamp: Date.now(), content: [
        { type: 'text', text: m.text },
        ...images.map((image) => ({ type: 'image' as const, data: image.data, mimeType: image.mimeType })),
      ] }],
    }, {
      signal,
      reasoning: level === 'off' ? undefined : level,
      // One cache key per standing prompt, and no server-side conversation: every ask is a fresh one.
      sessionId: 'syncr-' + createHash('sha256').update(m.system).digest('hex').slice(0, 32),
      disableContinuation: true,
      ...(m.schema ? {
        onPayload(payload: unknown, used: { api: string }) {
          const next = strictPayload(used.api, payload, m.schema);
          constrained = next !== undefined;
          return next;
        },
        // Not every provider's error text has the status in it.
        onResponse(response: { status: number }) { httpStatus = response.status; },
      } : {}),
    });
    for await (const event of stream) {
      if (event.type === 'text_delta' && event.delta) send({ type: 'text', id: m.id, delta: event.delta });
    }
    const result = await stream.result();
    const usage = result.usage;
    if (usage && usage.input + usage.output + usage.cacheRead + usage.cacheWrite > 0) {
      send({ type: 'usage', id: m.id, input: usage.input, output: usage.output, cacheRead: usage.cacheRead, cacheWrite: usage.cacheWrite, reasoning: level });
    }
    if (result.stopReason === 'stop') return send({ type: 'done', id: m.id });
    if (result.stopReason === 'length') return failed('cut_off');
    const message = result.errorMessage ?? '';
    const status = message.match(/\b[45]\d\d\b/)?.[0];
    const reason = reasonFor(message);
    // A 400 to a request that carried the schema, or an error that names it: the app can tell and ask without.
    if (constrained && (reason === 'other' || reason === 'outdated')
      && (httpStatus === 400 || status === '400' || /schema|response_?format|output_config|text\.format/i.test(message))) {
      return failed('other', 'schema');
    }
    failed(reason, status ? 'status ' + status : undefined);
  }

  function raceAbort<T>(work: Promise<T>, signal: AbortSignal): Promise<T> {
    if (signal.aborted) return Promise.reject(new Error('Aborted'));
    return new Promise<T>((resolve, reject) => {
      const onAbort = () => reject(new Error('Aborted'));
      signal.addEventListener('abort', onAbort, { once: true });
      work.then(
        (v) => { signal.removeEventListener('abort', onAbort); resolve(v); },
        (e) => { signal.removeEventListener('abort', onAbort); reject(e); },
      );
    });
  }

  async function listModels(m: Message, signal: AbortSignal) {
    const signedIn: string[] = (await raceAbort(store.list(), signal)).map((item: Message) => item.providerId);
    const rows: Message[] = [];
    if (signedIn.length) {
      await raceAbort(models.refresh({ providers: signedIn, signal: AbortSignal.any([signal, AbortSignal.timeout(10_000)]) }), signal);
    }
    for (const provider of signedIn) {
      signal.throwIfAborted();
      // One provider whose sign-in has gone stale must not hide the others' models.
      const available = await raceAbort(models.getAvailable(provider).catch(() => []), signal);
      for (const model of available) {
        rows.push({ id: model.id, name: model.name, provider, providerName: models.getProvider(provider)?.name ?? provider,
          vision: model.input.includes('image'), reasoning: getSupportedThinkingLevels(model),
          inputCost: model.cost?.input ?? 0, outputCost: model.cost?.output ?? 0 });
      }
    }
    signal.throwIfAborted();
    send({ type: 'models', id: m.id, models: rows });
  }

  async function login(m: Message, signal: AbortSignal) {
    function prompt(p: AuthPrompt): Promise<string> {
      const prompt = ++nextPrompt;
      const stop = p.signal ? AbortSignal.any([p.signal, signal]) : signal;
      return new Promise((resolve, reject) => {
        const aborted = () => {
          prompts.delete(prompt);
          send({ type: 'login_prompt_done', id: m.id, prompt });
          reject(new Error('Login cancelled'));
        };
        if (stop.aborted) return reject(new Error('Login cancelled'));
        stop.addEventListener('abort', aborted, { once: true });
        prompts.set(prompt, (value) => { stop.removeEventListener('abort', aborted); resolve(value); });
        send({ type: 'login_prompt', id: m.id, prompt, kind: p.type, message: p.message,
          ...('placeholder' in p && p.placeholder ? { placeholder: p.placeholder } : {}),
          ...(p.type === 'select' ? { options: p.options } : {}) });
      });
    }
    try {
      await models.login(m.provider, m.method, {
        signal,
        prompt,
        notify(event) {
          if (event.type === 'auth_url') send({ type: 'auth_url', id: m.id, url: event.url, instructions: event.instructions ?? '' });
          else if (event.type === 'device_code') send({ type: 'device_code', id: m.id, userCode: event.userCode, url: event.verificationUri });
          else send({ type: 'login_info', id: m.id, message: event.message, links: event.type === 'info' ? event.links ?? [] : [] });
        },
      }, { getDeviceId: () => m.deviceId, agentName: 'Syncr' });
      send({ type: 'login_done', id: m.id });
    } catch (error) {
      // Shown to the owner, who is signing in: it holds no note text.
      send({ type: 'login_failed', id: m.id, detail: signal.aborted ? 'Cancelled' : String((error as Error).message).slice(0, 300) });
    }
  }

  function run(m: Message, work: (signal: AbortSignal) => Promise<unknown>) {
    const controller = new AbortController();
    active.set(m.id, controller);
    work(controller.signal)
      .catch((error) => {
        const reason = controller.signal.aborted ? 'other' : reasonFor(String(error?.code ?? '') + ' ' + String(error?.message ?? ''));
        send({ type: 'failed', id: m.id, reason });
      })
      .finally(() => active.delete(m.id));
  }

  function handle(line: string) {
    const m: Message = JSON.parse(line);
    if (!greeted) {
      if (m.type !== 'hello' || m.protocol !== PROTOCOL) return end(2);
      greeted = true;
      const providers = models.getProviders()
        .filter((p) => p.auth.oauth || p.auth.apiKey?.login)
        .map((p) => ({ id: p.id, name: p.name,
          oauth: p.auth.oauth ? { name: p.auth.oauth.name, subscription: p.auth.oauth.isSubscription ?? false } : null,
          apiKey: p.auth.apiKey?.login ? { name: p.auth.apiKey.name } : null }));
      return send({ type: 'ready', helper: VERSION, pi: piVersion(), providers });
    }
    switch (m.type) {
      case 'ask': return run(m, (signal) => ask(m, signal));
      case 'models': return run(m, (signal) => listModels(m, signal));
      case 'login': return run(m, (signal) => login(m, signal));
      case 'logout': return run(m, async (signal) => { await raceAbort(models.logout(m.provider), signal); signal.throwIfAborted(); send({ type: 'done', id: m.id }); });
      case 'login_answer': { const answer = prompts.get(m.prompt); prompts.delete(m.prompt); return answer?.(String(m.value)); }
      case 'cancel': return active.get(m.id)?.abort();
      case 'cred_value':
      case 'cred_ok': return store.answer(m);
      default: return end(2);
    }
  }

  const decoder = new StringDecoder('utf8');
  let parts: string[] = [], held = 0;
  pipes.input.on('data', (chunk: Buffer) => {
    let text = decoder.write(chunk);
    for (let at = text.indexOf('\n'); at >= 0 && !over; at = text.indexOf('\n')) {
      const line = parts.join('') + text.slice(0, at);
      parts = []; held = 0; text = text.slice(at + 1);
      try { if (line.length > LINE_LIMIT) end(2); else handle(line); }
      catch { console.error('unreadable line from the app'); end(2); }
    }
    parts.push(text); held += text.length;
    if (held > LINE_LIMIT) end(2);
  });
  pipes.input.on('end', () => end(0));
}
