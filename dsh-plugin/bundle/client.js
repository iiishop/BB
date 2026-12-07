import { randomBytes, randomUUID } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { resolve } from "node:path";
import { digest, readJson, writeJson, createJson, same, record, positiveInt } from "./store.js";
export class ClientFailure extends Error {
  constructor(code, status = 409) {
    super(code);
    this.code = code;
    this.status = status;
  }
}
const readinessFeature = "server_readiness";
const requestedFeatures = [
  "directory_refs", "space_federation", "group_media_resume", "federation_events",
  readinessFeature,
];
const readinessStates = new Set([
  "ready", "migration_pending", "migration_in_progress", "schema_version_ahead",
  "storage_busy", "storage_unavailable",
]);
const isBootstrap = path => path === "/v2/status" ||
  path === "/v2/protocol/negotiate" || path.startsWith("/v2/consumers/");
const version = (value) => Number.isSafeInteger(value) && value >= 0;

const opaque = value => typeof value === "string" && value.length > 0 &&
  value.length <= 200 && !/[^A-Za-z0-9_-]/.test(value);

function validAuth(auth) {
  return record(auth) && typeof auth.account === "string" && auth.account.length === 8 &&
    /^[1-9][0-9]{7}$/.test(auth.account) && opaque(auth.auth_generation);
}

function validIdentity(identity) {
  return validAuth(identity) && opaque(identity.consumer_id) &&
    positiveInt(identity.binding_revision);
}

function parseBinding(binding) {
  if (!record(binding) || !validIdentity(binding.identity) ||
      !opaque(binding.session_id) || typeof binding.active !== "boolean")
    throw new ClientFailure("local_contract_mismatch", 502);
  const {account, auth_generation, consumer_id, binding_revision} = binding.identity;
  return {
    identity: {account, auth_generation, consumer_id, binding_revision},
    session_id: binding.session_id, active: binding.active,
  };
}

function assertBinding(binding, expectedIdentity, sessionId, active = true) {
  if (binding.active !== active || binding.session_id !== sessionId ||
      !Object.entries(expectedIdentity).every(([key, value]) => binding.identity[key] === value))
    throw new ClientFailure("stale_binding");
}

export const federationOptions = (client, feature = "federation_events") =>
  client.features?.includes(feature) ? {federation: true} : {};

