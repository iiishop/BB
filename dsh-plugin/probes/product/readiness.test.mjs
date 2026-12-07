import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Client, ClientFailure } from "../../bundle/client.js";

test("the advertised readiness field delays binding through migration and contract drift", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-schema-preflight-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const auth = {account: "10000001", auth_generation: "generation"};
  const original = {...auth, consumer_id: "consumer", binding_revision: 1};
  const negotiation = {
    selected_version: 2, contract: "dea467-local-v2", owner_header: "X-BB-Consumer-Key",
    features: ["directory_refs", "feature_from_the_future", "server_readiness"],
  };
  const binding = {identity: {...original, binding_revision: 2}, session_id: "session", active: true};
  let status = {protocol_version: 2, auth};
  let lost = true, observed = {...binding, active: undefined};
  const requests = [];
  const client = new Client("http://127.0.0.1:9187", root);
  t.after(() => client.close());
  t.mock.method(client, "raw", async (path, body, owner) => {
    requests.push(path);
    switch (path) {
      case "/v2/protocol/negotiate":
        assert.deepEqual(body.supported_versions, [2]);
        assert.ok(body.want_features.includes("server_readiness"));
        return negotiation;
      case "/v2/status":
        assert.deepEqual(body, {include_server_readiness: true});
        return status;
      case "/v2/consumers/create":
        assert.ok(owner);
        assert.deepEqual(body, {expected_auth: auth, session_id: "session"});
        return {...binding, identity: original};
      case "/v2/consumers/bind":
        assert.deepEqual(body, {expected_auth: auth, consumer_id: "consumer", expected_binding_revision: 1, session_id: "session"});
        if (lost) {
          lost = false;
          throw new ClientFailure("upstream_timeout", 504);
        }
        assert.fail("must reconcile the lost CAS result");
        break;
      case "/v2/consumers/get":
        assert.deepEqual(body, {expected_auth: auth, consumer_id: "consumer"});
        return observed;
      default:
        assert.fail(path);
    }
  });
  await assert.rejects(client.bind("session"), {code: "invalid_server_readiness"});
  status = {...status, server_readiness: {
    bridge_contract_version: 1, current_schema_version: 31, expected_schema_version: 32,
    state: "migration_pending",
  }};
  await assert.rejects(client.bind("session"), {code: "migration_pending"});
  status.server_readiness = {...status.server_readiness, current_schema_version: 32,
    bridge_contract_version: 2, state: "ready"};
  await assert.rejects(client.bind("session"), {code: "server_contract_mismatch"});
  assert.ok(requests.every(path => !path.includes("/consumers/")));
  status.server_readiness.bridge_contract_version = 1;
  await assert.rejects(client.bind("session"), {code: "upstream_timeout"});
  await assert.rejects(client.bind("session"), {code: "local_contract_mismatch", status: 502});
  assert.equal(client.identity, undefined);
  assert.equal(client.stateFile, undefined);
  assert.equal(requests.filter(path => path === "/v2/consumers/bind").length, 1);
  observed = binding;
  await client.bind("session");
  assert.deepEqual(client.identity, binding.identity);
  assert.deepEqual(client.features, ["directory_refs", "server_readiness"]);
  assert.equal(client.ignoredFeatures, 1);
  assert.equal(requests.filter(path => path === "/v2/consumers/bind").length, 1);
});

test("legacy v2 can reject the feature request and still negotiate without readiness", async t => {
  const client = new Client("http://127.0.0.1:9187", ".");
  let rounds = 0;
  t.mock.method(client, "raw", async (path, body) => {
    assert.equal(path, "/v2/protocol/negotiate");
    if (++rounds === 1) throw new ClientFailure("validation_error", 422);
    assert.deepEqual(body, {supported_versions: [2]});
    return {selected_version: 2, contract: "dea467-local-v2", owner_header: "X-BB-Consumer-Key"};
  });
  await client.negotiate();
  assert.equal(rounds, 2);
  assert.deepEqual(client.features, []);
});

