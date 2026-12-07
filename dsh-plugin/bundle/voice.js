import { digest } from "./store.js";

const accountPattern = /^[1-9][0-9]{7}$/;
const crossServer = /^dm:[a-f0-9]{64}$/;

function matchesPeer(event, account, peer) {
  const id = event.conversation?.id;
  if (event.conversation?.type !== "direct" || typeof id !== "string") return false;
  if (crossServer.test(id)) return event.peer_account === null && !peer;
  if (!accountPattern.test(event.peer_account) || event.peer_account === account) return false;
  return id === "dm:" + [account, event.peer_account].sort().join(":") &&
    (!peer || event.peer_account === peer);
}

export class VoiceEvents {
  constructor(bridge) {
    this.bridge = bridge;
  }

  async read(after_cursor, peer, extra = {}) {
    const base = { after_cursor, limit: 100, ...extra };
    const {client} = this.bridge;
    try {
      return await client.call("events/read", {
        ...base,
        include_calls: true,
        ...(peer ? { peer_account: peer } : {}),
      });
    } catch (error) {
      // Deployed v2 clients reject the opt-in fields before handling the request.
      if (error.status !== 422 || error.code !== "validation_error") throw error;
      const page = await client.call("events/read", base);
      return {...page, items: page.items.filter(({event}) => !event.type.startsWith("call."))};
    }
  }

  eligible(event, peer) {
    const {identity} = this.bridge.client;
    if (
      event.version !== 2 ||
      !Object.keys(identity).every(key => event.origin_identity?.[key] === identity[key]) ||
      !matchesPeer(event, identity.account, this.bridge.notifications.currentPeer(peer)) ||
      !/^[a-f0-9]{32}$/.test(event.call?.call_id)
    ) return false;
    if (event.type === "call.incoming") {
      return event.call.state === "ringing" && event.call.expires_at > Date.now() / 1000;
    }
    return event.type === "call.changed" && event.call.state === "ended";
  }

  async stillRinging(event) {
    if (event.type !== "call.incoming") return true;
    try {
      const status = await this.bridge.client.call("calls/status", {
        peer: event.call.caller, call_id: event.call.call_id,
      });
      return status.call_id === event.call.call_id && status.state === "ringing" &&
        status.expires_at > Date.now() / 1000;
    } catch (error) {
      if (error.status === 404 && error.code === "call_not_found") return false;
      throw error;
    }
  }

  async claim(event, cursor, peer) {
    const b = this.bridge;
    if (!this.eligible(event, peer)) return;
    const key = digest(["voice", event.call.call_id, event.type]);
    await b.serial(async () => {
      await b.check();
      if (b.journal.unreadable.has(key)) return;
      const saved = b.journal.get(key);
      const prior = saved?.state === "awaiting_read" ? undefined : saved;
      if (prior && (prior.session !== b.agent.session.id ||
          prior.sessionCreatedAt !== b.agent.session.header.createdAt ||
          !["claimed", "prepared"].includes(prior.state))) return;
      if (!(await this.stillRinging(event)) || !this.eligible(event, peer)) return;
      const {identity} = b.client;
      const {
        call_id, caller, callee, peer_user_id, peer_origin, state, state_version,
        ice_generation, expires_at, accepted_here, selected, connected_at, ended_at, end_reason,
      } = event.call;
      const projection = {
        version: event.version, event_id: event.event_id, type: event.type,
        origin_identity: identity, conversation: event.conversation, peer_account: event.peer_account,
        call: {
          call_id, caller, callee, peer_user_id, peer_origin, state, state_version,
          ice_generation, expires_at, accepted_here, selected, connected_at, ended_at, end_reason,
        },
      };
      let row = prior;
      if (!row) {
        await b.flush();
        row = await b.journal.put({
          key, kind: "voice", event: projection,
          account: identity.account, consumer: identity.consumer_id,
          peer: event.peer_account ?? event.conversation.id,
          position: cursor, messageId: event.event_id, imageCount: 0,
          session: b.agent.session.id, sessionCreatedAt: b.agent.session.header.createdAt,
          state: "claimed",
        });
      }
      // Only republish a stored projection while its original binding still owns it.
      if (this.eligible(row.event, peer)) {
        const {origin_identity: _, ...message} = row.event;
        await b.resumeDelivery(row, { message, blocks: [] });
      }
    });
  }

  async prepareStep(decision, claimed) {
    if (decision.kind !== "enter") return decision;
    const b = this.bridge;
    const byNativeId = new Map(b.journal.list()
      .filter(row => row.kind === "voice" && row.state === "prepared")
      .map(row => [row.nativeId, row]));
    const dropped = new Set();
    for (const message of decision.messages) {
      const row = byNativeId.get(message.id);
      if (!row) continue;
      if (this.eligible(row.event, this.peer) && await this.stillRinging(row.event)) {
        await b.check();
        if (this.eligible(row.event, this.peer)) continue;
      }
      dropped.add(message.id);
      await b.serial(() => b.journal.put({ ...row, state: "completed", settlement: "call_unavailable" }));
    }
    if (!dropped.size) return decision;
    if (claimed?.length && claimed.every(message => dropped.has(message.id))) return {kind: "reject"};
    return {...decision, messages: decision.messages.filter(message => !dropped.has(message.id))};
  }

  async recover() {
    const b = this.bridge;
    const {agent} = b;
    for (const row of b.journal.list().filter(item =>
      item.kind === "voice" && ["claimed", "prepared"].includes(item.state))) {
      await b.check();
      const originalSession = row.session === agent.session.id &&
        row.sessionCreatedAt === agent.session.header.createdAt;
      if (!originalSession) {
        await b.journal.put({ ...row, state: "completed", settlement: "original_session_changed" });
        continue;
      }
      await agent.runMaintenance(async () => {
        await b.check();
        const projected = row.nativeId && agent.session.snapshotEvents()
          .some(event => event.type === "user/message" && event.data.id === row.nativeId);
        if (row.nativeId) agent.inbox.remove(row.nativeId);
        await b.flush();
        // Only a newly authorized event can replace an unpublished old binding's projection.
        await b.journal.put({ ...row, state: projected ? "completed" : "awaiting_read" });
      });
    }
  }
}
