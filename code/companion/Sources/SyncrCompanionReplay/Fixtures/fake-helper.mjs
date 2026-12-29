// A stand-in for the pi-ai helper that replays a recorded answer with recorded timing.
// Its argument is a JSON config file. Wall-clock events go to config.log, one JSON line each.
import { appendFileSync, readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
const load = () => JSON.parse(readFileSync(process.argv[2], 'utf8'));
const log = (event) => appendFileSync(load().log, JSON.stringify({ t: Date.now() / 1000, ...event }) + '\n');
const send = (m) => process.stdout.write(JSON.stringify(m) + '\n');
const wait = (seconds) => new Promise((done) => setTimeout(done, seconds * 1000));

async function ask(m) {
  const config = load(), gate = m.system.includes('quiet reading gate');   // the harness rewrites the config between asks
  log({ ev: 'prompt_rx', gate });
  const text = gate ? config.gateText : config.response, size = config.chunkChars;
  await wait(gate ? config.gateSeconds : config.firstTokenSeconds);
  for (let i = 0; i * size < text.length; i++) {
    if (i) await wait(size / config.charsPerSecond * config.providerScale);
    log({ ev: 'chunk', i, gate });
    send({ type: 'text', id: m.id, delta: text.slice(i * size, (i + 1) * size) });
  }
  send({ type: 'usage', id: m.id, input: 800, output: 40, cacheRead: 0, cacheWrite: 0 });
  send({ type: 'done', id: m.id });
}

createInterface({ input: process.stdin }).on('line', async (line) => {
  const m = JSON.parse(line);
  if (m.type === 'hello') { await wait(load().coldSeconds); send({ type: 'ready', helper: 'fake', pi: 'fake', providers: [] }); }
  if (m.type === 'ask') await ask(m);
  if (m.type === 'cancel') send({ type: 'failed', id: m.id, reason: 'other' });
}).on('close', () => process.exit(0));
