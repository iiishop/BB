import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Bridge } from "../../bundle/bridge.js";
import { digest } from "../../bundle/store.js";

const account = "10000001",
  a = "10000002",
  b = "10000003";
const voiceCases = JSON.parse(await readFile(
  new URL("../../../server/contract/chat-v2-cases.json", import.meta.url),
  "utf8",
)).voice;

function voiceInput(bridge, {peer = a, id = "d", type = "call.incoming", ...extra} = {}) {
  const {event} = structuredClone(voiceCases.outputs.voice_events_read.result.items[0]);
  Object.assign(event, {
    event_id: "event-" + id + "-" + type,
    type, origin_identity: {...bridge.client.identity}, peer_account: peer,
    conversation: {type: "direct", id: "dm:" + [account, peer].sort().join(":")},
    ...extra,
  });
  Object.assign(event.call, {
    call_id: id.repeat(32),
    expires_at: Date.now() / 1000 + 120,
    state: type === "call.incoming" ? "ringing" : "ended",
  });
  return event;
}
function item(peer, position = 1) {
  return {
    message: {
      id: `${peer}-${position}`,
      position,
      sender_account: peer,
      target_account: account,
    },
    blocks: [],
    presentation: { receipt_id: `receipt-${peer}-${position}` },
  };
}
async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(), "bb-peers-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const hooks = {},
    facts = [],
    delivered = [],
    calls = [],
    cursors = new Map();
  const agent = {
    session: {
      id: "session",
      header: { createdAt: 1 },
      snapshotEvents: () => facts,
    },
    status: "idle",
    inbox: { nextTurn: [], nextStep: [], remove() {} },
    runMaintenance: async (fn) => fn(),
    followup: (m) => {
      delivered.push(m);
      agent.inbox.nextTurn.push(m);
    },
  };
  const ctx = {
    sessions: { flush: async () => true },
    plugin: async (plugin) => {
      plugin.apply({
        on: (name, fn) => {
          hooks[name] = fn;
        },
      });
      return { dispose() {} };
    },
  };
  const client = {
    identity: { account, consumer_id: "owner", binding_revision: 1 },
    check: async () => {},
    call: async (path, args) => {
      calls.push({ path, args });
      if (path === "operations/get") throw { status: 503 };
      if (path === "chat/consumption")
        return { consumed_through: cursors.get(args.account) ?? 0 };
      if (path === "chat/read_messages") return { items: [item(args.account)] };
      if (path === "chat/ack_messages")
        cursors.set(args.account, args.through_position);
      return {};
    },
  };
  const bridge = await new Bridge(ctx, agent, client, root).mount();
  bridge.history.prepare = async () => ({ content: [] });
  const plan = async (peer = a, extra = {}) =>
    bridge.operations.put({
      key: digest(["operation", peer]),
      operation_id: `op-${peer}`,
      kind: "send",
      peer,
      state: "dispatching",
      session: "session",
      sessionCreatedAt: 1,
      ...extra,
    });
  return { bridge, plan, hooks, facts, delivered, calls, cursors, agent };
}

test("one discovery subscription feeds summaries and preserves download scan", async (t) => {
  const f = await fixture(t), ticks = [];
  f.bridge.notifications.tick = async (peer) => ticks.push(peer);
  f.bridge.client.call = async (path, args) => {
    f.calls.push({ path, args });
    if (path === "events/read") return { items: [], has_more: false };
    return {};
  };
  await f.bridge.tick();
  assert.deepEqual(ticks, [undefined]);
  assert.deepEqual(f.calls.find(c => c.path === "events/subscribe").args, { discover: true });
  assert.ok(f.calls.some(c => c.path === "events/read"));
  assert.ok(!f.calls.some(c => c.path === "chat/read_messages"));
  assert.equal(f.bridge.journal.list().length, 0);
  assert.equal(f.cursors.size, 0);
});

