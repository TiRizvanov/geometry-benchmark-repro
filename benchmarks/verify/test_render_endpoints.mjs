#!/usr/bin/env node
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {resolve} from 'node:path';
const root = resolve(process.argv[2]);
const kinds = process.argv[3] ? [process.argv[3]] : ['points', 'polygons'];
let failed = 0;
for (const kind of kinds) {
  for (const variant of ['valid', 'empty', 'partial', 'invalid', 'invisible', 'error']) {
    const file = resolve(root, `${kind}_${variant}.html`);
    const script = kind === 'points' ? 'benchmarks/point_backends/measure_render_v2.mjs' : 'benchmarks/geometry_geoarrow/measure_first_frame_playwright.mjs';
    const args = kind === 'points' ? [script, file, '3000', '12'] : [script, '--html', file, '--timeout-ms', '3000', '--expected-rows', '12'];
    const run = spawnSync(process.execPath, args, {encoding: 'utf8', timeout: 30000});
    try {
      const result = JSON.parse(run.stdout.trim().split('\n').at(-1));
      assert.equal(result.success ?? result.ok, variant === 'valid', JSON.stringify(result));
      if (variant === 'valid') assert.equal(result.observed_rows, 12);
      console.log(`PASS ${kind}/${variant}`);
    } catch (e) { failed++; console.error(`FAIL ${kind}/${variant}: ${e.message}`); }
  }
}
process.exitCode = failed ? 1 : 0;
