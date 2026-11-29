import { computed, ref } from 'vue';
import { AdminApiError, type AdminApi } from '../api/client';
import type {
  ErrorField,
  FederationBindingEvent,
  FederationStatus,
  InstanceBinding,
  SignedInvitation,
} from '../api/types';

export type FederationApi = Pick<
  AdminApi,
  | 'getFederationStatus'
  | 'getFederationEvents'
  | 'getFederationQueueCounts'
  | 'bindFederationDomain'
  | 'inviteFederationPeer'
  | 'confirmFederationInvitation'
  | 'refreshFederationPeer'
  | 'unpairFederationPeer'
>;

export type FederationBusyAction = 'load' | 'bind' | 'invite' | 'confirm' | 'refresh' | 'unpair' | null;

export interface PeerMigrationNotice {
  instanceId: string;
  fromDomain: string;
  toDomain: string;
  revision: number;
  via: 'auto' | 'refresh';
  detectedAt: number;
  sequence?: number;
}

export interface LocalMigrationNotice {
  fromDomain: string;
  toDomain: string;
  revision: number;
  detectedAt: number;
}

export interface KeyConflictNotice {
  action: 'invite' | 'confirm' | 'refresh';
  domain: string;
  expectedInstanceId: string;
  observedInstanceId?: string;
  message: string;
  existingPeer: InstanceBinding | null;
  detectedAt: number;
  sequence?: number;
}

export interface FederationStateOptions {
  onUnauthorized?: () => void;
  now?: () => number;
}

function messageOf(error: unknown): string {
  if (error instanceof AdminApiError) return error.message;
  return '无法连接到本机管理入口，请确认 bb-admin 正在运行。';
}

function upsertSortedPeer(peers: InstanceBinding[], peer: InstanceBinding): InstanceBinding[] {
  const existing = peers.find((item) => item.identity.instance_id === peer.identity.instance_id);
  if (existing && peer.revision < existing.revision) {
    return peers;
  }
  const next = peers.filter((item) => item.identity.instance_id !== peer.identity.instance_id);
  next.push(peer);
  next.sort((a, b) => a.identity.instance_id.localeCompare(b.identity.instance_id));
  return next;
}

/**
 * Client-side state for BB local federation pairing and domain binding.
 * Server `.federation.db` remains the sole source of truth; invitation payloads
 * and errors live in memory only for the current management session.
 */
