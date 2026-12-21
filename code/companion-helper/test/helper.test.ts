import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { fauxModels } from '../faux.ts';
import { reasonFor, serve, strictPayload } from '../helper.ts';

type Message = Record<string, any>;

/** The app's side of a fake pipe, with its Keychain as a map. */
function app() {
  const input = new PassThrough();
  const keychain = new Map<string, Message>();
  const seen: Message[] = [];
  let exited: number | undefined;
  const waiting: { match: (m: Message) => boolean; resolve: (m: Message) => void }[] = [];
  const send = (m: Message) => input.write(JSON.stringify(m) + '\n');
  serve({
    input, models: fauxModels, exit: (code) => { exited = code; },
    write(line) {
      const m = JSON.parse(line);
      seen.push(m);
      if (m.type === 'cred_read') send({ type: 'cred_value', req: m.req, credential: keychain.get(m.provider) ?? null });
      if (m.type === 'cred_list') send({ type: 'cred_value', req: m.req, items: [...keychain].map(([providerId, c]) => ({ providerId, type: c.type })) });
      if (m.type === 'cred_modify') { keychain.set(m.provider, m.credential); send({ type: 'cred_ok', req: m.req }); }
      if (m.type === 'cred_delete') { keychain.delete(m.provider); send({ type: 'cred_ok', req: m.req }); }
      for (const w of waiting.filter((w) => w.match(m))) { waiting.splice(waiting.indexOf(w), 1); w.resolve(m); }
    },
  });
  const next = (match: (m: Message) => boolean) => new Promise<Message>((resolve) => {
    const found = seen.find(match);
    if (found) resolve(found); else waiting.push({ match, resolve });
  });
  const end = (id: number) => next((m) => m.id === id && (m.type === 'done' || m.type === 'failed'));
  const text = (id: number) => seen.filter((m) => m.id === id && m.type === 'text').map((m) => m.delta).join('');
  let ids = 0;
  const ask = (prompt: string, extra: Message = {}) => {
    const id = ++ids;
    send({ type: 'ask', id, provider: 'faux', model: 'faux-large', reasoning: 'low', system: 'standing', text: prompt, images: [], ...extra });
    return id;
  };
  send({ type: 'hello', protocol: 1 });
  return { input, keychain, seen, send, next, end, text, ask, exited: () => exited };
}
const signedIn = () => { const a = app(); a.keychain.set('faux', { type: 'api_key', key: 'k' }); return a; };

test('ready names the versions and the sign-ins', async () => {
  const ready = await app().next((m) => m.type === 'ready');
  assert.equal(ready.pi, '1.10.0');
  assert.deepEqual(ready.providers, [{ id: 'faux', name: 'faux', oauth: { name: 'Faux plan', subscription: true }, apiKey: { name: 'Faux key' } }]);
});

test('an ask streams text, then usage, then done', async () => {
  const a = signedIn();
  const id = a.ask('faux:say one two three four five');
  assert.equal((await a.end(id)).type, 'done');
  assert.equal(a.text(id), 'one two three four five');
  const usage = a.seen.find((m) => m.type === 'usage' && m.id === id)!;
  assert.ok(usage.output > 0 && 'cacheRead' in usage && 'cacheWrite' in usage);
});

test('the request carries the system prompt, the pictures and the effort, with one session per standing prompt', async () => {
  const a = signedIn();
  const run = async (extra: Message) => { const id = a.ask('faux:see', extra); await a.end(id); return JSON.parse(a.text(id)); };
  const words = await run({ images: [{ mimeType: 'image/png', data: 'AAAA' }] });
  assert.deepEqual([words.system, words.images, words.reasoning], ['standing', 1, 'low']);
  const lowest = await run({ reasoning: 'off' });
  assert.equal(lowest.reasoning, null);
  assert.equal(lowest.sessionId, words.sessionId);
  assert.notEqual((await run({ system: 'other' })).sessionId, words.sessionId);
});

test('asks run at once, and cancel stops one without the other', async () => {
  const a = signedIn();
  const slow = a.ask('faux:slow');
  await a.next((m) => m.id === slow && m.type === 'text');
  const quick = a.ask('faux:say hi');
  assert.equal((await a.end(quick)).type, 'done');
  a.send({ type: 'cancel', id: slow });
  assert.equal((await a.end(slow)).type, 'failed');
  assert.ok(a.text(slow).length < 200_000);
});

