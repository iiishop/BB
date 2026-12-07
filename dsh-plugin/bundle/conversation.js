export function refKey(ref) {
  if (!ref) return undefined;
  return JSON.stringify([ref.instance_id, ref.group_id ? "group" : "user",
    ref.group_id ?? ref.user_id]);
}

// Legacy local DMs used the peer account in the durable journal.
export function legacyPeer({account, target_account, conversation}, self) {
  if (conversation?.type === "group") return conversation.id;
  if (conversation?.type === "direct") {
    const members = conversation.id.split(":").slice(1);
    return members.length === 1 ? conversation.id : members.find(member => member !== self);
  }
  return account ?? target_account;
}

export function queryTarget(peer) {
  if (peer?.startsWith("group:")) return {conversation: {type: "group", id: peer}};
  if (peer?.startsWith("dm:")) return {conversation: {type: "direct", id: peer}};
  return {account: peer};
}

export function scopeKey(scope) {
  return JSON.stringify([
    scope.home_instance_id, scope.identity.account, scope.identity.consumer_id,
    scope.conversation.type, scope.conversation.id, refKey(scope.target_ref),
    scope.membership_revision,
  ]);
}

export function rowTarget(row) {
  const target = row.scope?.target_ref ?? row.keylessRef;
  return target ? {target_ref: target} : queryTarget(row.peer);
}
