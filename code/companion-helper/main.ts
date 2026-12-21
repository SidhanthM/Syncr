// Run by the app: `node main.ts`. `--faux` is for the checks, which have no provider to call; the app never passes it.
import { builtinModels } from '@earendil-works/pi-ai/providers/all';
import { serve } from './helper.ts';

// stdout is the protocol's: whatever a library prints goes to stderr.
console.log = console.info = console.debug = console.warn = console.error;
const faux = process.argv.includes('--faux') ? (await import('./faux.ts')).fauxModels : undefined;
serve({
  input: process.stdin,
  write: (line) => process.stdout.write(line),
  exit: (code) => process.exit(code),
  models: faux ?? ((credentials) => builtinModels({ credentials })),
});
process.stdout.on('error', () => process.exit(1)); // the app is gone
