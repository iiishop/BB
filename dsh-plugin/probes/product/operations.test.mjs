import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Operations } from "../../bundle/operations.js";
import { digest } from "../../bundle/store.js";

async function fixture(t, error, kind = "send") {
  const root = await mkdtemp(join(tmpdir(), "bb-operations-"));
  t.after(() => rm(root, { recursive: true, force: true }));
  const calls = [];
  const client = {
    identity: {
      account: "10000001",
      consumer_id: "owner",
      binding_revision: 1,
    },
    check: async () => {},
    call: async (path, args) => {
      calls.push({ path, args });
      throw error;
    },
  };
  const operations = new Operations(client, root);
  await operations.open();
  const exec = {
    agent: {
      session: {
        id: "session",
        header: { createdAt: 1 },
        snapshotEvents: () => [],
      },
    },
    callId: "call",
    name: "mcp__bb__send_message",
    arguments: {
      operation_id: "stable-id",
      target_account: "10000002",
      content: [],
    },
  };
  const row = await operations.prepare(exec);
  if (kind === "download")
    await operations.put({ ...row, kind, task_id: "task" });
  return { root, client, operations, row, exec, calls };
}

test("404 terminates a missing send durably without releasing its logical ID", async (t) => {
  const f = await fixture(t, { status: 404, code: "not_found" });
  await f.operations.reconcile();
  assert.equal(f.operations.status()[0].state, "failed_absent");
  assert.equal(f.operations.uncertain(), false);
  const reopened = new Operations(f.client, f.root);
  await reopened.open();
  assert.equal(reopened.status()[0].state, "failed_absent");
  await assert.rejects(reopened.prepare(f.exec), /do not redispatch/);
  await assert.rejects(
    reopened.prepare({ ...f.exec, callId: "new-call" }),
    /already planned/,
  );
  await assert.rejects(
    reopened.prepare({
      ...f.exec,
      arguments: { ...f.exec.arguments, content: ["changed"] },
    }),
    /plan changed/,
  );
  assert.ok(
    f.calls.every(
      ({ path, args }) =>
        path === "operations/get" && args.operation_id === "stable-id",
    ),
  );
  assert.equal(
    reopened.rows.get(f.row.key).payloadDigest,
    digest([f.exec.name, f.exec.arguments]),
  );
});

for (const [name, error] of [
  ["network", new TypeError("fetch failed")],
  ["timeout", new DOMException("deadline", "TimeoutError")],
  ["500", { status: 500 }],
  ["502", { status: 502 }],
  ["503", { status: 503 }],
  ["504", { status: 504 }],
])
  test(`${name} remains uncertain and reconciliation continues`, async (t) => {
    const f = await fixture(t, error);
    await f.operations.reconcile();
    assert.equal(f.operations.status()[0].state, "uncertain");
    assert.equal(f.operations.uncertain(), true);
    const reopened = new Operations(f.client, f.root);
    await reopened.open();
    assert.equal(reopened.status()[0].state, "uncertain");
  });

for (const error of [
  { status: 401 },
  { status: 409, code: "stale_binding" },
  { status: 409, code: "stale_identity" },
  { status: 422 },
])
  test(`identity/schema failure ${error.status} ${error.code} still fences`, async (t) => {
    const f = await fixture(t, error);
    await assert.rejects(f.operations.reconcile(), (e) => e === error);
    assert.equal(f.operations.status()[0].state, "dispatching");
  });

test("download 404 is not evidence that a send is absent", async (t) => {
  const f = await fixture(t, { status: 404, code: "not_found" }, "download");
  await f.operations.reconcile();
  assert.equal(f.operations.status()[0].state, "uncertain");
});

for (const state of ["succeeded", "failed", "failed_absent"])
  test(`reconciliation outages do not reopen terminal ${state}`, async (t) => {
    const f = await fixture(t, { status: 503 });
    await f.operations.put({ ...f.row, state });
    await f.operations.reconcile();
    assert.equal(f.operations.status()[0].state, state);
  });