export class Client {
  constructor(origin, root) {
    const u = new URL(origin);
    if (
      u.protocol !== "http:" ||
      u.hostname !== "127.0.0.1" ||
      u.username ||
      u.password ||
      u.pathname !== "/" ||
      u.search ||
      u.hash
    )
      throw new Error("Client URL must be a loopback HTTP origin");
    this.origin = u.origin;
    this.root = resolve(root);
    this.abort = new AbortController();
  }
  async raw(path, body, owner) {
    const r = await fetch(this.origin + path, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        ...(owner ? { "X-BB-Consumer-Key": owner } : {}),
      },
      body: JSON.stringify(body),
      redirect: "error",
      signal: AbortSignal.any([this.abort.signal, AbortSignal.timeout(isBootstrap(path) ? 10_000 : 135_000)]),
    });
    let value;
    try {
      value = await r.json();
    } catch {
      throw new ClientFailure("invalid_response", 502);
    }
    if (!r.ok)
      throw new ClientFailure(
        value?.error?.code ?? `client_http_${r.status}`,
        r.status,
      );
    return value;
  }
  async negotiate() {
    const versions = {supported_versions: [2]};
    let negotiation;
    try {
      negotiation = await this.raw("/v2/protocol/negotiate", {
        ...versions,
        want_features: requestedFeatures,
      });
    } catch (error) {
      if (error.status !== 422 || error.code !== "validation_error") throw error;
      negotiation = await this.raw("/v2/protocol/negotiate", versions);
    }
    if (negotiation?.selected_version !== 2)
      throw new ClientFailure("unsupported_version", 426);
    if (negotiation.contract !== "dea467-local-v2" ||
        negotiation.owner_header !== "X-BB-Consumer-Key" ||
        (negotiation.features !== undefined && !Array.isArray(negotiation.features)))
      throw new ClientFailure("local_contract_mismatch", 502);
    const offered = negotiation.features ?? [];
    this.features = requestedFeatures.filter(feature => offered.includes(feature));
    this.ignoredFeatures = offered.length - offered.filter(feature => this.features.includes(feature)).length;
  }
  async status(includeReadiness) {
    const inspect = includeReadiness && this.features.includes(readinessFeature);
    if (inspect) this.serverReadiness = undefined;
    const status = await this.raw("/v2/status", inspect ? {include_server_readiness: true} : {});
    if (status?.protocol_version !== 2)
      throw new ClientFailure("local_contract_mismatch", 502);
    const {auth, server_readiness: readiness} = status;
    if (auth === null) throw new ClientFailure("unauthenticated", 401);
    if (!validAuth(auth)) throw new ClientFailure("local_contract_mismatch", 502);
    if (inspect) {
      if (readiness === null) this.serverReadiness = null;
      else {
        const current = readiness?.current_schema_version;
        const expected = readiness?.expected_schema_version;
        const contract = readiness?.bridge_contract_version;
        const state = readiness?.state;
        if (!version(contract) || contract < 1)
          throw new ClientFailure("invalid_server_readiness", 502);
        if (contract !== 1) {
          this.serverReadiness = {bridge_contract_version: contract};
          throw new ClientFailure("server_contract_mismatch", 503);
        }
        if (!version(expected) || (current !== null && !version(current)) || !readinessStates.has(state) ||
            (state === "ready" && current !== expected) ||
            (state === "migration_pending" && !(version(current) && current < expected)) ||
            (state === "schema_version_ahead" && !(version(current) && current > expected)))
          throw new ClientFailure("invalid_server_readiness", 502);
        this.serverReadiness = {
          bridge_contract_version: contract, current_schema_version: current,
          expected_schema_version: expected, state,
        };
        if (state !== "ready") throw new ClientFailure(state, 503);
      }
    }
    return {account: auth.account, auth_generation: auth.auth_generation};
  }
  async bind(sessionId) {
    await this.negotiate();
    const auth = await this.status(true);
    await mkdir(this.root, { recursive: true, mode: 0o700 });
    // A native conversation is never relabelled as another BB account.
    const sessionOwner = await createJson(
      resolve(this.root, `session-${digest(sessionId)}.json`),
      { account: auth.account },
    );
    if (sessionOwner.account !== auth.account)
      throw new ClientFailure("session_identity_mismatch");
    const path = resolve(this.root, `owner-${digest(auth.account)}.json`);
    let owner = await readJson(path);
    if (!owner) {
      owner = await createJson(path, {
        key: randomBytes(32).toString("base64url"),
      });
    }
    const pending = this.bindAttempt;
    if (!pending) {
      const previous = parseBinding(await this.raw(
        "/v2/consumers/create", {expected_auth: auth, session_id: sessionId}, owner.key,
      ));
      if (previous.identity.account !== auth.account)
        throw new ClientFailure("stale_binding");
      this.bindAttempt = {
        previous,
        request: {
          expected_auth: auth, consumer_id: previous.identity.consumer_id,
          expected_binding_revision: previous.identity.binding_revision, session_id: sessionId,
        },
      };
    } else if (!same(pending.request.expected_auth, auth)) {
      throw new ClientFailure("stale_identity");
    }
    const {request, previous} = this.bindAttempt;
    const expected = {
      ...auth, consumer_id: request.consumer_id,
      binding_revision: request.expected_binding_revision + 1,
    };
    let binding;
    if (pending) {
      // Only the unchanged pre-CAS snapshot permits a second attempt.
      const observed = parseBinding(await this.raw("/v2/consumers/get", {
        expected_auth: auth, consumer_id: request.consumer_id,
      }, owner.key));
      if (observed.identity.binding_revision === request.expected_binding_revision) {
        assertBinding(observed, previous.identity, previous.session_id, previous.active);
      } else {
        assertBinding(observed, expected, sessionId);
        binding = observed;
      }
    }
    binding ??= parseBinding(await this.raw("/v2/consumers/bind", request, owner.key));
    assertBinding(binding, expected, sessionId);
    this.stateFile ??= resolve(this.root, `binding-${randomUUID()}.json`);
    await writeJson(this.stateFile, {
      owner_key: owner.key,
      identity: expected,
      features: this.features,
    });
    this.identity = expected;
    this.sessionId = sessionId;
    this.owner = owner.key;
    this.bindAttempt = undefined;
    return this.identity;
  }
  async check({readiness = false} = {}) {
    if (!this.identity || this.abort.signal.aborted)
      throw new ClientFailure("stale_identity");
    if (!readiness && this.readinessError) throw this.readinessError;
    let auth;
    try {
      auth = await this.status(readiness);
      if (readiness) this.readinessError = undefined;
    } catch (error) {
      if (readiness) this.readinessError = error;
      throw error;
    }
    if (
      !auth ||
      auth.account !== this.identity.account ||
      auth.auth_generation !== this.identity.auth_generation
    )
      throw new ClientFailure("stale_identity");
    const binding = parseBinding(await this.raw(
      "/v2/consumers/get",
      { expected_auth: auth, consumer_id: this.identity.consumer_id },
      this.owner,
    ));
    assertBinding(binding, this.identity, this.sessionId);
  }
  async call(path, body = {}) {
    const reply = await this.raw(
      "/v2/" + path,
      { ...body, expected_identity: this.identity },
      this.owner,
    );
    if (!record(reply) || !validIdentity(reply.identity) || !record(reply.result))
      throw new ClientFailure("local_contract_mismatch", 502);
    if (reply.identity.account !== this.identity.account ||
        reply.identity.auth_generation !== this.identity.auth_generation)
      throw new ClientFailure("stale_identity");
    if (reply.identity.consumer_id !== this.identity.consumer_id ||
        reply.identity.binding_revision !== this.identity.binding_revision)
      throw new ClientFailure("stale_binding");
    return reply.result;
  }
  close() {
    this.abort.abort();
  }
}