test('failures are given fixed reasons', async () => {
  const a = signedIn();
  const reason = async (prompt: string, extra: Message = {}) => (await a.end(a.ask(prompt, extra))).reason;
  assert.equal(await reason('faux:fail 429 rate limit'), 'limit');
  assert.equal(await reason('faux:fail 401 Unauthorized'), 'signed_out');
  assert.equal(await reason('faux:fail The model refused to complete the request'), 'refused');
  assert.equal(await reason('faux:fail secret words from the note'), 'other');
  assert.equal(await reason('faux:length'), 'cut_off');
  assert.equal(await reason('x', { model: 'gone' }), 'outdated');
  assert.equal(await reason('x', { model: 'faux-small', images: [{ mimeType: 'image/png', data: 'AAAA' }] }), 'other');
  assert.equal(await reason('x', { provider: 'openai' }), 'signed_out');
  assert.ok(!JSON.stringify(a.seen).includes('secret words'));
  assert.equal(reasonFor('This model is not supported'), 'outdated');
});

test('sign-in is relayed, the credential round trips the pipe, and sign-out removes it', async () => {
  const a = app();
  a.send({ type: 'login', id: 90, provider: 'faux', method: 'oauth', deviceId: 'device' });
  assert.equal((await a.next((m) => m.type === 'auth_url')).url, 'https://example.org/sign-in');
  assert.equal((await a.next((m) => m.type === 'device_code')).userCode, 'ABCD-1234');
  const prompt = await a.next((m) => m.type === 'login_prompt');
  a.send({ type: 'login_answer', id: 90, prompt: prompt.prompt, value: 'stale' });
  await a.next((m) => m.type === 'login_done');
  assert.equal(a.keychain.get('faux')!.refresh, 'device');
  // The token is already expired: an ask refreshes it, and the new one comes back over the pipe.
  assert.equal((await a.end(a.ask('faux:say hi'))).type, 'done');
  assert.equal(a.keychain.get('faux')!.access, 'refreshed');
  a.send({ type: 'models', id: 91 });
  const listed = await a.next((m) => m.type === 'models');
  assert.deepEqual(listed.models.map((m: Message) => [m.id, m.provider, m.vision]), [['faux-small', 'faux', false], ['faux-large', 'faux', true]]);
  assert.deepEqual(listed.models[0].reasoning, ['off']);
  a.send({ type: 'logout', id: 92, provider: 'faux' });
  await a.end(92);
  assert.equal(a.keychain.size, 0);
  a.send({ type: 'models', id: 93 });
  assert.deepEqual((await a.next((m) => m.id === 93)).models, []);
});

test('a cancelled sign-in fails and stores nothing', async () => {
  const a = app();
  a.send({ type: 'login', id: 1, provider: 'faux', method: 'api_key' });
  await a.next((m) => m.type === 'login_prompt' && m.kind === 'secret');
  a.send({ type: 'cancel', id: 1 });
  assert.equal((await a.next((m) => m.type === 'login_failed')).detail, 'Cancelled');
  assert.equal(a.keychain.size, 0);
});

test('an unknown message or a wrong version ends the helper', () => {
  const a = app();
  a.send({ type: 'surprise' });
  assert.equal(a.exited(), 2);
});

test('cancelling a hanging models or logout request answers failed without wedging the helper', async () => {
  const input = new PassThrough();
  const seen: Message[] = [];
  const waiting: { match: (m: Message) => boolean; resolve: (m: Message) => void }[] = [];
  const send = (m: Message) => input.write(JSON.stringify(m) + '\n');
  serve({
    input,
    models: (store) => {
      const m = fauxModels(store);
      m.refresh = () => new Promise(() => {});
      m.logout = () => new Promise(() => {});
      return m;
    },
    exit: () => {},
    write(line) {
      const m = JSON.parse(line);
      seen.push(m);
      if (m.type === 'cred_list') send({ type: 'cred_value', req: m.req, items: [{ providerId: 'faux', type: 'api_key' }] });
      for (const w of waiting.filter((w) => w.match(m))) { waiting.splice(waiting.indexOf(w), 1); w.resolve(m); }
    },
  });
  const next = (match: (m: Message) => boolean) => new Promise<Message>((resolve) => {
    const found = seen.find(match);
    if (found) resolve(found); else waiting.push({ match, resolve });
  });
  send({ type: 'hello', protocol: 1 });
  await next((m) => m.type === 'ready');
  send({ type: 'models', id: 50 });
  await next((m) => m.type === 'cred_list');
  send({ type: 'cancel', id: 50 });
  assert.equal((await next((m) => m.id === 50 && m.type === 'failed')).reason, 'other');
  send({ type: 'logout', id: 51, provider: 'faux' });
  send({ type: 'cancel', id: 51 });
  assert.equal((await next((m) => m.id === 51 && m.type === 'failed')).reason, 'other');
});

