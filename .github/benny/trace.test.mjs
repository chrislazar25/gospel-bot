import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const script = fileURLToPath(new URL('trace.sh', import.meta.url));
const runInfo = { harness: 'OpenCode', version: 'v2.3.0', model: 'ollama-cloud/glm-5.3', reasoning: 'high' };
const routing = { ISSUE: '40', GITHUB_RUN_ID: '7', GITHUB_RUN_ATTEMPT: '2', TRACES_REPO: 'owner/traces' };

function workspace(events, { scanFinds = false } = {}) {
  const directory = mkdtempSync(join(tmpdir(), 'benny-trace-test-'));
  mkdirSync(join(directory, 'benny'));
  writeFileSync(join(directory, 'benny', 'triage.ndjson'), events.map(event => JSON.stringify(event)).join('\n') + '\n');
  writeFileSync(join(directory, 'benny', 'triage.stderr'), '');
  writeFileSync(join(directory, 'benny', 'triage-run.json'), JSON.stringify(runInfo));
  writeFileSync(join(directory, 'scan'), `#!/bin/sh\nexit ${scanFinds ? 1 : 0}\n`, { mode: 0o755 });
  execFileSync('openssl', ['genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048', '-out', join(directory, 'private.pem')], { stdio: 'ignore' });
  execFileSync('openssl', ['pkey', '-in', join(directory, 'private.pem'), '-pubout', '-out', join(directory, 'public.pem')], { stdio: 'ignore' });
  return directory;
}

function pack(directory) {
  const result = spawnSync('bash', [script, 'pack', 'triage', 'success'], {
    encoding: 'utf8',
    env: {
      ...process.env, RUNNER_TEMP: directory, GITHUB_OUTPUT: join(directory, 'output'),
      BENNY_SCAN_SECRETS: join(directory, 'scan'), BENNY_TRACE_PUBLIC_KEY: join(directory, 'public.pem'),
    },
  });
  assert.equal(result.status, 0, result.stderr);
  const outputs = Object.fromEntries(readFileSync(join(directory, 'output'), 'utf8').trim().split('\n')
    .map(line => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1)]));
  return { log: result.stdout, ...outputs };
}

function open(directory, sealed) {
  return JSON.parse(execFileSync('bash', [script, 'open', join(directory, 'private.pem')], { input: sealed, encoding: 'utf8' }));
}

const events = [
  { type: 'step_start', timestamp: 1000, part: {} },
  { type: 'reasoning', timestamp: 1500, part: { text: 'The reporter names December 5, so check that file.' } },
  { type: 'tool_use', timestamp: 2000, part: { tool: 'read', state: { status: 'completed', input: { path: 'content/messages/2026-12-05.txt' }, output: 'Mission of the Twelve <MT 10:7-8>' } } },
  { type: 'text', timestamp: 4000, part: { text: '{"verdict":"other"}' } },
  { type: 'step_finish', timestamp: 4100, part: { reason: 'stop', cost: 0.0123, tokens: { input: 900, output: 40, cache: { read: 100 } } } },
];

test('a packed trace is sealed in the job output and opens to a readable page', () => {
  const directory = workspace(events);
  try {
    const { trace, run_info: info, log } = pack(directory);
    assert.doesNotMatch(trace, /Mission of the Twelve/);
    assert.doesNotMatch(Buffer.from(trace.split('.')[1], 'base64').toString('latin1'), /Mission/);
    assert.match(log, /1 steps, 1 tool calls, 900 tokens in, 40 out, cost \$0\.0123/);
    assert.deepEqual(JSON.parse(Buffer.from(info, 'base64').toString()), { ...runInfo, stage: 'triage' });

    const bundle = open(directory, trace);
    assert.equal(bundle.events.length, events.length);
    assert.equal(bundle.cut, null);
    writeFileSync(join(directory, 'bundle.json'), JSON.stringify(bundle));
    const page = execFileSync('bash', [script, 'render', join(directory, 'bundle.json')], { encoding: 'utf8', env: { ...process.env, ISSUE: '40' } });
    assert.match(page, /\| Harness \| OpenCode v2\.3\.0 \|/);
    assert.match(page, /\| Reasoning \| high \|/);
    assert.match(page, /<summary>\+0s Thinking<\/summary>[\s\S]*The reporter names December 5/);
    assert.match(page, /\*\*Tool `read`\*\*, completed/);
    assert.match(page, /Mission of the Twelve &lt;MT 10:7-8&gt;/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test('a long trace keeps every event but cuts long strings to fit one job output', () => {
  const big = Array.from({ length: 40 }, (_, i) => ({
    type: 'tool_use', timestamp: 1000 + i, part: { tool: 'read', state: { status: 'completed', input: { path: `f${i}` },
      output: Array.from({ length: 6000 }, (_, j) => ((i * 7919 + j * 104729) % 65536).toString(36)).join(' ') } },
  }));
  const directory = workspace(big);
  try {
    const { trace } = pack(directory);
    assert.ok(trace.length <= 120000, `trace is ${trace.length} characters`);
    const bundle = open(directory, trace);
    assert.equal(bundle.events.length, big.length);
    assert.ok(bundle.cut > 0);
    assert.match(bundle.events[0].part.state.output, / \[cut\]$/);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test('a trace that looks like it holds a secret keeps only the run details', () => {
  const directory = workspace(events, { scanFinds: true });
  try {
    const bundle = open(directory, pack(directory).trace);
    assert.equal(bundle.withheld, true);
    assert.deepEqual(bundle.events, []);
    assert.equal(bundle.run.model, runInfo.model);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test('the credit names the run, and falls back to the trace link for details that are not plain names', () => {
  const directory = mkdtempSync(join(tmpdir(), 'benny-credit-test-'));
  const credit = details => {
    writeFileSync(join(directory, 'run.json'), JSON.stringify(details));
    return execFileSync('bash', [script, 'credit', 'fix', join(directory, 'run.json')], { encoding: 'utf8', env: { ...process.env, ...routing } }).trim();
  };
  const link = '[Private trace](https://github.com/owner/traces/blob/main/issues/40/run-7-2-fix.md)';
  try {
    assert.equal(credit(runInfo), `Ran on OpenCode v2.3.0, \`ollama-cloud/glm-5.3\`, reasoning high. ${link}`);
    assert.equal(credit({ ...runInfo, model: 'x](https://evil.example)' }), link);
    assert.equal(credit({ harness: 'OpenCode' }), link);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});
