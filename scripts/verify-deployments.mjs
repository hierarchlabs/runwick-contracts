// Checks every contract in deployments/56/deployments.json against BNB Smart Chain mainnet (chain ID 56).
//
//   npm run verify            compile the published inputs and compare them with the code on chain, then read the state
//   npm run verify:offline    compile and compare the inputs with this repository only
//
// It reads public data and sends nothing. BSC_RPC_URL replaces the default public BNB Chain node.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { existsSync, readFileSync } from 'node:fs';
import { isMainThread, parentPort, Worker, workerData } from 'node:worker_threads';

const folder = new URL('../', import.meta.url), file = (path) => readFileSync(new URL(path, folder), 'utf8').replace(/\r\n/g, '\n');
const offline = process.argv.includes('--offline'), rpc = process.env.BSC_RPC_URL || 'https://bsc-dataseed.bnbchain.org';
const { chainId, contracts, modules } = JSON.parse(file('deployments/56/deployments.json'));
assert.equal(chainId, 56);

async function call(method, params) {
  for (let attempt = 0; ; attempt++) {
    try {
      const answer = await fetch(rpc, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }), signal: AbortSignal.timeout(15_000) });
      const { result, error } = await answer.json();
      if (error) throw new Error(error.message);
      return result;
    } catch (error) {
      if (attempt === 5) throw error;
      await new Promise((done) => setTimeout(done, 500 * (attempt + 1)));
    }
  }
}

/** Runtime code of a published compiler input. Immutable values are written at deployment, so their places are set to zero on both sides. */
function compile(input, entry, name) {
  const solc = createRequire(import.meta.url)('solc');
  const settings = { ...input.settings, outputSelection: { [entry]: { [name]: ['evm.deployedBytecode'] } } };
  const output = JSON.parse(solc.compile(JSON.stringify({ ...input, settings })));
  const errors = (output.errors ?? []).filter((row) => row.severity === 'error');
  assert.equal(errors.length, 0, errors[0]?.formattedMessage);
  return output.contracts[entry][name].evm.deployedBytecode;
}
const masked = (hex, references) => {
  const bytes = Buffer.from(hex.replace(/^0x/, ''), 'hex');
  for (const { start, length } of Object.values(references).flat()) bytes.fill(0, start, start + length);
  return bytes;
};

async function check(row) {
  const text = file(`deployments/56/standard-json/${row.address}.json`), input = JSON.parse(text);
  assert.equal(createHash('sha256').update(text).digest('hex'), row.inputSha256, 'checksum of the compiler input');
  // The sources in this repository are the published ones: src/ for current contracts, archive/ where a later version replaced a file.
  for (const [path, source] of Object.entries(input.sources)) {
    if (!path.startsWith('src/')) continue;
    const places = [`archive/${row.archive}/${path}`, path].filter((place) => existsSync(new URL(place, folder)));
    assert.ok(places.length && file(places[0]) === source.content.replace(/\r\n/g, '\n'), `${places[0] ?? path} differs from the published source`);
  }
  const code = compile(input, row.entry, row.contract);
  if (offline) return;
  const live = await call('eth_getCode', [row.address, 'latest']);
  assert.ok(masked(live, code.immutableReferences).equals(masked(code.object, code.immutableReferences)), 'the code on chain differs from the source');
}

// Each compilation takes a few seconds, so three threads share the list.
if (!isMainThread) {
  for (const row of contracts.filter((_, index) => index % workerData.of === workerData.part)) {
    await check(row).then(() => parentPort.postMessage({ row }), (error) => parentPort.postMessage({ row, error: error.message }));
  }
  process.exit(0);
}
if (!offline) assert.equal(Number(await call('eth_chainId', [])), 56, 'The node does not serve BNB Smart Chain mainnet');
let failed = 0, seen = 0;
await Promise.all([0, 1, 2].map((part) => new Promise((done, stop) => {
  const worker = new Worker(new URL(import.meta.url), { workerData: { part, of: 3 }, argv: process.argv.slice(2) });
  worker.on('message', ({ row, error }) => {
    seen++;
    if (error) failed++;
    console.log(error ? 'FAIL' : 'ok  ', row.status.padEnd(20), row.address, row.contract, error ?? '');
  });
  worker.on('error', stop).on('exit', done);
})));
assert.equal(seen, contracts.length, 'not every contract was checked');
if (!offline) {
  // FounderModuleRegistry.current(bytes32) and pending(bytes32)
  const registry = contracts.find((row) => row.contract === 'FounderModuleRegistry').address;
  for (const module of modules) for (const [name, selector] of [['current', module.selectors.current], ['pending', module.selectors.pending]]) {
    const address = '0x' + (await call('eth_call', [{ to: registry, data: selector + module.id.slice(2) }, 'latest'])).slice(26, 66), expected = module[name] ?? '0x' + '0'.repeat(40);
    if (address !== expected.toLowerCase()) { failed++; console.error('CHANGED', module.name, name, address, 'recorded', expected); }
    else console.log('ok  ', `module ${module.name}, ${name}:`, module[name] ?? 'none');
  }
}
console.log(failed ? `${failed} difference(s)` : `${contracts.length} contracts agree`);
process.exitCode = failed ? 1 : 0;
