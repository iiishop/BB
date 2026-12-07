import assert from "node:assert/strict";
import { mkdtemp, readdir, readFile, rm, writeFile, mkdir } from "node:fs/promises";
import { registerHooks } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Client } from "../../bundle/client.js";
import { digest } from "../../bundle/store.js";

const hostModules = new Map([
  ["@deepseek-ai/dsh-mcp-client", "export {};"],
  ["@deepseek-ai/schemastery", "const z = new Proxy({}, {get: () => () => z}); export default z;"],
]);
const hooks = registerHooks({resolve(name, context, next) {
  return hostModules.has(name)
    ? {shortCircuit: true, url: `data:text/javascript,${encodeURIComponent(hostModules.get(name))}`}
    : next(name, context);
}});
const {apply} = await import("../../bundle/index.js");
hooks.deregister();

function syntheticRows() {
  const identity = {account: "10000001", consumer_id: "synthetic-upgrade", auth_generation: "fixture", binding_revision: 3};
  const session = "synthetic-upgrade-session";
  const rows = Array.from({length: 180}, (_, index) => {
    const position = index + (index < 5 ? 10 : 1);
    const peer = index < 5 ? "group:" + "0".repeat(32)
      : ["10000002", "10000003", "10000004", "10000005"][index % 4];
    return {
      key: digest(["synthetic", index]), version: 1, account: identity.account,
      consumer: identity.consumer_id, revision: 2, session, sessionCreatedAt: 1,
      position, peer, messageId: `message-${index}`, nativeId: `native-${index}`,
      turn: index, attempt: `attempt-${index}`, receiptId: `receipt-${index}`,
      requestDigest: digest(["synthetic-presentation", index]),
      state: index < 50 ? "presented" : "completed",
    };
  });
  return {rows, identity};
}

async function replay(t, root, rows, identity) {
  const presented = rows.filter(row => row.state === "presented");
  const groupRows = presented.filter(row => row.peer.startsWith("group:"));
  assert.equal(rows.length, 180);
  assert.equal(presented.length, 50);
  assert.equal(groupRows.length, 5);

  // The archived journal has no native host stream or live server. Reconstruct
  // only the successful native evidence seam and emulate authorized receipt/ACK.
  const facts = presented.flatMap(row => [
    {type: "user/message", data: {id: row.nativeId}},
    {type: "turn/end", data: {turn: row.turn, reason: {kind: "completed"}}},
  ]);
  const confirmed = new Set(), watermarks = new Map();
  const receipt = new Map(presented.map(row => [row.receiptId, row]));
  const streams = new Map(rows.map(row => [row.peer, row.peer.startsWith("group:") ? 9 : 0]));
  let consumptionReads = 0;
  t.mock.method(Client.prototype, "bind", function () {
    this.identity = identity;
    this.features = ["directory_refs", "federation_events"];
  });
  t.mock.method(Client.prototype, "check", async () => {});
  t.mock.method(Client.prototype, "call", async (path, body) => {
    switch (path) {
      case "chat/confirm_presentation": {
        assert.equal(body.receipt_ids.length, 1);
        const item = receipt.get(body.receipt_ids[0]);
        assert.ok(Boolean(item && body.attempt_id === item.attempt && body.request_digest === item.requestDigest));
        confirmed.add(item.key);
        return {confirmed_receipt_ids: body.receipt_ids};
      }
      case "chat/consumption":
      case "chat/ack_messages": {
        const peer = body.conversation?.id ?? body.account;
        assert.ok(streams.has(peer), "request uses archived conversation selector");
        const through = watermarks.get(peer) ?? streams.get(peer);
        if (path === "chat/consumption") {
          if (peer.startsWith("group:")) consumptionReads++;
          return {consumed_through: through};
        }
        assert.ok(body.through_position > through);
        assert.ok(presented.some(row => row.peer === peer && row.position === body.through_position &&
          confirmed.has(row.key)), "ACK is backed by its original presentation receipt");
        watermarks.set(peer, body.through_position);
        return {consumed_through: body.through_position};
      }
      case "events/subscribe":
        assert.equal(body.discover, true);
        return {};
      case "events/read":
        return {items: [], next_cursor: 0, has_more: false};
      case "notifications/get":
        return {enabled: false, revision: 1};
      case "notifications/changes":
        return {items: [], next_cursor: 0, through_cursor: 0, has_more: false, settings: {enabled: false, revision: 1}};
      default:
        assert.fail(path);
    }
  });
  const first = rows[0];
  const agent = {
    session: {id: first.session, header: {createdAt: first.sessionCreatedAt}, snapshotEvents: () => facts},
    ctx: {tools: {register: () => () => {}}},
    inbox: {nextTurn: [], nextStep: [], remove() {}},
    runMaintenance: async fn => fn(), whenIdle: async () => {}, cancel() {},
    status: "idle",
  };
  let close, status;
  const config = Object.fromEntries(Object.entries({
    enabled: true, clientUrl: "http://127.0.0.1:9187", targetSession: first.session,
    peerAccount: "", pollMs: 30000,
  }).map(([key, value]) => [key, {get: () => value}]));
  config.stateDirectory = root;
  const tools = {
    register(tool) { status = tool.execute; },
    schemas: () => [],
    get(name) {
      if (name !== "mcp__bb__control_voice_call") return {parameters: {required: ["operation_id"]}};
    },
  };
  const ctx = {
    profileContext: {dir: root}, tools, sessions: {flush: async () => true},
    agents: {get: () => agent}, systemPrompt: {section() {}}, on() {}, emit() {}, inject() {},
    effect(fn) { const cleanup = fn(); if (cleanup) close = cleanup; },
    async plugin(plugin) {
      plugin.apply?.(ctx);
      return {dispose: async () => {}};
    },
  };
  await apply(ctx, config);
  try {
    const health = await status();
    assert.equal(health.state, "bound");
    assert.equal(health.recovery.items.length, 180);
    assert.equal(health.recovery.items.filter(row => row.state === "completed").length, 180);
    assert.equal(confirmed.size, 50);
    assert.equal(consumptionReads, 5);
    for (const row of groupRows) assert.ok(confirmed.has(row.key));
  } finally {
    await close();
  }
}

