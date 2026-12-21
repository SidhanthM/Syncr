import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const draw = (input: string) =>
  spawnSync(process.execPath, [new URL('../trial/codemode-draw.ts', import.meta.url).pathname], { input, encoding: 'utf8', timeout: 20_000 });

const fails = (script: string, kind: string) => {
  const run = draw(script);
  assert.equal(run.status, 1, script);
  assert.match(run.stderr, new RegExp(`^error=${kind} ms=\\d+\\n$`), script);
  assert.equal(run.stdout, '');
};

test('the prompt\'s two examples run and yield the strokes of the other arms\' examples', () => {
  const prompt = readFileSync(new URL('../trial/prompt-codemode.txt', import.meta.url), 'utf8');
  assert.ok(Buffer.byteLength(prompt) < 2560);
  const [umbrella, fish] = prompt.split(/^Example\..*\n/m).slice(1).map((script) => {
    const run = draw(script);
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stderr, /^ms=\d+\n$/);
    return JSON.parse(run.stdout);
  });
  assert.deepEqual([umbrella.frame, umbrella.skeleton, umbrella.steps], ['freehand', { parts: ['canopy', 'handle'] }, []]);
  assert.deepEqual(umbrella.strokes.map((s: any) => s.part), [0, 0, 1, 1]);
  assert.deepEqual(umbrella.strokes[2].pts, [50, 50, 50, 82]);
  assert.deepEqual(fish.strokes[2], { part: 2, circle: [24, 45, 3] });
});

test('tools can also be awaited, round shapes stay the core\'s own and points stay on the page', () => {
  const run = draw('await tools.parts({labels: ["a"]}); await tools.ellipse({part: 0, cx: 50, cy: 50, rx: 20, ry: 5, deg: 90}); ellipse({part: 0, cx: 1, cy: 2, rx: 3, ry: 4}); stroke({part: 0, pts: [-5, 2.6, 130, 7]});');
  assert.equal(run.status, 0, run.stderr);
  assert.deepEqual(JSON.parse(run.stdout).strokes, [
    { part: 0, ellipse: [50, 50, 20, 5, 90] },
    { part: 0, ellipse: [1, 2, 3, 4, 0] },
    { part: 0, pts: [0, 3, 100, 7] },
  ]);
});

test('an endless loop ends at the timeout', () => fails('while (true) {}', 'timeout'));

test('the script has no way out of the sandbox', () => {
  const run = draw('parts({labels: [[typeof require, typeof fetch, typeof process].join()]}); circle({part: 0, cx: 5, cy: 5, r: 2});');
  assert.equal(run.status, 0, run.stderr);
  assert.deepEqual(JSON.parse(run.stdout).skeleton.parts, ['undefined,undefined,undefined']);
  fails('require("fs")', 'script');
  fails('await fetch("https://example.org")', 'script');
});

test('what the core would refuse is refused, awaited or not', () => {
  const start = 'parts({labels: ["a"]}); ';
  fails(start + 'for (let i = 0; i < 41; i++) stroke({part: 0, pts: [1, 1]});', 'limit');
  fails(start + 'stroke({part: 0, pts: Array(50).fill(1)});', 'limit');
  fails('parts({labels: Array(11).fill("a")});', 'limit');
  fails(start + 'stroke({part: 1, pts: [1, 1]});', 'invalid');
  fails(start + 'stroke({part: 0, pts: [1]});', 'invalid');
  fails(start + 'circle({part: 0, cx: 1, cy: 1});', 'invalid');
  fails(start + 'circle({part: 0, cx: 1, cy: 1, r: 0});', 'invalid');
  fails(start, 'invalid');
  fails('stroke({part: 0, pts: [1, 1]});', 'invalid');
});