test("voice pull uses the current peer and preserves downloads across pages", async (t) => {
  const f = await fixture(t);
  const {bridge} = f;
  const ringA = voiceInput(bridge);
  const ringB = voiceInput(bridge, {peer: b, id: "e"});
  const remote = voiceInput(bridge, {
    id: "f", peer_account: null, conversation: {type: "direct", id: "dm:" + "a".repeat(64)},
  });
  const remoteCollision = {...remote, peer_account: a};
  const stale = voiceInput(bridge, {id: "1"});
  stale.origin_identity.binding_revision++;
  const expired = voiceInput(bridge, {id: "2"});
  expired.call.expires_at = 1;
  const duplicate = {...ringA, event_id: "second-id-for-same-ring"};
  const endA = voiceInput(bridge, {type: "call.changed"});
  let events = [ringA, ringB, remote, remoteCollision, stale, expired, duplicate];
  const download = {type: "download.succeeded"};
  const downloaded = [];
  bridge.claimDownload = async (event, cursor) => downloaded.push({event, cursor});
  bridge.notifications.tick = async () => {};
  bridge.client.call = async (path, args) => {
    f.calls.push({path, args});
    if (path === "events/read") {
      if (args.after_cursor === 0) return {items: [], has_more: true, next_cursor: 10};
      return {
        items: [...events, download].map((event, index) => ({event, cursor: 11 + index})),
        has_more: false,
      };
    }
    if (path === "calls/status") return events.find(event => event.call.call_id === args.call_id).call;
    return {};
  };
  await bridge.tick(a);
  await bridge.tick(b);
  await bridge.tick(undefined);
  events = [endA];
  await bridge.tick(a);
  await bridge.tick(a);
  const reads = f.calls.filter(call => call.path === "events/read").map(call => call.args);
  assert.deepEqual(reads, [a, b, undefined, a, a].flatMap(peer_account => [0, 10].map(after_cursor =>
    ({include_calls: true, after_cursor, limit: 100, ...(peer_account ? {peer_account} : {})}))));
  assert.deepEqual(f.delivered.map(message => {
    const event = JSON.parse(message.content[0].text).message;
    assert.equal("origin_identity" in event, false);
    return [event.type, event.call.call_id, event.peer_account];
  }), [
    ["call.incoming", ringA.call.call_id, a],
    ["call.incoming", ringB.call.call_id, b],
    ["call.incoming", remote.call.call_id, null],
    ["call.changed", endA.call.call_id, a],
  ]);
  assert.equal(downloaded.length, 5);
  assert.ok(downloaded.every(item => item.event === download));
  assert.ok(f.calls.every(call => !/^chat\//.test(call.path)));
});

test("pending call is checked again before model admission", async (t) => {
  const f = await fixture(t);
  const {bridge} = f;
  const event = voiceInput(bridge);
  bridge.client.call = async path => path === "calls/status" ? event.call : {};
  await bridge.voice.claim(event, 1);
  const message = f.delivered[0];
  assert.ok(message);
  event.call.state = "ended";
  const decision = await f.hooks["agent/pre-step"](
    {agent: f.agent, turn: 1, messages: [message]},
    async () => ({kind: "enter", messages: [message]}),
  );
  assert.deepEqual(decision, {kind: "reject"});
  assert.equal(bridge.journal.list()[0].settlement, "call_unavailable");
  event.call.state = "ringing";
  await bridge.voice.claim(event, 1);
  assert.equal(f.delivered.length, 1);
});

test("recovery needs a fresh origin for an unpublished call and never replays projected calls", async (t) => {
  const f = await fixture(t);
  const {bridge} = f;
  bridge.client.identity.auth_generation = "generation-one";
  const event = voiceInput(bridge);
  bridge.client.call = async path => path === "calls/status" ? event.call : {};
  await bridge.voice.claim(event, 1);
  bridge.client.identity.binding_revision++;
  await bridge.recover();
  await bridge.voice.claim(event, 1);
  assert.equal(f.delivered.length, 1);
  assert.equal(bridge.journal.list()[0].state, "awaiting_read");
  const fresh = {...event, origin_identity: {...bridge.client.identity}};
  await bridge.voice.claim(fresh, 2);
  assert.equal(f.delivered.length, 2);
  f.facts.push({type: "user/message", data: f.delivered[1]});
  await bridge.recover();
  await bridge.voice.claim(fresh, 2);
  assert.equal(bridge.journal.list()[0].state, "completed");
  assert.equal(f.delivered.length, 2);
});

test("legacy event feed remains available after opt-in validation rejection only", async (t) => {
  const f = await fixture(t);
  const {bridge} = f;
  const download = {type: "download.succeeded"};
  let failure = {status: 422, code: "validation_error"};
  bridge.client.call = async (path, args) => {
    f.calls.push({path, args});
    if (args.include_calls) throw failure;
    return {items: [{event: download, cursor: 1}], has_more: false};
  };
  const page = await bridge.voice.read(0, a);
  assert.equal(page.items[0].event, download);
  assert.deepEqual(f.calls.map(call => call.args), [
    {after_cursor: 0, limit: 100, include_calls: true, peer_account: a},
    {after_cursor: 0, limit: 100},
  ]);
  failure = {status: 409, code: "stale_binding"};
  await assert.rejects(bridge.voice.read(0, a), error => error === failure);
  assert.equal(f.calls.length, 3);
});

test("recall events filter exact scoped previews without advancing consumption", async t => {
  const f = await fixture(t);
  const bridge = f.bridge;
  const conversation = {type: "direct", id: "dm:" + "a".repeat(64)};
  const make = (type, message_id, origin_identity = bridge.client.identity) => ({
    version: 2, type, event_id: `event-${message_id}`, conversation, message_id, origin_identity,
  });
  const events = [
    make("message.recall_pending", "pending"),
    make("message.recall_failed", "failed"),
    make("message.recalled", "recalled"),
    make("message.recalled", "stale", {...bridge.client.identity, binding_revision: 2}),
  ];
  const calls = [];
  bridge.client.call = async path => {
    calls.push(path);
    if (path === "events/read") return {
      items: events.map((event, index) => ({event, cursor: index + 1})),
      has_more: false,
    };
    assert.equal(path, "events/subscribe");
  };
  const preview = message_id => ({conversation, last_message: {message_id}});
  bridge.notifications.tick = async () => {
    assert.deepEqual(bridge.notifications.currentPreviews(
      ["pending", "failed", "recalled", "stale", "next"].map(preview), new Map(),
    ).map(item => item.last_message.message_id), ["stale", "next"]);
  };
  await bridge.tick();
  await bridge.tick();
  assert.deepEqual(calls, ["events/subscribe", "events/read", "events/subscribe", "events/read"]);
  assert.equal(bridge.journal.list().length, 0);
});

for (const address of ["projected", "authority"]) {
  test(`media revocation at the ${address} address only removes its group's preview and pending input`, async t => {
    const {bridge, agent} = await fixture(t);
    bridge.client.features = ["federation_events", "directory_refs"];
    const identity = bridge.client.identity;
    const conversation = {type: "group", id: "group:" + "1".repeat(32)};
    const groupId = address === "authority" ? "group:" + "9".repeat(32) : conversation.id;
    const first = {instance_id: "b".repeat(64), group_id: groupId};
    const second = {instance_id: "c".repeat(64), group_id: groupId};
    const messageId = "same-message";
    const preview = group_ref => ({
      conversation,
      group_ref,
      membership_revision: 1,
      last_message: {message_id: messageId},
    });
    const firstPreview = preview(first);
    const secondPreview = preview(second);
    const revoke = (group, origin_identity = identity) => ({
      event_id: "revoke-1", type: "media.revoked", version: 2, revision: 1, origin_identity,
      resource: {
        instance_id: group.instance_id,
        conversation: {...conversation, id: address === "authority" ? group.group_id : conversation.id},
        message_id: messageId,
        media_id: "same-media",
      },
    });
    const feed = [revoke(first), revoke(second, {...identity, binding_revision: 2}), revoke(first)];
    bridge.client.call = async (path, args) => {
      if (path === "chat/consumption") {
        return {consumed_through: 0, consumption_key: {
          identity, home_instance_id: "a".repeat(64), conversation,
          target_ref: args.target_ref, membership_revision: 1,
        }};
      }
      if (path === "chat/list_conversations") return {items: [firstPreview, secondPreview], next_cursor: null};
      if (path === "events/subscribe") return {};
      assert.equal(path, "events/read");
      return {items: feed.slice(args.after_cursor).map((event, i) => ({
        event, cursor: args.after_cursor + i + 1,
      })), next_cursor: feed.length, has_more: false};
    };
    const removed = [];
    agent.inbox.remove = id => {
      removed.push(id);
      agent.inbox.nextTurn = agent.inbox.nextTurn.filter(entry => entry.id !== id);
    };
    const message = item(b);
    Object.assign(message.message, {id: messageId, conversation});
    const pendingB = await bridge.claim(message, {targetRef: first});
    const pendingC = await bridge.claim(message, {targetRef: second});
    const allPreviews = [firstPreview, secondPreview];
    const revisions = await bridge.notifications.activeGroupRevisions(allPreviews);
    let expectedPreviews = [secondPreview];
    bridge.notifications.tick = async () => {
      assert.deepEqual(bridge.notifications.currentPreviews(allPreviews, revisions), expectedPreviews);
    };
    await bridge.tick();
    await bridge.tick();
    assert.equal(bridge.invalidatesPreview(firstPreview), true);
    assert.equal(bridge.invalidatesPreview(secondPreview), false);
    assert.deepEqual(removed, [pendingB.nativeId]);
    assert.deepEqual(agent.inbox.nextTurn.map(entry => entry.id), [pendingC.nativeId]);
    assert.equal(bridge.journal.get(pendingB.key).state, "awaiting_read");
    assert.equal(bridge.journal.get(pendingC.key).state, "prepared");
    const notice = {id: "bb-notice-test", content: [{type: "text", text: JSON.stringify({
      type: "conversation_notification", account, consumer_id: identity.consumer_id,
      conversations: allPreviews,
    })}]};
    const modelStep = await bridge.notifications.prepareModelStep({kind: "enter", messages: [notice]});
    assert.deepEqual(JSON.parse(modelStep.messages[0].content[0].text).conversations, [secondPreview]);
    await assert.rejects(bridge.notifications.beforeModel({messages: [notice]}), /invalidated a preview/);
    await bridge.notifications.beforeModel({messages: modelStep.messages});

    // The same event ID on the other source has an independent effect.
    feed.push(revoke(second));
    expectedPreviews = [];
    await bridge.tick();
    assert.deepEqual(removed, [pendingB.nativeId, pendingC.nativeId]);
    assert.equal(bridge.journal.get(pendingC.key).state, "awaiting_read");
  });
}

for (const failure of [
  { status: 409, code: "stale_identity" },
  { status: 409, code: "stale_binding" },
  { status: 401, code: "unauthenticated" },
  { status: 503, code: "storage_unavailable" },
]) {
  test(`subscription ${failure.code} must still stop the tick`, async (t) => {
    const f = await fixture(t);
    f.bridge.client.call = async () => { throw failure; };
    await assert.rejects(f.bridge.tick(a), (error) => error === failure);
  });
}

test("poll errors remain visible instead of being swallowed", async (t) => {
  const f = await fixture(t);
  const failure = new Error("Session flush failed");
  f.bridge.client.call = async path => {
    if (path === "events/read") return {items: [], has_more: false};
    assert.equal(path, "events/subscribe");
  };
  f.bridge.notifications.tick = async () => { throw failure; };
  await assert.rejects(f.bridge.tick(a), (error) => error === failure);
});

test("notification backend outage still drains the existing download feed", async t => {
  const f = await fixture(t);
  const failure = Object.assign(new Error("Unavailable"), {code: "upstream_unavailable"});
  const download = {type: "download.succeeded", task_id: "synthetic"};
  const delivered = [];
  f.bridge.notifications.tick = async () => { throw failure; };
  f.bridge.client.call = async path => path === "events/read"
    ? {items: [{event: download, cursor: 1}], has_more: false}
    : {};
  f.bridge.claimDownload = async (event, cursor) => delivered.push({event, cursor});
  await assert.rejects(f.bridge.tick(), error => error === failure);
  assert.deepEqual(delivered, [{event: download, cursor: 1}]);
});

test("legacy claim guard: pending A does not suppress B; A cannot claim via passive or query", async (t) => {
  const f = await fixture(t);
  await f.plan();
  await f.bridge.claim(item(b));
  assert.equal(f.delivered.length, 1);
  await f.bridge.claim(item(b));
  assert.equal(
    f.delivered.length,
    1,
    "pending native delivery is not duplicated",
  );
  await f.bridge.claim(item(a));
  await f.bridge.claim(item(a));
  await f.bridge.claim(item(a), { callId: "query" });
  assert.equal(f.bridge.journal.list().filter((r) => r.peer === a).length, 0);
});

test("wait ownership is peer scoped and post-query uses the same claim guard", async (t) => {
  const f = await fixture(t);
  await f.plan();
  const exec = (peer, callId) => ({
    agent: f.agent,
    name: "mcp__bb__wait_messages",
    arguments: { account: peer, seen_position: 0 },
    callId,
  });
  await assert.rejects(
    f.hooks["tools/pre-execute"](exec(a, "a"), async () => {}),
  );
  await f.hooks["tools/pre-execute"](exec(b, "b"), async () => {});
  await f.bridge.claim(item(b));
  assert.equal(f.delivered.length, 0);
  const c = "10000004";
  await f.bridge.claim(item(c));
  assert.equal(f.delivered.length, 1);
  await f.hooks["tools/post-execute"](
    exec(b, "b"),
    { value: { structuredContent: { items: [item(b)] } } },
    async () => ({ kind: "accept" }),
  );
  assert.equal(f.bridge.waiters.size, 0);
  assert.equal(f.bridge.journal.list().find((r) => r.peer === b).callId, "b");
});

test("uncertain incoming A cannot block B, including recovery of reserved input", async (t) => {
  const f = await fixture(t);
  await f.bridge.claim(item(a));
  const row = f.bridge.journal.list()[0];
  await f.bridge.journal.put({ ...row, state: "uncertain" });
  await f.bridge.claim(item(b));
  assert.equal(f.delivered.length, 2);
  await f.bridge.claim(item(a, 2), { callId: "query" });
  assert.equal(f.bridge.journal.list().length, 2);
  await f.plan(b);
  f.agent.inbox.nextTurn = [];
  const before = f.delivered.length;
  await f.bridge.recover();
  assert.equal(
    f.delivered.length,
    before,
    "recovery cannot bypass peer uncertainty",
  );
});

test("unknown legacy scope permits input but withholds confirmation/ACK; terminal recovery releases it", async (t) => {
  const f = await fixture(t);
  await f.plan(undefined, { peer: undefined });
  await f.bridge.claim(item(b));
  assert.equal(f.delivered.length, 1);
  let row = f.bridge.journal.list()[0];
  row = await f.bridge.journal.put({
    ...row,
    state: "presented",
    turn: 1,
    requestDigest: "proof",
  });
  f.facts.push(
    { type: "user/message", data: { id: row.nativeId } },
    { type: "turn/end", data: { turn: 1, reason: { kind: "completed" } } },
  );
  await f.bridge.settle(row);
  assert.equal(
    f.calls.filter((c) => /confirm_presentation|ack_messages/.test(c.path))
      .length,
    0,
  );
  for (const p of f.bridge.operations.rows.values())
    await f.bridge.operations.put({ ...p, state: "failed_absent" });
  await f.bridge.settle(row);
  assert.equal(f.cursors.get(b), 1);
  assert.equal(f.bridge.journal.get(row.key).state, "completed");
});

test("unresolved operation blocks settlement of target and source peers only", async (t) => {
  const f = await fixture(t);
  await f.bridge.claim(item(a));
  await f.bridge.claim(item(b));
  await f.plan(a);
  for (let row of f.bridge.journal.list()) {
    row = await f.bridge.journal.put({
      ...row,
      state: "presented",
      turn: 1,
      requestDigest: "proof",
    });
    f.facts.push({ type: "user/message", data: { id: row.nativeId } });
  }
  f.facts.push({
    type: "turn/end",
    data: { turn: 1, reason: { kind: "completed" } },
  });
  for (const row of f.bridge.journal.list()) await f.bridge.settle(row);
  assert.equal(f.cursors.get(a), undefined);
  assert.equal(f.cursors.get(b), 1);
  await f.plan(a, { sourcePeers: [b] });
  assert.equal(f.bridge.operations.blocks(b), true);
});

test("recovery of an absent old-session operation does not demand that session", async (t) => {
  const f = await fixture(t);
  await f.plan(a, { session: "old-session" });
  const call = f.bridge.client.call;
  f.bridge.client.call = async (path, args) => {
    if (path === "operations/get") throw { status: 404, code: "not_found" };
    return call(path, args);
  };
  await f.bridge.recover();
  assert.equal(f.bridge.operations.status()[0].state, "failed_absent");
  await f.bridge.claim(item(a));
  assert.equal(f.delivered.length, 1);
});

test("wait/query arriving after a peer becomes uncertain cannot consume it", async (t) => {
  const f = await fixture(t);
  const exec = {
    agent: f.agent,
    name: "mcp__bb__wait_messages",
    callId: "waiting",
    arguments: { account: a, seen_position: 0 },
  };
  await f.hooks["tools/pre-execute"](exec, async () => {});
  await f.plan(a);
  await f.hooks["tools/post-execute"](
    exec,
    {
      value: { structuredContent: { items: [item(a)] } },
    },
    async () => ({ kind: "accept" }),
  );
  assert.equal(f.bridge.waiters.size, 0);
  assert.equal(f.bridge.journal.list().length, 0);
  f.facts.push({
    type: "assistant/message",
    data: {
      message: { content: [{ type: "tool-call", id: "query" }] },
    },
  });
  await f.hooks["tools/post-execute"](
    { ...exec, name: "mcp__bb__get_message", callId: "query" },
    {
      value: { structuredContent: { item: item(a) } },
    },
    async () => ({ kind: "accept" }),
  );
  assert.equal(f.bridge.journal.list().length, 0);
  assert.equal(
    f.calls.filter((c) => /confirm_presentation|ack_messages/.test(c.path))
      .length,
    0,
  );
});
