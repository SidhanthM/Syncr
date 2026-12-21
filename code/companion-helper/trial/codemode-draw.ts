// The offline format trial's script arm, never started by the app: `node trial/codemode-draw.ts < script.js > item.json`.
// The script runs in a QuickJS sandbox whose only tools collect strokes, and comes out as a freehand ink item.
import { text } from 'node:stream/consumers';
import { CodemodeSandbox } from '@earendil-works/pi-codemode';

// The core's limits (`code/core/src/ink_item/reader.rs`).
const MAX_STROKES = 40, MAX_PARTS = 10, MAX_POINTS = 24;
let labels: string[] | undefined;
type Shape = { pts: number[] } | { circle: number[] } | { ellipse: number[] };
type Stroke = { part: number } & Shape;
const strokes: Stroke[] = [];
/** The first refusal. A script need not await a call, so a thrown error alone could go unseen. */
let refused: string | undefined;

function refuse(kind: 'limit' | 'invalid', message: string): never {
  refused ??= kind;
  throw new Error(message);
}
const numbers = (...values: unknown[]) => values.every((v) => Number.isFinite(v));

function add(part: unknown, shape: Shape) {
  if (!Number.isInteger(part) || (part as number) < 0) refuse('invalid', 'part is the number of a part, from 0');
  if (strokes.length >= MAX_STROKES) refuse('limit', 'The drawing has too many strokes');
  strokes.push({ part: part as number, ...shape });
}

function stroke(part: unknown, pts: unknown) {
  if (!Array.isArray(pts) || !pts.length || pts.length % 2 || !numbers(...pts)) refuse('invalid', 'pts is [x0, y0, x1, y1, …]');
  if (pts.length > 2 * MAX_POINTS) refuse('limit', 'A stroke has too many points');
  add(part, { pts: pts.map((v: number) => Math.round(Math.min(100, Math.max(0, v)))) });
}

/** The core's own round strokes: it draws them, and refuses one wholly off the page. */
function round(part: unknown, values: number[], rx: number, ry: number) {
  if (!numbers(...values) || !(rx > 0 && ry > 0)) refuse('invalid', 'A circle or ellipse needs a centre and a size above 0');
  add(part, values.length === 3 ? { circle: values } : { ellipse: values });
}

const tools = Object.entries({
  parts(args: any) {
    const given = args?.labels;
    if (labels || !Array.isArray(given) || !given.length || !given.every((l) => typeof l === 'string')) refuse('invalid', 'Call parts({labels}) once');
    if (given.length > MAX_PARTS) refuse('limit', 'The drawing has too many parts');
    labels = given;
  },
  stroke: (args: any) => stroke(args?.part, args?.pts),
  circle: (args: any) => round(args?.part, [args?.cx, args?.cy, args?.r], args?.r, args?.r),
  ellipse: (args: any) => round(args?.part, [args?.cx, args?.cy, args?.rx, args?.ry, args?.deg ?? 0], args?.rx, args?.ry),
}).map(([name, execute]) => ({ name, execute }));

const script = await text(process.stdin);
const sandbox = new CodemodeSandbox({ tools, globals: tools, timeoutMs: 2000, memoryLimitBytes: 32 * 1024 * 1024 });
const started = performance.now();
const result = await sandbox.execute(script);
const ms = Math.round(performance.now() - started);
await sandbox.close();

let failure = refused;
if (!failure && !result.ok) failure = /out of memory/.test(result.error.message) ? 'memory' : result.error.kind;
if (!failure && (!labels || !strokes.length || strokes.some((s) => s.part >= labels!.length))) failure = 'invalid';
if (failure) {
  console.error(`error=${failure} ms=${ms}`);
  process.exitCode = 1;
} else {
  console.error(`ms=${ms}`);
  console.log(JSON.stringify({ frame: 'freehand', skeleton: { parts: labels }, steps: [], callouts: [], strokes }));
}