export function createFederationState(
  api: FederationApi,
  options: FederationStateOptions = {},
) {
  const now = options.now ?? (() => Date.now());
  const status = ref<FederationStatus | null>(null);
  const loadState = ref<'idle' | 'loading' | 'ready' | 'unavailable' | 'error'>('idle');
  const busy = ref<FederationBusyAction>(null);
  const error = ref<string | null>(null);
  const errorCode = ref<string | null>(null);
  const errorFields = ref<ErrorField[]>([]);
  const notice = ref<string | null>(null);
  const lastInvitation = ref<SignedInvitation | null>(null);
  const lastConfirmedPeer = ref<InstanceBinding | null>(null);
  const lastRefreshedPeer = ref<InstanceBinding | null>(null);
  const rebindNotices = ref<PeerMigrationNotice[]>([]);
  const bindingEvents = ref<FederationBindingEvent[]>([]);
  const queueCountsByPeer = ref<Record<string, number>>({});
  const localMigration = ref<LocalMigrationNotice | null>(null);
  const keyConflict = ref<KeyConflictNotice | null>(null);

  const knownPeers = new Map<string, InstanceBinding>();
  const dismissedEventSequences = new Set<number>();

  let generation = 0;
  let loadSerial = 0;
  let mutationEpoch = 0;
  let busySerial = 0;
  let busyOwner: number | null = null;

  function beginBusy(action: Exclude<FederationBusyAction, null>): number {
    const token = ++busySerial;
    busyOwner = token;
    busy.value = action;
    return token;
  }

  function endBusy(token: number): void {
    if (busyOwner === token) {
      busyOwner = null;
      busy.value = null;
    }
  }

  function clearFeedback(): void {
    error.value = null;
    errorCode.value = null;
    errorFields.value = [];
    notice.value = null;
  }

  function recordMigration(
    previous: InstanceBinding | undefined,
    next: InstanceBinding,
    via: 'auto' | 'refresh',
  ): void {
    knownPeers.set(next.identity.instance_id, next);
    if (!previous) return;
    if (next.revision <= previous.revision && next.domain === previous.domain) return;
    const entry: PeerMigrationNotice = {
      instanceId: next.identity.instance_id,
      fromDomain: previous.domain,
      toDomain: next.domain,
      revision: next.revision,
      via,
      detectedAt: now(),
    };
    rebindNotices.value = [
      entry,
      ...rebindNotices.value.filter((item) => item.instanceId !== entry.instanceId),
    ];
  }

  function applyLoadedEvents(events: FederationBindingEvent[], peers: InstanceBinding[]): void {
    const orderedAsc = [...events].sort((a, b) => a.sequence - b.sequence);
    bindingEvents.value = [...orderedAsc].reverse();

    const nextMigrations = [...rebindNotices.value];
    let latestConflictEvent: FederationBindingEvent | null = null;
    for (const event of orderedAsc) {
      if (dismissedEventSequences.has(event.sequence)) continue;
      if (event.kind === 'peer_rebound') {
        const entry: PeerMigrationNotice = {
          instanceId: event.observed.identity.instance_id,
          fromDomain: event.previous.domain,
          toDomain: event.observed.domain,
          revision: event.observed.revision,
          via: 'auto',
          detectedAt: Math.round(event.recorded_at * 1000),
          sequence: event.sequence,
        };
        const existingIndex = nextMigrations.findIndex((item) => item.instanceId === entry.instanceId);
        if (existingIndex >= 0 && nextMigrations[existingIndex].revision > entry.revision) {
          continue;
        }
        const filtered = nextMigrations.filter((item) => item.instanceId !== entry.instanceId);
        nextMigrations.splice(0, nextMigrations.length, entry, ...filtered);
      } else if (event.kind === 'peer_identity_conflict') {
        latestConflictEvent = event;
      }
    }
    rebindNotices.value = nextMigrations;

    if (latestConflictEvent) {
      const existingPeer =
        peers.find(
          (item) => item.identity.instance_id === latestConflictEvent.previous.identity.instance_id,
        ) ?? null;
      if (
        !keyConflict.value ||
        keyConflict.value.sequence === undefined ||
        latestConflictEvent.sequence >= keyConflict.value.sequence
      ) {
        keyConflict.value = {
          action: 'refresh',
          domain: latestConflictEvent.observed.domain,
          expectedInstanceId: latestConflictEvent.previous.identity.instance_id,
          observedInstanceId: latestConflictEvent.observed.identity.instance_id,
          message: `${latestConflictEvent.observed.domain} 应答了与预期不一致的实例身份密钥`,
          existingPeer,
          detectedAt: Math.round(latestConflictEvent.recorded_at * 1000),
          sequence: latestConflictEvent.sequence,
        };
      }
    }
  }

  async function fetchAllEvents(): Promise<FederationBindingEvent[]> {
    const collected = new Map<number, FederationBindingEvent>();
    let afterSequence = 0;
    for (let pageIndex = 0; pageIndex < 200; pageIndex += 1) {
      const page = await api.getFederationEvents(afterSequence, 50);
      for (const item of page.items) {
        collected.set(item.sequence, item);
      }
      if (!page.has_more || page.next_after_sequence <= afterSequence) {
        break;
      }
      afterSequence = page.next_after_sequence;
    }
    return [...collected.values()];
  }

  function applyLoadedStatus(next: FederationStatus): void {
    for (const peer of next.peers) {
      recordMigration(knownPeers.get(peer.identity.instance_id), peer, 'auto');
    }
    status.value = next;
    loadState.value = 'ready';
  }

  function dismissRebindNotice(instanceId: string): void {
    for (const item of rebindNotices.value) {
      if (item.instanceId === instanceId && item.sequence !== undefined) {
        dismissedEventSequences.add(item.sequence);
      }
    }
    rebindNotices.value = rebindNotices.value.filter((item) => item.instanceId !== instanceId);
  }

  function dismissLocalMigration(): void {
    localMigration.value = null;
  }

  function dismissConflict(): void {
    if (keyConflict.value?.sequence !== undefined) {
      dismissedEventSequences.add(keyConflict.value.sequence);
    }
    keyConflict.value = null;
  }

  function reset(): void {
    generation += 1;
    status.value = null;
    loadState.value = 'idle';
    busyOwner = null;
    busy.value = null;
    clearFeedback();
    lastInvitation.value = null;
    lastConfirmedPeer.value = null;
    lastRefreshedPeer.value = null;
    rebindNotices.value = [];
    bindingEvents.value = [];
    queueCountsByPeer.value = {};
    localMigration.value = null;
    keyConflict.value = null;
    knownPeers.clear();
    dismissedEventSequences.clear();
  }

  function recordError(cause: unknown, fallback: string): void {
    if (cause instanceof AdminApiError) {
      if (cause.isUnauthenticated) {
        reset();
        options.onUnauthorized?.();
        return;
      }
      error.value = cause.message;
      errorCode.value = cause.code;
      errorFields.value = cause.fields;
      return;
    }
    error.value = fallback || messageOf(cause);
    errorCode.value = null;
    errorFields.value = [];
  }

  function maybeRecordKeyConflict(
    cause: unknown,
    action: KeyConflictNotice['action'],
    domain: string,
    expectedInstanceId: string,
  ): void {
    if (cause instanceof AdminApiError && cause.code === 'instance_identity_mismatch') {
      const existingPeer =
        status.value?.peers.find((item) => item.identity.instance_id === expectedInstanceId) ??
        null;
      keyConflict.value = {
        action,
        domain,
        expectedInstanceId,
        message: cause.message,
        existingPeer,
        detectedAt: now(),
      };
    }
  }

  async function refreshAfterConflict(expectedGeneration: number): Promise<void> {
    const request = ++loadSerial;
    const startedMutationEpoch = mutationEpoch;
    try {
      const next = await api.getFederationStatus();
      if (
        expectedGeneration !== generation ||
        request !== loadSerial ||
        startedMutationEpoch !== mutationEpoch
      ) {
        return;
      }
      applyLoadedStatus(next);
    } catch (cause) {
      if (expectedGeneration !== generation) return;
      if (cause instanceof AdminApiError && cause.isUnauthenticated) {
        reset();
        options.onUnauthorized?.();
      }
    }
  }

  async function loadStatus(): Promise<FederationStatus | null> {
    const gen = generation;
    const request = ++loadSerial;
    const startedMutationEpoch = mutationEpoch;
    loadState.value = 'loading';
    clearFeedback();
    const busyToken = beginBusy('load');
    try {
      const next = await api.getFederationStatus();
      const events = await fetchAllEvents();
      const queueCounts = await api.getFederationQueueCounts();
      if (gen !== generation || request !== loadSerial || startedMutationEpoch !== mutationEpoch) {
        return null;
      }
      applyLoadedStatus(next);
      applyLoadedEvents(events, next.peers);
      const nextCounts: Record<string, number> = {};
      for (const item of queueCounts.peers) {
        nextCounts[item.instance_id] = item.queued_count;
      }
      queueCountsByPeer.value = nextCounts;
      return next;
    } catch (cause) {
      if (gen !== generation) return null;
      if (cause instanceof AdminApiError && cause.isUnauthenticated) {
        reset();
        options.onUnauthorized?.();
        return null;
      }
      if (request !== loadSerial || startedMutationEpoch !== mutationEpoch) return null;
      if (cause instanceof AdminApiError && cause.isInstanceUnavailable) {
        status.value = null;
        loadState.value = 'unavailable';
        error.value = cause.message;
        errorCode.value = cause.code;
        errorFields.value = cause.fields;
        return null;
      }
      loadState.value = 'error';
      recordError(cause, '读取跨服配对状态失败。');
      return null;
    } finally {
      endBusy(busyToken);
    }
  }

  async function bindDomain(
    domain: string,
    expectedRevision?: number,
  ): Promise<InstanceBinding | null> {
    if (busy.value !== null) return null;
    const gen = generation;
    const previousBinding = status.value?.binding ?? null;
    const revision = expectedRevision ?? previousBinding?.revision ?? 0;
    const trimmed = domain.trim();
    clearFeedback();
    const busyToken = beginBusy('bind');
    try {
      const binding = await api.bindFederationDomain(revision, trimmed);
      if (gen !== generation) return null;
      const previousRevision = previousBinding?.revision ?? 0;
      mutationEpoch += 1;
      status.value = {
        identity: binding.identity,
        binding,
        peers: status.value?.peers ?? [],
      };
      loadState.value = 'ready';
      if (binding.revision > previousRevision) {
        lastInvitation.value = null;
        if (previousBinding && previousBinding.domain !== binding.domain) {
          localMigration.value = {
            fromDomain: previousBinding.domain,
            toDomain: binding.domain,
            revision: binding.revision,
            detectedAt: now(),
          };
        }
      }
      notice.value =
        binding.revision === previousRevision
          ? `已确认域名 ${binding.domain}（版本 v${binding.revision}）。`
          : `已绑定域名 ${binding.domain}（版本 v${binding.revision}）。`;
      return binding;
    } catch (cause) {
      if (gen !== generation) return null;
      recordError(cause, '绑定公网域名失败。');
      if (cause instanceof AdminApiError && cause.code === 'binding_changed') {
        await refreshAfterConflict(gen);
      }
      return null;
    } finally {
      endBusy(busyToken);
    }
  }

  async function invitePeer(
    domain: string,
    instanceId: string,
  ): Promise<SignedInvitation | null> {
    if (busy.value !== null) return null;
    const gen = generation;
    const trimmedDomain = domain.trim();
    const trimmedId = instanceId.trim();
    clearFeedback();
    const busyToken = beginBusy('invite');
    try {
      const invitation = await api.inviteFederationPeer(trimmedDomain, trimmedId);
      if (gen !== generation) return null;
      keyConflict.value = null;
      lastInvitation.value = invitation;
      notice.value = '已生成定向配对邀请。';
      return invitation;
    } catch (cause) {
      if (gen !== generation) return null;
      recordError(cause, '生成跨服配对邀请失败。');
      maybeRecordKeyConflict(cause, 'invite', trimmedDomain, trimmedId);
      if (cause instanceof AdminApiError && cause.code === 'binding_changed') {
        await refreshAfterConflict(gen);
      }
      return null;
    } finally {
      endBusy(busyToken);
    }
  }

  async function confirmInvitation(
    invitation: SignedInvitation,
    issuerDomain?: string | null,
  ): Promise<InstanceBinding | null> {
    if (busy.value !== null) return null;
    const gen = generation;
    clearFeedback();
    const busyToken = beginBusy('confirm');
    const effectiveDomain = issuerDomain?.trim() || invitation.payload.issuer.domain;
    try {
      const peer = await api.confirmFederationInvitation(invitation, issuerDomain);
      if (gen !== generation) return null;
      mutationEpoch += 1;
      keyConflict.value = null;
      lastConfirmedPeer.value = peer;
      knownPeers.set(peer.identity.instance_id, peer);
      if (status.value) {
        status.value = {
          ...status.value,
          peers: upsertSortedPeer(status.value.peers, peer),
        };
      }
      notice.value = `已完成与 ${peer.domain} 的配对确认。`;
      return peer;
    } catch (cause) {
      if (gen !== generation) return null;
      recordError(cause, '确认跨服配对邀请失败。');
      maybeRecordKeyConflict(
        cause,
        'confirm',
        effectiveDomain,
        invitation.payload.issuer.identity.instance_id,
      );
      if (cause instanceof AdminApiError && cause.code === 'binding_changed') {
        await refreshAfterConflict(gen);
      }
      return null;
    } finally {
      endBusy(busyToken);
    }
  }

  async function refreshPeer(
    domain: string,
    instanceId: string,
  ): Promise<InstanceBinding | null> {
    if (busy.value !== null) return null;
    const gen = generation;
    const trimmedDomain = domain.trim();
    const trimmedId = instanceId.trim();
    clearFeedback();
    const busyToken = beginBusy('refresh');
    try {
      const peer = await api.refreshFederationPeer(trimmedDomain, trimmedId);
      if (gen !== generation) return null;
      mutationEpoch += 1;
      keyConflict.value = null;
      lastRefreshedPeer.value = peer;
      recordMigration(knownPeers.get(peer.identity.instance_id), peer, 'refresh');
      if (status.value) {
        status.value = {
          ...status.value,
          peers: upsertSortedPeer(status.value.peers, peer),
        };
      }
      notice.value = `已刷新伙伴入口 ${peer.domain}（版本 v${peer.revision}）。`;
      return peer;
    } catch (cause) {
      if (gen !== generation) return null;
      recordError(cause, '刷新伙伴入口失败。');
      maybeRecordKeyConflict(cause, 'refresh', trimmedDomain, trimmedId);
      if (cause instanceof AdminApiError && cause.code === 'binding_changed') {
        await refreshAfterConflict(gen);
      }
      return null;
    } finally {
      endBusy(busyToken);
    }
  }

  async function unpairPeer(instanceId: string): Promise<boolean> {
    if (busy.value !== null) return false;
    const gen = generation;
    const trimmedId = instanceId.trim();
    clearFeedback();
    const busyToken = beginBusy('unpair');
    try {
      await api.unpairFederationPeer(trimmedId);
      if (gen !== generation) return false;
      mutationEpoch += 1;
      knownPeers.delete(trimmedId);
      rebindNotices.value = rebindNotices.value.filter((item) => item.instanceId !== trimmedId);
      const { [trimmedId]: _removedCount, ...restCounts } = queueCountsByPeer.value;
      queueCountsByPeer.value = restCounts;
      if (status.value) {
        status.value = {
          ...status.value,
          peers: status.value.peers.filter((item) => item.identity.instance_id !== trimmedId),
        };
      }
      notice.value = '已主动解除该伙伴实例互联并清理未确认跨服发送队列。';
      return true;
    } catch (cause) {
      if (gen !== generation) return false;
      recordError(cause, '解除跨服互联失败。');
      return false;
    } finally {
      endBusy(busyToken);
    }
  }

  const identity = computed(() => status.value?.identity ?? null);
  const binding = computed(() => status.value?.binding ?? null);
  const peers = computed(() => status.value?.peers ?? []);
  const revision = computed(() => status.value?.binding?.revision ?? 0);
  const bound = computed(() => status.value?.binding !== null && status.value?.binding !== undefined);
  const unavailable = computed(() => loadState.value === 'unavailable');

  return {
    status,
    loadState,
    busy,
    error,
    errorCode,
    errorFields,
    notice,
    lastInvitation,
    lastConfirmedPeer,
    lastRefreshedPeer,
    rebindNotices,
    bindingEvents,
    queueCountsByPeer,
    localMigration,
    keyConflict,
    identity,
    binding,
    peers,
    revision,
    bound,
    unavailable,
    loadStatus,
    bindDomain,
    invitePeer,
    confirmInvitation,
    refreshPeer,
    unpairPeer,
    dismissRebindNotice,
    dismissLocalMigration,
    dismissConflict,
    reset,
  };
}

export type FederationState = ReturnType<typeof createFederationState>;