test("a response for a different consumer or revision remains a binding conflict", async t => {
  const client = new Client("http://127.0.0.1:9187", ".");
  const identity = {account: "10000001", auth_generation: "generation", consumer_id: "consumer", binding_revision: 2};
  client.identity = identity;
  let responseIdentity = {...identity, binding_revision: 3};
  let result = null;
  t.mock.method(client, "raw", async () => ({identity: responseIdentity, result}));
  await assert.rejects(client.call("chat/consumption"), {code: "local_contract_mismatch", status: 502});
  result = {consumed_through: 9};
  for (const invalid of ["2", null, 0, true, undefined]) {
    responseIdentity = {...identity, binding_revision: invalid};
    await assert.rejects(client.call("chat/consumption"), {code: "local_contract_mismatch", status: 502});
  }
  responseIdentity = {...identity, binding_revision: 3};
  await assert.rejects(client.call("chat/consumption"), {code: "stale_binding", status: 409});
  responseIdentity = {...identity, consumer_id: "another-consumer"};
  await assert.rejects(client.call("chat/consumption"), {code: "stale_binding", status: 409});
  responseIdentity = {...identity, auth_generation: "another-generation"};
  await assert.rejects(client.call("chat/consumption"), {code: "stale_identity", status: 409});
  responseIdentity = identity;
  assert.deepEqual(await client.call("chat/consumption"), result);
});

test("a lost CAS can retry its original revision once the previous inactive enrollment is verified", async t => {
  const root = await mkdtemp(join(tmpdir(), "bb-binding-reconcile-"));
  t.after(() => rm(root, {recursive: true, force: true}));
  const auth = {account: "10000001", auth_generation: "current"};
  const previous = {
    identity: {...auth, auth_generation: "logged-out", consumer_id: "consumer", binding_revision: 1},
    session_id: "previous", active: false,
  };
  const next = {
    identity: {...auth, consumer_id: "consumer", binding_revision: 2},
    session_id: "session", active: true,
  };
  const client = new Client("http://127.0.0.1:9187", root);
  t.after(() => client.close());
  const cas = [];
  let observed = {...previous, active: "false"};
  t.mock.method(client, "raw", async (path, body) => {
    switch (path) {
      case "/v2/protocol/negotiate":
        return {selected_version: 2, contract: "dea467-local-v2", owner_header: "X-BB-Consumer-Key"};
      case "/v2/status":
        return {protocol_version: 2, auth};
      case "/v2/consumers/create":
        assert.equal(body.session_id, "session");
        return previous;
      case "/v2/consumers/bind":
        cas.push(body);
        if (cas.length === 1) throw new ClientFailure("upstream_timeout", 504);
        return {...next, session_id: null};
      case "/v2/consumers/get":
        assert.deepEqual(body, {expected_auth: auth, consumer_id: "consumer"});
        return observed;
      default:
        assert.fail(path);
    }
  });
  await assert.rejects(client.bind("session"), {code: "upstream_timeout", status: 504});
  await assert.rejects(client.bind("session"), {code: "local_contract_mismatch", status: 502});
  assert.equal(cas.length, 1);
  observed = previous;
  await assert.rejects(client.bind("session"), {code: "local_contract_mismatch", status: 502});
  const expectedCas = {expected_auth: auth, consumer_id: "consumer",
    expected_binding_revision: 1, session_id: "session"};
  assert.deepEqual(cas, [expectedCas, expectedCas]);
  assert.equal(client.identity, undefined);
  observed = next;
  assert.deepEqual(await client.bind("session"), next.identity);
  assert.equal(cas.length, 2);
});

test("a well-formed lookup for a different session, consumer or revision cannot validate the binding", async t => {
  const client = new Client("http://127.0.0.1:9187", ".");
  const auth = {account: "10000001", auth_generation: "generation"};
  const identity = {...auth, consumer_id: "consumer", binding_revision: 2};
  client.identity = identity;
  client.sessionId = "session";
  let response;
  t.mock.method(client, "raw", async path => {
    if (path === "/v2/status") return {protocol_version: 2, auth};
    assert.equal(path, "/v2/consumers/get");
    return response;
  });
  const binding = {identity, session_id: "session", active: true};
  for (const value of [
    {...binding, session_id: "other-session"},
    {...binding, identity: {...identity, consumer_id: "other-consumer"}},
    {...binding, identity: {...identity, binding_revision: 3}},
  ]) {
    response = value;
    await assert.rejects(client.check(), {code: "stale_binding", status: 409});
  }
  response = binding;
  await client.check();
});