test("185 synthetic snapshots deduplicate to 180 and settle all 50 presented, including five keyless groups", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-upgrade-fixture-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const {rows, identity} = syntheticRows();
  const directory = join(root, "journal", digest([identity.account, identity.consumer_id]));
  await mkdir(directory, {recursive: true});
  for (const row of rows)
    await writeFile(join(directory, `2-${row.key}.json`), JSON.stringify(row));
  for (const row of rows.slice(0, 5))
    await writeFile(join(directory, `1-${row.key}.json`), JSON.stringify({...row, revision: 1, state: "prepared"}));
  assert.equal((await readdir(directory)).length, 185);
  await replay(t, root, rows, identity);
});

if (process.env.BB_PRIVATE_UPGRADE_FIXTURE) {
  test("isolated private archive settles all 50 presented and reaches bound", async t => {
    const root = process.env.BB_PRIVATE_UPGRADE_FIXTURE;
    const rows = JSON.parse(await readFile(join(root, "rows.json"), "utf8"));
    const maxRevision = Math.max(...rows.map(row => row.revision));
    const identity = {
      account: rows[0].account, consumer_id: rows[0].consumer,
      auth_generation: "isolated-test-generation", binding_revision: maxRevision + 1,
    };
    await replay(t, root, rows, identity);
  });
}

test("the journal expires only the damaged key at its newest revision", async t => {
  const { Journal } = await import("../../bundle/store.js");
  const root = await mkdtemp(join(tmpdir(), "bb-upgrade-corrupt-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const {rows: [invalid, neighbor], identity} = syntheticRows();
  const initial = new Journal(root, identity);
  await initial.open();
  await initial.put(invalid);
  await initial.put(neighbor);
  const damaged = join(initial.root, `4-${invalid.key}.json`);
  await writeFile(damaged, "{");
  const reopened = new Journal(root, {...identity, binding_revision: 5});
  await reopened.open();
  assert.equal(reopened.unreadable.size, 1);
  assert.ok(reopened.unreadable.has(invalid.key));
  assert.equal(reopened.get(invalid.key), undefined);
  assert.equal(reopened.get(neighbor.key).state, "presented");
  assert.equal(await readFile(damaged, "utf8"), "{");
});
