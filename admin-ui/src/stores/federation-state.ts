import { computed, ref } from 'vue';
import { AdminApiError, type AdminApi } from '../api/client';
import type {
  ErrorField,
  FederationStatus,
  InstanceBinding,
  SignedInvitation,
} from '../api/types';

export type FederationApi = Pick<
  AdminApi,
  | 'getFederationStatus'
  | 'bindFederationDomain'
  | 'inviteFederationPeer'
  | 'confirmFederationInvitation'
  | 'refreshFederationPeer'
>;

export type FederationBusyAction = 'load' | 'bind' | 'invite' | 'confirm' | 'refresh' | null;

export interface FederationStateOptions {
  onUnauthorized?: () => void;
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
      status.value = next;
      loadState.value = 'ready';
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
      if (gen !== generation || request !== loadSerial || startedMutationEpoch !== mutationEpoch) {
        return null;
      }
      status.value = next;
      loadState.value = 'ready';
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
    const revision = expectedRevision ?? status.value?.binding?.revision ?? 0;
    const trimmed = domain.trim();
    clearFeedback();
    const busyToken = beginBusy('bind');
    try {
      const binding = await api.bindFederationDomain(revision, trimmed);
      if (gen !== generation) return null;
      const previousRevision = status.value?.binding?.revision ?? 0;
      mutationEpoch += 1;
      status.value = {
        identity: binding.identity,
        binding,
        peers: status.value?.peers ?? [],
      };
      loadState.value = 'ready';
      if (binding.revision > previousRevision) {
        lastInvitation.value = null;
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
      lastInvitation.value = invitation;
      notice.value = '已生成定向配对邀请。';
      return invitation;
    } catch (cause) {
      if (gen !== generation) return null;
      recordError(cause, '生成跨服配对邀请失败。');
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
    try {
      const peer = await api.confirmFederationInvitation(invitation, issuerDomain);
      if (gen !== generation) return null;
      mutationEpoch += 1;
      lastConfirmedPeer.value = peer;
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
      lastRefreshedPeer.value = peer;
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
      if (cause instanceof AdminApiError && cause.code === 'binding_changed') {
        await refreshAfterConflict(gen);
      }
      return null;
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
    reset,
  };
}

export type FederationState = ReturnType<typeof createFederationState>;
