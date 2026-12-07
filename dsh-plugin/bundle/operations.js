import { resolve } from "node:path";
import { digest, hexDigest, nonempty, openRows, writeJson } from "./store.js";
import { ClientFailure, federationOptions } from "./client.js";
import { legacyPeer, refKey } from "./conversation.js";
const operationStates = new Set([
  "dispatching", "pending", "running", "uncertain", "succeeded", "failed", "failed_absent",
]);
// Dispatch metadata, never a second message/result database. Client operations
// remain authoritative. A replacement queries every persisted operation, never sends.
export class Operations {
  constructor(client, root) {
    this.client = client;
    this.root = resolve(
      root,
      "operations",
      digest([client.identity.account, client.identity.consumer_id]),
    );
    this.rows = new Map();
    this.unreadable = new Set();
    this.unreadableOperationIds = new Set();
  }
  async open() {
    await openRows(this.root, (row) => {
      if (row.version !== 1 || !nonempty(row.operation_id) ||
          !nonempty(row.session) || !hexDigest(row.payloadDigest) || !operationStates.has(row.state) ||
          (row.kind === "voice" && (!row.callPeer || !nonempty(row.authGeneration) || !nonempty(row.voiceCallId))) ||
          (row.kind !== undefined && !["voice", "download", "send", "space", "federated_space"].includes(row.kind)) ||
          (row.sourcePeers !== undefined && !Array.isArray(row.sourcePeers))) return false;
      this.unreadable.delete(row.key);
      this.rows.set(row.key, row);
      return true;
    }, (key, row) => {
      const previous = this.rows.get(key);
      this.rows.delete(key);
      this.unreadable.add(key);
      // Preserve both the deterministic intent key and any recoverable explicit ID.
      for (const id of [previous?.operation_id, row?.operation_id])
        if (nonempty(id)) this.unreadableOperationIds.add(id);
    });
  }
  async put(row) {
    const value = {
      ...row,
      version: 1,
      revision: this.client.identity.binding_revision,
    };
    await writeJson(
      resolve(this.root, `${value.revision}-${value.key}.json`),
      value,
    );
    this.rows.set(value.key, value);
    return value;
  }
  async query(row, result, {isError} = {}) {
    if (row.kind === "federated_space") {
      // Wave 2 federation mutations return a receipt directly. Their operation
      // store is separate from the legacy /v2/space/get_operation lookup.
      if (result && isError === false)
        await this.put({...row, state: "succeeded"});
      else if (isError && [401, 403, 404, 422].includes(result?.status))
        await this.put({...row, state: "failed"});
      else if (this.unresolved(row))
        await this.put({...row, state: "uncertain"});
      return null;
    }
    try {
      let fact;
      if (row.kind === "voice") {
        // These receipts belong to the original authenticated device session.
        if (row.authGeneration !== this.client.identity.auth_generation) return null;
        fact = await this.client.call("calls/operation", {
          peer: row.callPeer,
          operation_id: row.operation_id,
        });
        if (
          fact.operation_id !== row.operation_id ||
          fact.call?.call_id !== row.voiceCallId
        )
          throw new Error("Voice operation identity mismatch");
        await this.put({ ...row, state: "succeeded" });
        return fact;
      }
      if (row.kind === "download") {
        let taskId = row.task_id ?? result?.task_id;
        if (!taskId) {
          // A lost start response is reconciled from client-owned events, never
          // by issuing start again or inventing a new operation ID.
          let after_cursor = 0;
          for (;;) {
            const page = await this.client.call("events/read", {
              after_cursor,
              limit: 100,
              ...federationOptions(this.client),
            });
            const event = page.items
              .map((entry) => entry.event)
              .find(
                (e) =>
                  e.type.startsWith("download.") &&
                  e.operation_id === row.operation_id &&
                  e.origin_identity.account === this.client.identity.account &&
                  e.origin_identity.consumer_id ===
                    this.client.identity.consumer_id,
              );
            if (event) {
              taskId = event.task_id;
              break;
            }
            if (!page.has_more) break;
            if (page.next_cursor <= after_cursor) throw new Error("BB event cursor did not advance");
            after_cursor = page.next_cursor;
          }
        }
        if (!taskId) {
          await this.put({ ...row, state: "uncertain" });
          return null;
        }
        fact = await this.client.call("downloads/get", { task_id: taskId });
        if (
          fact.operation_id !== row.operation_id ||
          fact.origin_identity.account !== this.client.identity.account ||
          fact.origin_identity.consumer_id !== this.client.identity.consumer_id
        )
          throw new Error("Download operation identity mismatch");
        row = { ...row, task_id: fact.task_id };
      } else {
        fact = await this.client.call(row.kind === "space" ? "space/get_operation" : "operations/get", {
          operation_id: row.operation_id,
        });
      }
      if (!operationStates.has(fact?.status))
        throw new ClientFailure("invalid_operation_status", 502);
      await this.put({ ...row, state: fact.status });
      return fact;
    } catch (error) {
      // Only an authoritative send lookup can terminate as locally absent.
      // This is not proof of remote failure and never permits redispatch.
      const absent = error.status === 404 &&
        (row.kind === "voice" ? error.code === "call_operation_not_found" : row.kind !== "download");
      if (
        error.code === "invalid_operation_status" ||
        (!absent &&
        error.status !== 404 &&
        !(error.status >= 500 && error.status <= 599) &&
        !(error instanceof TypeError) &&
        error.name !== "TimeoutError")
      )
        throw error;
      if (this.unresolved(row))
        await this.put({
          ...row,
          state: absent ? "failed_absent" : "uncertain",
        });
      return null;
    }
  }
  async prepare(exec, sourcePeers = [], targetRef) {
    const origin = exec.agent.session
      .snapshotEvents()
      .findLast(
        (e) =>
          e.type === "assistant/message" &&
          e.data.message.content.some(
            (b) => b.type === "tool-call" && b.id === exec.callId,
          ),
      );
    const ordinal = origin?.data.message.content.findIndex(
      (b) => b.type === "tool-call" && b.id === exec.callId,
    );
    const key = digest([
        exec.agent.session.id,
        origin?.data.message.id ?? "manual",
        ordinal ?? exec.callId,
      ]),
      payloadDigest = digest([exec.name, exec.arguments]);
    if (this.unreadable.has(key) || this.unreadableOperationIds.has(exec.arguments.operation_id))
      throw new ClientFailure("operation_journal_row_expired");
    const existing = this.rows.get(key);
    if (existing) {
      if (existing.payloadDigest !== payloadDigest)
        throw new Error("Operation plan changed");
      await this.query(existing);
      throw new Error(
        "Recovered operation: query its original operation_id; do not redispatch",
      );
    }
    if (
      [...this.rows.values()].some(
        (r) => r.operation_id === exec.arguments.operation_id,
      )
    )
      throw new Error("Operation ID already planned: query it");
    const operation_id = exec.arguments.operation_id ?? "bb-" + key;
    const voice = exec.name === "mcp__bb__control_voice_call";
    const row = await this.put({
      key,
      operation_id,
      session: exec.agent.session.id,
      sessionCreatedAt: exec.agent.session.header.createdAt,
      kind: voice ? "voice"
        : exec.name.startsWith("mcp__bb__space_federated_") ? "federated_space"
        : exec.name.startsWith("mcp__bb__space_") ? "space"
        : exec.name === "mcp__bb__start_download" ? "download" : "send",
      ...(voice ? {
        callPeer: exec.arguments.peer,
        voiceCallId: exec.arguments.call_id,
        authGeneration: this.client.identity.auth_generation,
      } : {}),
      peer: legacyPeer(exec.arguments, this.client.identity.account),
      targetRef: refKey(targetRef ?? exec.arguments.target_ref),
      conversation: exec.arguments.conversation?.id ?? exec.arguments.source_ref?.conversation?.id,
      sourcePeers: voice ? [] : [...new Set(sourcePeers)],
      payloadDigest,
      state: "dispatching",
    });
    // Persist dispatch intent before validating the currently owned revision.
    await this.client.check();
    return row;
  }
  async reconcile() {
    for (const row of this.rows.values()) await this.query(row);
  }
  status() {
    return [...this.rows.values()].map(({ operation_id, state }) => ({
      operation_id,
      state,
    }));
  }
  uncertain() {
    return [...this.rows.values()].some((r) => this.unresolved(r));
  }
  unresolved(row) {
    return !["succeeded", "failed", "failed_absent"].includes(row.state);
  }
  blocks(peer, { settlement = false, scope } = {}) {
    return [...this.rows.values()].some(
      (row) =>
        this.unresolved(row) &&
        (row.peer === peer || (row.targetRef && row.targetRef === peer) ||
          (scope && (row.targetRef
            ? row.targetRef === refKey(scope.target_ref)
            : row.conversation === scope.conversation.id ||
              (scope.target_ref.instance_id === scope.home_instance_id &&
                row.peer === legacyPeer({conversation: scope.conversation}, this.client.identity.account)))) ||
          row.sourcePeers?.includes(peer) ||
          // Pre-DEA-470 records have no peer metadata. They cannot freeze input
          // globally, but no consumption is safe until their scope/result is known.
          (settlement && !row.peer && row.sourcePeers === undefined)),
    );
  }
}
