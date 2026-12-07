import assert from 'node:assert/strict';
import { registerHooks } from 'node:module';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setImmediate as settle } from 'node:timers/promises';
import test from 'node:test';
import { Client, ClientFailure } from '../../bundle/client.js';

// Supply only the two DSH host packages; exercise the shipped apply/refresh loop.
const peers = new Map([
  ['@deepseek-ai/dsh-mcp-client', 'export {};'],
  ['@deepseek-ai/schemastery', 'const z = new Proxy({}, {get: () => () => z}); export default z;'],
]);
const hooks = registerHooks({ resolve(name, context, next) {
  return peers.has(name)
    ? { shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(peers.get(name))}` }
    : next(name, context);
} });
const { apply } = await import('../../bundle/index.js');
hooks.deregister();

test('repeated unbound 401s retry bind without recycling the login MCP', async (t) => {
  const values = { enabled: true, clientUrl: 'http://127.0.0.1:1', targetSession: 'test', peerAccount: '', pollMs: 60000 };
  const config = Object.fromEntries(Object.keys(values).map(k => [k, { get: () => values[k] }]));
  const agent = { session: { id: 'test' } };
  const listeners = {}, starts = [], disposals = [];
  const bind = t.mock.method(Client.prototype, 'bind', () => { throw new ClientFailure('unauthenticated', 401); });
  let teardown, status, now = 0;
  t.mock.method(Date, "now", () => now);
  await apply({
    profileContext: { dir: '.' }, agents: { get: () => agent }, inject() {}, emit() {},
    on(event, fn) { listeners[event] = fn; },
    effect(fn) { const cleanup = fn(); if (cleanup) teardown = cleanup; },
    tools: { register(tool) { status = tool.execute; } }, systemPrompt: { section() {} },
    plugin(_, { env }) { starts.push(env); return { dispose: () => { disposals.push(env); } }; },
  }, config);
  t.after(() => teardown());
  async function refresh() { listeners['loader/volatile-update'](); await settle(); }
  await refresh();
  assert.equal(bind.mock.callCount(), 1);
  now = 1_000;
  await refresh();
  now = 3_000;
  await refresh();
  assert.equal(bind.mock.callCount(), 3);
  assert.equal((await status()).state, 'login_required');
  assert.deepEqual(starts, [{ BB_CLIENT_BASE_URL: values.clientUrl }]);
  assert.deepEqual(disposals, []);
  const run = name => listeners['tools/pre-execute']({ name, agent }, () => 'allow');
  for (const name of ['login_account', 'register_account']) assert.equal(await run(`mcp__bb__${name}`), 'allow');
  assert.equal((await run('mcp__bb__send_message')).kind, 'deny');
  values.clientUrl = 'http://127.0.0.1:2';
  await refresh();
  assert.deepEqual(disposals, [starts[0]]);
  assert.deepEqual(starts[1], { BB_CLIENT_BASE_URL: values.clientUrl });
  values.enabled = false;
  await refresh();
  assert.deepEqual(disposals, starts);
  assert.equal(starts.length, 2);
});

test("mount and recovery retry the existing binding, degrade after 20 failures, and still fence an owner conflict", async t => {
  const { Bridge } = await import("../../bundle/bridge.js");
  let now = 0, intentionalFailure = true, conflict = false;
  t.mock.method(Date, "now", () => now);
  const waits = [], diagnostics = [];
  const logger = t.mock.method(console, "warn", () => {});
  const listeners = {};
  const agent = { session: { id: "test" } };
  const bind = t.mock.method(Client.prototype, "bind", function () {
    this.identity = {account: "10000001", auth_generation: "g", consumer_id: "c", binding_revision: 1};
    this.features = [];
  });
  t.mock.method(Client.prototype, "check", () => {
    if (conflict) throw new ClientFailure("stale_binding");
  });
  let startupMounts = 0;
  t.mock.method(Bridge.prototype, "mount", () => {
    if (++startupMounts === 1) throw new Error("private injected failure");
  });
  t.mock.method(Bridge.prototype, "close", async () => {});
  t.mock.method(Bridge.prototype, "installOperations", () => {});
  t.mock.method(Bridge.prototype, "tick", async () => {});
  const recover = t.mock.method(Bridge.prototype, "recover", async () => {
    if (intentionalFailure) throw new Error("private recovery failure");
  });
  const config = Object.fromEntries(Object.entries({
    enabled: true, clientUrl: "http://127.0.0.1:1", targetSession: "test", peerAccount: "", pollMs: 60_000,
  }).map(([key, value]) => [key, {get: () => value}]));
  let close, fetchStatus;
  await apply({
    profileContext: {dir: "."}, agents: {get: () => agent},
    on(event, fn) { listeners[event] = fn; },
    emit(event, data) { if (event === "bb-bridge/error") diagnostics.push(data); },
    inject(_, register) {
      register({
        effect: fn => fn(),
        connection: {fetch: {register: ({fetch}) => { fetchStatus = fetch; }}},
      });
    },
    effect(fn) { const cleanup = fn(); if (cleanup) close = cleanup; },
    tools: {register() {}}, systemPrompt: {section() {}},
    plugin: () => ({dispose() {}}),
  }, config);
  t.after(() => close());
  const status = async () => (await fetchStatus()).json();
  async function refresh() { listeners["loader/volatile-update"](); await settle(); }
  for (let attempt = 1; attempt <= 20; attempt++) {
    const snapshot = await status();
    assert.equal(snapshot.state, attempt < 20 ? "connecting" : "degraded");
    assert.equal(snapshot.error, attempt === 1 ? "mount_failed" : "recover_failed");
    assert.equal(snapshot.retry_count, attempt);
    assert.equal(snapshot.startup_check.state, "waiting");
    assert.equal(bind.mock.callCount(), 1);
    waits.push(snapshot.retry_in_ms);
    if (attempt === 20) break;
    now += snapshot.retry_in_ms - 1;
    await refresh();
    assert.equal(startupMounts, attempt, "deadline suppresses extra attempts");
    now += 1;
    await refresh();
  }
  assert.deepEqual(waits, [1000, 2000, 4000, 8000, 16000, ...Array(14).fill(30000), 300000]);
  assert.equal(recover.mock.callCount(), 19);
  assert.ok(diagnostics.every(item => !JSON.stringify(item).includes("private")));
  const messages = logger.mock.calls.map(call => call.arguments[0]);
  assert.ok(messages.some(message => message.includes('"code":"mount_failed"')));
  assert.ok(messages.some(message => message.includes('"code":"recover_failed"')));
  assert.ok(messages.every(message => !message.includes("private")));
  intentionalFailure = false;
  now += 299_999;
  await refresh();
  assert.equal((await status()).state, "degraded");
  now += 1;
  await refresh();
  assert.equal((await status()).state, "bound");
  assert.equal((await status()).startup_check.state, "passed");
  assert.equal((await status()).retry_count, 0);
  assert.equal(bind.mock.callCount(), 1);

  conflict = true;
  await refresh();
  assert.equal((await status()).state, "blocked");
  assert.equal((await status()).error, "stale_binding");
  assert.equal((await status()).retry_in_ms, null);
  conflict = false;
  now += 600_000;
  await refresh();
  assert.equal((await status()).state, "blocked");
  assert.equal(bind.mock.callCount(), 1);
});

test("a malformed binding lookup pauses work and retries the same binding when the contract recovers", async t => {
  const { Bridge } = await import("../../bundle/bridge.js");
  const root = await mkdtemp(join(tmpdir(), "bb-binding-contract-"));
  let close;
  t.after(async () => {
    await close?.();
    await rm(root, {recursive: true, force: true});
  });
  const auth = {account: "10000001", auth_generation: "generation"};
  const identity = {...auth, consumer_id: "consumer", binding_revision: 2};
  const binding = {identity, session_id: "session", active: true};
  let lookup = binding, checks = 0, binds = 0, now = 0;
  t.mock.method(Date, "now", () => now);
  t.mock.method(console, "warn", () => {});
  t.mock.method(Client.prototype, "raw", async (path, body, owner) => {
    switch (path) {
      case "/v2/protocol/negotiate":
        return {selected_version: 2, contract: "dea467-local-v2", owner_header: "X-BB-Consumer-Key"};
      case "/v2/status":
        return {protocol_version: 2, auth};
      case "/v2/consumers/create":
        assert.deepEqual(body, {expected_auth: auth, session_id: "session"});
        return {...binding, identity: {...identity, binding_revision: 1}};
      case "/v2/consumers/bind":
        binds++;
        assert.deepEqual(body, {expected_auth: auth, consumer_id: "consumer",
          expected_binding_revision: 1, session_id: "session"});
        return binding;
      case "/v2/consumers/get":
        checks++;
        assert.match(owner, /^[A-Za-z0-9_-]{43}$/);
        assert.deepEqual(body, {expected_auth: auth, consumer_id: "consumer"});
        return lookup;
      default:
        assert.fail(path);
    }
  });
  const tick = t.mock.method(Bridge.prototype, "tick", async () => {});
  for (const method of ["mount", "installOperations", "recover", "close"])
    t.mock.method(Bridge.prototype, method, async () => {});
  const config = Object.fromEntries(Object.entries({
    enabled: true, clientUrl: "http://127.0.0.1:9187", targetSession: "session",
    peerAccount: "", pollMs: 30_000,
  }).map(([key, value]) => [key, {get: () => value}]));
  config.stateDirectory = root;
  const agent = {session: {id: "session"}}, listeners = {};
  let fetchStatus;
  await apply({
    profileContext: {dir: root}, agents: {get: () => agent},
    on(event, fn) { listeners[event] = fn; },
    inject(_, fn) {
      fn({effect: register => register(), connection: {fetch: {register(route) { fetchStatus = route.fetch; }}}});
    },
    effect(fn) { const cleanup = fn(); if (cleanup) close = cleanup; },
    tools: {register() {}}, systemPrompt: {section() {}},
    plugin: () => ({dispose() {}}),
  }, config);
  const status = async () => (await fetchStatus()).json();
  async function refresh() { listeners["loader/volatile-update"](); await settle(); }
  assert.equal((await status()).state, "bound");

  lookup = {identity, session_id: "session"};
  await refresh();
  const waiting = await status();
  assert.equal(waiting.error, "local_contract_mismatch");
  assert.equal(waiting.state, "connecting");
  assert.equal(waiting.retry_in_ms, 1000);
  assert.equal(tick.mock.callCount(), 1);
  const tool = await listeners["tools/pre-execute"]({name: "mcp__bb__send_message", agent}, () => "allowed");
  assert.equal(tool.kind, "deny");

  lookup = binding;
  now = 999;
  await refresh();
  assert.equal(checks, 1);
  now = 1000;
  await refresh();
  assert.equal((await status()).state, "bound");
  assert.equal((await status()).retry_count, 0);
  assert.equal(checks, 2);
  assert.equal(binds, 1);
  assert.equal(tick.mock.callCount(), 2);

  lookup = {...binding, active: false};
  await refresh();
  assert.equal((await status()).state, "blocked");
  assert.equal((await status()).error, "stale_binding");
  assert.equal((await status()).retry_in_ms, null);
  lookup = binding;
  now += 600_000;
  await refresh();
  assert.equal((await status()).state, "blocked");
  assert.equal(checks, 3);
  assert.equal(binds, 1);
});