test('the real process writes only the protocol and ends when its input closes', async () => {
  const child = spawn(process.execPath, [new URL('../main.ts', import.meta.url).pathname], { stdio: ['pipe', 'pipe', 'ignore'] });
  let out = '';
  child.stdout.on('data', (d) => { out += d; if (out.includes('"ready"')) child.stdin.end(); });
  child.stdin.write('{"type":"hello","protocol":1}\n');
  const code = await new Promise((resolve) => child.on('exit', resolve));
  assert.equal(code, 0);
  const ready = JSON.parse(out);
  assert.ok(ready.providers.some((p: Message) => p.id === 'openai-codex' && p.oauth));
});

const schema = { type: 'object', properties: { pts: { type: 'array', items: { type: 'integer' }, minItems: 2, maxItems: 48 } },
  required: ['pts'], additionalProperties: false };
const named = { name: 'ink_item', strict: true, schema };

test('the schema goes into each Responses payload beside the other text settings', () => {
  const codex = { model: 'm', input: [], text: { verbosity: 'low' } };
  assert.deepEqual(strictPayload('openai-codex-responses', codex, schema),
    { model: 'm', input: [], text: { verbosity: 'low', format: { type: 'json_schema', ...named } } });
  assert.deepEqual(codex.text, { verbosity: 'low' });
  for (const api of ['openai-responses', 'azure-openai-responses']) {
    assert.deepEqual(strictPayload(api, { model: 'm', input: [] }, schema), { model: 'm', input: [], text: { format: { type: 'json_schema', ...named } } });
  }
});

test('the schema goes into a Chat Completions payload as its response format', () => {
  assert.deepEqual(strictPayload('openai-completions', { model: 'm', messages: [] }, schema),
    { model: 'm', messages: [], response_format: { type: 'json_schema', json_schema: named } });
});

test('the schema goes to Anthropic without array limits, beside the effort', () => {
  const bare = { ...schema, properties: { pts: { type: 'array', items: { type: 'integer' } } } };
  assert.deepEqual(strictPayload('anthropic-messages', { model: 'm', output_config: { effort: 'low' } }, schema),
    { model: 'm', output_config: { effort: 'low', format: { type: 'json_schema', schema: bare } } });
  assert.equal(schema.properties.pts.maxItems, 48);
});

test('the schema goes into a Google payload\'s config', () => {
  for (const api of ['google-generative-ai', 'google-vertex']) {
    assert.deepEqual(strictPayload(api, { model: 'm', contents: [], config: { systemInstruction: 's' } }, schema),
      { model: 'm', contents: [], config: { systemInstruction: 's', responseMimeType: 'application/json', responseJsonSchema: schema } });
  }
});

test('other apis are left alone', () => {
  assert.equal(strictPayload('mistral-conversations', {}, schema), undefined);
});

test('only an ask with a schema changes the request, and a 400 to it says so', async () => {
  const a = signedIn();
  const see = async (extra: Message) => { const id = a.ask('faux:see', extra); await a.end(id); return JSON.parse(a.text(id)); };
  assert.ok(!('payload' in await see({})));
  assert.deepEqual((await see({ schema })).payload, { text: { format: { type: 'json_schema', ...named } } });
  const failure = async (prompt: string, extra: Message) => {
    const { reason, detail } = await a.end(a.ask(prompt, extra));
    return [reason, detail];
  };
  assert.deepEqual(await failure('faux:fail 400 Bad Request', { schema }), ['other', 'schema']);
  assert.deepEqual(await failure('faux:fail Codex error: Invalid schema for response_format', { schema }), ['other', 'schema']);
  assert.deepEqual(await failure('faux:fail 400 Bad Request', {}), ['other', 'status 400']);
  assert.deepEqual(await failure('faux:fail 429 rate limit', { schema }), ['limit', 'status 429']);
});
