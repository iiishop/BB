import { randomBytes, randomUUID } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { resolve } from "node:path";
import { digest, readJson, writeJson, createJson, same } from "./store.js";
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
    if (!auth) throw new ClientFailure("unauthenticated", 401);
    if (!/^[1-9][0-9]{7}$/.test(auth.account) ||
        typeof auth.auth_generation !== "string" || !auth.auth_generation)
      throw new ClientFailure("local_contract_mismatch", 502);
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
    return auth;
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
    if (this.bindAttempt && !same(this.bindAttempt.expected_auth, auth))
      throw new ClientFailure("stale_identity");
    let binding;
    if (this.bindAttempt) {
      // Reconcile a lost CAS result before retrying the same revision.
      const attempt = this.bindAttempt;
      const observed = await this.raw("/v2/consumers/get", {
        expected_auth: auth, consumer_id: attempt.consumer_id,
      }, owner.key);
      if (!observed?.identity || !Number.isSafeInteger(observed.identity.binding_revision))
        throw new ClientFailure("local_contract_mismatch", 502);
      if (observed.identity.binding_revision !== attempt.expected_binding_revision) {
        if (observed.identity.binding_revision !== attempt.expected_binding_revision + 1 ||
            observed.session_id !== sessionId || observed.active !== true)
          throw new ClientFailure("stale_binding");
        binding = observed;
      }
    } else {
      const current = await this.raw(
        "/v2/consumers/create", {expected_auth: auth, session_id: sessionId}, owner.key,
      );
      if (!current?.identity?.consumer_id || !Number.isSafeInteger(current.identity.binding_revision))
        throw new ClientFailure("local_contract_mismatch", 502);
      this.bindAttempt = {
        expected_auth: auth, consumer_id: current.identity.consumer_id,
        expected_binding_revision: current.identity.binding_revision, session_id: sessionId,
      };
    }
    binding ??= await this.raw("/v2/consumers/bind", this.bindAttempt, owner.key);
    const expected = {
      ...auth, consumer_id: this.bindAttempt.consumer_id,
      binding_revision: this.bindAttempt.expected_binding_revision + 1,
    };
    if (!binding?.identity || !Object.entries(expected).every(([key, value]) => binding.identity[key] === value) ||
        binding.session_id !== sessionId || binding.active !== true)
      throw new ClientFailure("local_contract_mismatch", 502);
    this.stateFile ??= resolve(this.root, `binding-${randomUUID()}.json`);
    await writeJson(this.stateFile, {
      owner_key: owner.key,
      identity: expected,
      features: this.features,
    });
    this.identity = expected;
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
    const b = await this.raw(
      "/v2/consumers/get",
      { expected_auth: auth, consumer_id: this.identity.consumer_id },
      this.owner,
    );
    if (!b?.identity || typeof b.identity !== "object" || !Object.keys(this.identity).every(key => key in b.identity))
      throw new ClientFailure("local_contract_mismatch", 502);
    if (b.active !== true || !Object.entries(this.identity).every(([key, value]) => b.identity[key] === value))
      throw new ClientFailure("stale_binding");
  }
  async call(path, body = {}) {
    const reply = await this.raw(
      "/v2/" + path,
      { ...body, expected_identity: this.identity },
      this.owner,
    );
    if (!reply?.identity || typeof reply.identity !== "object" || !("result" in reply) ||
        !Object.keys(this.identity).every(key => key in reply.identity))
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