test("new send scope includes its source peers and survives cold open", async (t) => {
  const f = await fixture(t, { status: 503 });
  const exec = {
    ...f.exec,
    callId: "second",
    arguments: { ...f.exec.arguments, operation_id: "second-id" },
  };
  await f.operations.prepare(exec, ["10000003"]);
  const reopened = new Operations(f.client, f.root);
  await reopened.open();
  assert.equal(reopened.blocks("10000002"), true);
  assert.equal(reopened.blocks("10000003"), true);
  assert.equal(reopened.blocks("10000004"), false);
});

test("Space plans reconcile through scoped Space receipts after restart, never redispatch", async (t) => {
  const f = await fixture(t, {status:404});
  const exec = {...f.exec, callId:"space-call", name:"mcp__bb__space_publish_draft", arguments:{draft_id:"draft",expected_version:1}};
  const plan = await f.operations.prepare(exec);
  assert.equal(plan.kind,"space");
  assert.match(plan.operation_id,/^bb-[a-f0-9]{64}$/);
  const paths=[];
  f.client.call=async(path,args)=>{
    paths.push(path);
    return {operation_id:args.operation_id,status:"succeeded",action:"publish_draft",resource_id:"post"};
  };
  const reopened=new Operations(f.client,f.root);
  await reopened.open();
  await reopened.query(reopened.rows.get(plan.key));
  assert.equal(reopened.rows.get(plan.key).state,"succeeded");
  await assert.rejects(reopened.prepare(exec),/do not redispatch/);
  assert.deepEqual(paths,["space/get_operation","space/get_operation"]);
});

test("voice action recovery reads the original peer and ID without redispatch", async (t) => {
  const f = await fixture(t, new TypeError("lost response"));
  f.client.identity.auth_generation = "generation-one";
  const peer = {instance_id: "1".repeat(64), user_id: "2".repeat(32)};
  const exec = {
    ...f.exec, callId: "voice-control", name: "mcp__bb__control_voice_call",
    arguments: {peer, call_id: "a".repeat(32), action: "accept"},
  };
  const plan = await f.operations.prepare(exec, ["10000003"]);
  await f.operations.query(plan);
  assert.equal(f.operations.rows.get(plan.key).state, "uncertain");
  assert.equal(f.operations.blocks("10000003"), false);

  const reopened = new Operations(f.client, f.root);
  await reopened.open();
  f.client.call = async (path, args) => {
    f.calls.push({path, args});
    return {operation_id: args.operation_id, call: {call_id: exec.arguments.call_id}};
  };
  await assert.rejects(reopened.prepare(exec), /do not redispatch/);
  assert.equal(reopened.rows.get(plan.key).state, "succeeded");
  f.client.identity.auth_generation = "generation-two";
  await reopened.query(reopened.rows.get(plan.key));
  assert.deepEqual(f.calls, [0, 1].map(() => ({
    path: "calls/operation", args: {peer, operation_id: plan.operation_id},
  })));
});

test("a corrupt newer operation snapshot expires locally and cannot dispatch its old intent again", async t => {
  const f = await fixture(t, new Error("unexpected request"));
  const { writeFile, readFile } = await import("node:fs/promises");
  const damaged = join(f.operations.root, `2-${f.row.key}.json`);
  await writeFile(damaged, "{");
  const second = {...f.exec, callId: "second", arguments: {...f.exec.arguments, operation_id: "separate"}};
  await f.operations.prepare(second);
  const reopened = new Operations(f.client, f.root);
  await reopened.open();
  assert.equal(reopened.unreadable.size, 1);
  await assert.rejects(reopened.prepare(f.exec), {code: "operation_journal_row_expired"});
  await assert.rejects(reopened.prepare({...f.exec, callId: "another"}), {code: "operation_journal_row_expired"});
  f.client.call = async (path, body) => {
    assert.equal(path, "operations/get");
    assert.equal(body.operation_id, "separate");
    return {status: "succeeded"};
  };
  await reopened.reconcile();
  assert.deepEqual(reopened.status(), [{operation_id: "separate", state: "succeeded"}]);
  assert.equal(await readFile(damaged, "utf8"), "{");
});
