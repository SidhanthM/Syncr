// pi-ai's fake provider, with a sign-in of each kind, for the checks. The prompt says what to do:
// `faux:say <one line>`, `faux:slow`, `faux:fail <message>`, `faux:length`, `faux:see` (what arrived, and the payload of an ask with a schema), else quiet.
import { createModels, fauxAssistantMessage, fauxProvider } from '@earendil-works/pi-ai';
import type { CredentialStore, FauxResponseFactory, Provider } from '@earendil-works/pi-ai';

export function fauxModels(credentials: CredentialStore) {
  const faux = fauxProvider({
    tokensPerSecond: 2000,
    models: [{ id: 'faux-small', name: 'Faux small', reasoning: false, input: ['text'] },
      { id: 'faux-large', name: 'Faux large', reasoning: true, input: ['text', 'image'] }],
  });
  const reply: FauxResponseFactory = async (context, options, _state, model) => {
    faux.appendResponses([reply]);
    // The fake provider builds no request, so it stands in for the Responses API.
    const payload = await options?.onPayload?.({}, { ...model, api: 'openai-responses' });
    const system = context.messages.find((m) => m.role === 'system');
    const user = context.messages.findLast((m) => m.role === 'user');
    const blocks = typeof user?.content === 'string' ? [{ type: 'text', text: user.content }] : (user?.content ?? []);
    const text = blocks.map((b: any) => b.text ?? '').join('');
    const after = (word: string) => text.slice(text.indexOf(word) + word.length).trim();
    if (text.includes('faux:say ')) return fauxAssistantMessage(after('faux:say ').split('\n')[0]);
    if (text.includes('faux:slow')) return fauxAssistantMessage('word '.repeat(40_000));
    if (text.includes('faux:fail ')) return fauxAssistantMessage('', { stopReason: 'error', errorMessage: after('faux:fail ') });
    if (text.includes('faux:length')) return fauxAssistantMessage('half', { stopReason: 'length' });
    if (text.includes('faux:see')) {
      return fauxAssistantMessage(JSON.stringify({ model: model.id, system: (system as any)?.content, text,
        images: blocks.filter((b: any) => b.type === 'image').length, reasoning: options?.reasoning ?? null,
        sessionId: options?.sessionId, payload, environment: Object.keys(process.env).sort() }));
    }
    return fauxAssistantMessage('{"type":"quiet"}\n');
  };
  faux.setResponses([reply]);

  const provider: Provider = { ...faux.provider, auth: {
    apiKey: {
      name: 'Faux key',
      async login(interaction) { return { type: 'api_key', key: await interaction.prompt({ type: 'secret', message: 'Paste the key' }) }; },
      async resolve({ credential }) { return credential?.key ? { auth: { apiKey: credential.key } } : undefined; },
    },
    oauth: {
      name: 'Faux plan', isSubscription: true,
      async login(interaction, options) {
        interaction.notify({ type: 'auth_url', url: 'https://example.org/sign-in' });
        interaction.notify({ type: 'device_code', userCode: 'ABCD-1234', verificationUri: 'https://example.org/device' });
        const code = await interaction.prompt({ type: 'manual_code', message: 'Paste the code' });
        // "stale" signs in with a token already expired, so the first ask refreshes it through the store.
        return { type: 'oauth', access: code, refresh: options?.getDeviceId?.() ?? '', expires: code === 'stale' ? 0 : Date.now() + 3_600_000 };
      },
      async refresh(credential) { return { ...credential, access: 'refreshed', expires: Date.now() + 3_600_000 }; },
      async toAuth(credential) { return { apiKey: credential.access }; },
    },
  } };
  const models = createModels({ credentials });
  models.setProvider(provider);
  return models;
}
