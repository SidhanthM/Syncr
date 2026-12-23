// A helper that misbehaves, for the checks. The prompt says how: `die` mid-answer, or `stall` and ignore `cancel`.
import { createInterface } from 'node:readline';
const send = (m) => process.stdout.write(JSON.stringify(m) + '\n');
createInterface({ input: process.stdin }).on('line', (line) => {
  const m = JSON.parse(line);
  if (m.type === 'hello') return send({ type: 'ready', helper: 'fake', pi: 'fake', providers: [] });
  if (m.type !== 'ask') return;
  send({ type: 'text', id: m.id, delta: 'half' });
  if (m.text.includes('die')) setTimeout(() => process.exit(1), 50);
  else if (!m.text.includes('stall')) send({ type: 'done', id: m.id });
});
process.stdin.on('end', () => process.exit(0));
