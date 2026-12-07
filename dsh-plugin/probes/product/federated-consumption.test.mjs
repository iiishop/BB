// Shared-wire state-machine doubles. The installed stock-host probe is separate.
import assert from "node:assert/strict";
import {mkdtemp, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {test} from "node:test";
import {Bridge} from "../../bundle/bridge.js";
import {ClientFailure} from "../../bundle/client.js";

const identity = {account: "10000001", auth_generation: "g", consumer_id: "c", binding_revision: 1};
const sameGroup = {type: "group", id: "group:" + "1".repeat(32)};
const first = {instance_id: "b".repeat(64), group_id: sameGroup.id};
const second = {instance_id: "c".repeat(64), group_id: sameGroup.id};
const item = {
  message: {id: "same-message", position: 1, conversation: sameGroup, sender_account: "10000002"},
  blocks: [],
  presentation: {receipt_id: "receipt", content_digest: "digest"},
};

test("same-number streams settle independently across host restart and group rejoin", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-federated-consumption-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const memberships = new Map([[first.instance_id, 1], [second.instance_id, 1]]);
  const watermarks = new Map(), calls = [], events = [];
  const client = {
    identity, features: ["federation_events", "directory_refs"], check: async () => {},
    async call(path, body) {
      calls.push([path, body]);
      if (path === "chat/confirm_presentation") return {};
      assert.ok(body.target_ref, "settlement uses the full authorized group Ref");
      const {instance_id} = body.target_ref;
      const membership_revision = memberships.get(instance_id);
      if (membership_revision === undefined) throw new ClientFailure("not_found", 404);
      const key = instance_id + ":" + membership_revision;
      if (path === "chat/ack_messages") watermarks.set(key, body.through_position);
      else assert.equal(path, "chat/consumption");
      return {
        consumed_through: watermarks.get(key) ?? 0,
        consumption_key: {
          identity: this.identity, home_instance_id: "a".repeat(64),
          conversation: sameGroup, target_ref: body.target_ref, membership_revision,
        },
      };
    },
  };
  const agent = {session: {id: "s", header: {createdAt: 1}, snapshotEvents: () => events}};
  const open = async () => {
    const bridge = new Bridge({sessions: {flush: async () => true}}, agent, client, root);
    await bridge.journal.open();
    return bridge;
  };
  const presented = async (bridge, row, turn) => {
    const nativeId = "native-" + turn;
    events.push({type: "user/message", data: {id: nativeId}}, {
      type: "turn/end", data: {turn, reason: {kind: "completed"}},
    });
    return bridge.journal.put({...row, nativeId, turn, state: "presented", requestDigest: "a".repeat(64)});
  };
  let bridge = await open();
  const a = await bridge.claim(item, {callId: "call-a", targetRef: first});
  const b = await bridge.claim(item, {callId: "call-b", targetRef: second});
  assert.notEqual(a.key, b.key);
  await bridge.settle(await presented(bridge, a, 1));
  const pending = await presented(bridge, b, 2);
  assert.deepEqual([...watermarks], [[first.instance_id + ":1", 1]]);
  memberships.set(second.instance_id, 2);
  client.identity = {...identity, binding_revision: 2};
  bridge = await open();
  await bridge.settle(pending);
  assert.equal(bridge.journal.get(b.key).settlement, "conversation_access_changed");
  assert.equal(watermarks.size, 1);
  assert.equal(await bridge.claim(item, {callId: "replay-a", targetRef: first}), undefined);
  const rejoined = await bridge.claim(item, {callId: "now-b", targetRef: second});
  assert.notEqual(rejoined.key, b.key);
  await bridge.settle(await presented(bridge, rejoined, 3));
  assert.deepEqual([...watermarks], [[first.instance_id + ":1", 1], [second.instance_id + ":2", 1]]);
  assert.equal(calls.filter(([path]) => path === "chat/confirm_presentation").length, 2);
});

test("federated Space success is durable and a lost reply never falls through to a legacy operation lookup", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-federated-operation-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const client = {identity, check: async () => {}, call: async () => {
    assert.fail("no legacy operation lookup");
  }};
  const session = {id: "s", header: {createdAt: 1}, snapshotEvents: () => []};
  const open = async () => {
    const {operations} = new Bridge({}, {session}, client, root);
    await operations.open();
    return operations;
  };
  let operations = await open();
  const tool = {name: "mcp__bb__space_federated_repost", agent: {session}};
  const sent = await operations.prepare({...tool, callId: "sent", arguments: {operation_id: "sent"}});
  await operations.query(sent, {post: {}}, {isError: false});
  const unknown = await operations.prepare({...tool, callId: "unknown", arguments: {operation_id: "unknown"}});
  operations = await open();
  await operations.reconcile();
  assert.equal(operations.rows.get(sent.key).state, "succeeded");
  assert.equal(operations.rows.get(unknown.key).state, "uncertain");
  await assert.rejects(operations.prepare({...tool, callId: "unknown", arguments: {operation_id: "unknown"}}),
    /do not redispatch/);
});

test("keyless lookups keep their explicit Ref and reject a present but malformed scope", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-keyless-ref-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const turn = 1;
  const events = [
    {type: "user/message", data: {id: "native"}},
    {type: "turn/end", data: {turn, reason: {kind: "completed"}}},
  ];
  const reads = [];
  let result = {consumed_through: 0};
  const client = {
    identity, features: ["federation_events"], check: async () => {},
    async call(path, body) {
      if (path === "chat/confirm_presentation") return {};
      assert.deepEqual(body.target_ref, first);
      reads.push(path);
      return result;
    },
  };
  const agent = {session: {id: "s", header: {createdAt: 1}, snapshotEvents: () => events}};
  const bridge = new Bridge({sessions: {flush: async () => true}}, agent, client, root);
  await bridge.journal.open();
  const row = await bridge.claim(item, {callId: "query", targetRef: first});
  assert.deepEqual(row.keylessRef, first);
  const presented = await bridge.journal.put({
    ...row, nativeId: "native", turn, state: "presented", requestDigest: "a".repeat(64),
  });
  await bridge.settle(presented);
  assert.deepEqual(reads, ["chat/consumption", "chat/consumption", "chat/ack_messages"]);
  assert.equal(bridge.journal.get(row.key).state, "completed");

  result = {consumed_through: 0, consumption_key: {membership_revision: 1}};
  await assert.rejects(bridge.consumption({target_ref: first}), {code: "invalid_consumption_scope"});
});
