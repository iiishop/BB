import type {
  ActionPlan,
  AdminAvatarEdit,
  AdminChatRecall,
  AdminChatRecallPage,
  AdminGroup,
  AdminGroupMember,
  AdminProfilePage,
  AdminSession,
  AdminTask,
  AdminUser,
  ApiErrorBody,
  BindDomain,
  ConfirmInvitation,
  CurrentTask,
  CurrentUpdate,
  ErrorField,
  FederationBindingEvents,
  FederationStatus,
  InstanceBinding,
  PeerEndpoint,
  PeerQueueCounts,
  PeerSelector,
  HomeMetrics,
  IceProbeResult,
  IceSettingsView,
  SaveIceSettings,
  ManualVerification,
  PublicConfig,
  SignedInvitation,
  UpdateCheck,
  UpdatePlan,
  UpdateTask,
} from './types';

export class AdminApiError extends Error {
  readonly status: number;
  readonly code: string;
  readonly fields: ApiErrorBody['error']['fields'];

  constructor(
    status: number,
    code: string,
    message: string,
    fields: ErrorField[] = [],
  ) {
    super(message);
    this.name = 'AdminApiError';
    this.status = status;
    this.code = code;
    this.fields = fields;
  }

  get isUnauthenticated(): boolean {
    return this.status === 401;
  }

  get isStageBUnavailable(): boolean {
    return this.status === 501 && this.code === 'stage_b_not_implemented';
  }

  get isInstanceUnavailable(): boolean {
    return this.status === 503 && this.code === 'instance_unavailable';
  }
}

interface RequestOptions {
  method?: 'GET' | 'POST' | 'PUT' | 'PATCH';
  body?: unknown;
  signal?: AbortSignal;
  csrf?: string | null;
}

export interface PlanExecutionBody {
  plan_id: string;
  digest: string;
  expected_version: number;
  idempotency_key: string;
  confirmed: true;
  management_token?: string;
}

/**
 * Exact /executions request body. Exported so the contract regression can feed
 * the real generated body to the canonical DTO and catch invalid idempotency
 * keys before they reach the server.
 */
export function buildPlanExecutionBody(
  plan: ActionPlan,
  idempotencyKey: string,
  managementToken?: string,
): PlanExecutionBody {
  return {
    plan_id: plan.plan_id,
    digest: plan.digest,
    expected_version: plan.config_version,
    idempotency_key: idempotencyKey,
    confirmed: true,
    ...(managementToken ? { management_token: managementToken } : {}),
  };
}

export function buildBindDomainBody(expectedRevision: number, domain: string): BindDomain {
  return {
    domain,
    expected_revision: expectedRevision,
  };
}

export function buildPeerEndpointBody(domain: string, instanceId: string): PeerEndpoint {
  return {
    domain,
    instance_id: instanceId,
  };
}

export function buildConfirmInvitationBody(
  invitation: SignedInvitation,
  issuerDomain?: string | null,
): ConfirmInvitation {
  const trimmed = issuerDomain?.trim();
  return {
    invitation,
    ...(trimmed ? { issuer_domain: trimmed } : {}),
  };
}

export type TaskStreamHandlers = {
  onTask: (task: AdminTask) => void;
  onStateChange?: (state: 'connecting' | 'open' | 'error') => void;
};

export interface AdminApi {
  login(username: string, password: string): Promise<AdminSession>;
  session(): Promise<AdminSession>;
  changePassword(oldPassword: string, newPassword: string): Promise<void>;
  logout(): Promise<void>;
  getHomeMetrics(signal: AbortSignal): Promise<HomeMetrics>;
  getPublicConfig(): Promise<PublicConfig>;
  savePublicConfig(expectedVersion: number, domain: string): Promise<PublicConfig>;
  getManualVerification(): Promise<ManualVerification>;
  runManualVerification(expectedVersion: number): Promise<ManualVerification>;
  startProbe(
    expectedVersion: number,
    idempotencyKey: string,
    managementToken?: string,
  ): Promise<AdminTask>;
  createPlan(expectedVersion: number, probeTaskId: string, action: string): Promise<ActionPlan>;
  executePlan(plan: ActionPlan, idempotencyKey: string, managementToken?: string): Promise<AdminTask>;
  currentTask(): Promise<CurrentTask>;
  currentUpdate(): Promise<CurrentUpdate>;
  checkUpdate(): Promise<UpdateCheck>;
  executeUpdate(plan: UpdatePlan): Promise<UpdateTask>;
  authorizeTask(taskId: string, managementToken: string): Promise<AdminTask>;
  subscribeTask(taskId: string, afterSeq: number, handlers: TaskStreamHandlers): () => void;
  getFederationStatus(): Promise<FederationStatus>;
  getFederationEvents(afterSequence?: number, limit?: number): Promise<FederationBindingEvents>;
  getFederationQueueCounts(): Promise<PeerQueueCounts>;
  bindFederationDomain(expectedRevision: number, domain: string): Promise<InstanceBinding>;
  inviteFederationPeer(domain: string, instanceId: string): Promise<SignedInvitation>;
  confirmFederationInvitation(
    invitation: SignedInvitation,
    issuerDomain?: string | null,
  ): Promise<InstanceBinding>;
  refreshFederationPeer(domain: string, instanceId: string): Promise<InstanceBinding>;
  unpairFederationPeer(instanceId: string): Promise<PeerSelector>;
}

const BASE = '/admin/api';

type ProfileQuery = { after?: string | null; limit: number; signal?: AbortSignal };

function profilePagePath(path: string, { after, limit }: ProfileQuery) {
  const params = new URLSearchParams({ limit: String(limit) });
  if (after) params.set('after', after);
  return `${path}?${params}`;
}

async function parseError(response: Response): Promise<AdminApiError> {
  let code = `http_${response.status}`;
  let message = `请求失败（HTTP ${response.status}）`;
  let fields: ApiErrorBody['error']['fields'] = [];
  try {
    const body = (await response.json()) as Partial<ApiErrorBody>;
    if (body?.error) {
      code = body.error.code ?? code;
      message = body.error.message ?? message;
      fields = Array.isArray(body.error.fields) ? body.error.fields : [];
    }
  } catch {
    // Non-JSON error body: keep the status-based fallback. Never echo raw text.
  }
  return new AdminApiError(response.status, code, message, fields);
}

/**
 * Client for the local management origin. The bearer is an HttpOnly cookie and
 * the CSRF token stays in memory; nothing is written to web storage.
 */
export function createAdminApi(
  getCsrf: () => string | null,
  fetchImpl?: typeof fetch,
) {
  async function request<T>(path: string, options: RequestOptions = {}): Promise<T> {
    const method = options.method ?? 'GET';
    const headers: Record<string, string> = { Accept: 'application/json' };
    if (method !== 'GET') {
      headers['Content-Type'] = 'application/json';
      headers['X-BB-Admin'] = '1';
      if (options.csrf) headers['X-CSRF-Token'] = options.csrf;
    }
    const doFetch = fetchImpl ?? globalThis.fetch;
    const response = await doFetch(BASE + path, {
      method,
      headers,
      credentials: 'same-origin',
      cache: 'no-store',
      body: options.body === undefined ? undefined : JSON.stringify(options.body),
      signal: options.signal,
    });
    if (!response.ok) throw await parseError(response);
    if (response.status === 204) return undefined as T;
    return (await response.json()) as T;
  }

  const admin: AdminApi = {
    login: (username, password) =>
      request<AdminSession>('/login', { method: 'POST', body: { username, password } }),
    session: () => request<AdminSession>('/session'),
    changePassword: async (oldPassword, newPassword) => {
      await request<void>('/password', {
        method: 'POST',
        body: { old_password: oldPassword, new_password: newPassword },
        csrf: getCsrf(),
      });
    },
    logout: async () => {
      await request<void>('/logout', { method: 'POST', body: {}, csrf: getCsrf() });
    },
    getHomeMetrics: (signal) => request<HomeMetrics>('/home-metrics', { signal }),
    getPublicConfig: () => request<PublicConfig>('/public-config'),
    savePublicConfig: (expectedVersion, domain) =>
      request<PublicConfig>('/public-config', {
        method: 'PUT',
        body: { expected_version: expectedVersion, domain },
        csrf: getCsrf(),
      }),
    getManualVerification: () => request<ManualVerification>('/public-config/verification'),
    runManualVerification: (expectedVersion) =>
      request<ManualVerification>('/public-config/verification', {
        method: 'POST',
        body: { expected_version: expectedVersion },
        csrf: getCsrf(),
      }),
    startProbe: (expectedVersion, idempotencyKey, managementToken) =>
      request<AdminTask>('/probes', {
        method: 'POST',
        body: {
          expected_version: expectedVersion,
          idempotency_key: idempotencyKey,
          ...(managementToken ? { management_token: managementToken } : {}),
        },
        csrf: getCsrf(),
      }),
    createPlan: (expectedVersion, probeTaskId, action) =>
      request<ActionPlan>('/plans', {
        method: 'POST',
        body: { expected_version: expectedVersion, probe_task_id: probeTaskId, action },
        csrf: getCsrf(),
      }),
    executePlan: (plan, idempotencyKey, managementToken) =>
      request<AdminTask>('/executions', {
        method: 'POST',
        body: buildPlanExecutionBody(plan, idempotencyKey, managementToken),
        csrf: getCsrf(),
      }),
    currentTask: () => request<CurrentTask>('/tasks/current'),
    currentUpdate: () =>
      request<CurrentUpdate>('/updates/current', { signal: AbortSignal.timeout(10_000) }),
    checkUpdate: () =>
      request<UpdateCheck>('/updates/check', {
        method: 'POST', body: {}, csrf: getCsrf(), signal: AbortSignal.timeout(45_000),
      }),
    executeUpdate: ({ plan_id, target_sha }) =>
      request<UpdateTask>('/updates', {
        method: 'POST',
        body: { plan_id, target_sha, confirmed: true },
        csrf: getCsrf(),
        signal: AbortSignal.timeout(35_000),
      }),
    authorizeTask: (taskId, managementToken) =>
      request<AdminTask>(`/tasks/${taskId}/authorization`, {
        method: 'POST',
        body: { management_token: managementToken },
        csrf: getCsrf(),
      }),
    subscribeTask: (taskId, afterSeq, handlers) => {
      // Same-origin cookie-authenticated SSE. The cursor is explicit on a new
      // stream; native EventSource reconnects carry Last-Event-ID itself.
      const source = new EventSource(
        `${BASE}/tasks/${taskId}/events?after_seq=${Math.max(0, afterSeq)}`,
        { withCredentials: true },
      );
      const onOpen = () => handlers.onStateChange?.('open');
      const onError = () => handlers.onStateChange?.('error');
      const onMessage = (event: MessageEvent<string>) => {
        try {
          handlers.onTask(JSON.parse(event.data) as AdminTask);
        } catch {
          // A malformed event is ignored; the last valid snapshot remains.
        }
      };
      source.addEventListener('open', onOpen);
      source.addEventListener('error', onError);
      source.addEventListener('task', onMessage as EventListener);
      return () => {
        source.removeEventListener('open', onOpen);
        source.removeEventListener('error', onError);
        source.removeEventListener('task', onMessage as EventListener);
        source.close();
      };
    },
    getFederationStatus: () => request<FederationStatus>('/federation'),
    getFederationEvents: (afterSequence = 0, limit = 50) => {
      const normalizedAfter = Math.max(0, Math.floor(afterSequence));
      const normalizedLimit = Math.min(100, Math.max(1, Math.floor(limit)));
      const params = new URLSearchParams({
        after_sequence: String(normalizedAfter),
        limit: String(normalizedLimit),
      });
      return request<FederationBindingEvents>(`/federation/events?${params.toString()}`);
    },
    bindFederationDomain: (expectedRevision, domain) =>
      request<InstanceBinding>('/federation/binding', {
        method: 'PUT',
        body: buildBindDomainBody(expectedRevision, domain),
        csrf: getCsrf(),
      }),
    inviteFederationPeer: (domain, instanceId) =>
      request<SignedInvitation>('/federation/invitations', {
        method: 'POST',
        body: buildPeerEndpointBody(domain, instanceId),
        csrf: getCsrf(),
      }),
    confirmFederationInvitation: (invitation, issuerDomain) =>
      request<InstanceBinding>('/federation/confirm', {
        method: 'POST',
        body: buildConfirmInvitationBody(invitation, issuerDomain),
        csrf: getCsrf(),
      }),
    refreshFederationPeer: (domain, instanceId) =>
      request<InstanceBinding>('/federation/peers/refresh', {
        method: 'POST',
        body: buildPeerEndpointBody(domain, instanceId),
        csrf: getCsrf(),
      }),
    getFederationQueueCounts: () => request<PeerQueueCounts>('/federation/queue-counts'),
    unpairFederationPeer: (instanceId) =>
      request<PeerSelector>('/federation/peers/unpair', {
        method: 'POST',
        body: { instance_id: instanceId },
        csrf: getCsrf(),
      }),
  };

  const ice = {
    get: (signal?: AbortSignal) => request<IceSettingsView>('/call-ice', { signal }),
    save: (body: SaveIceSettings, signal?: AbortSignal) =>
      request<IceSettingsView>('/call-ice', { method: 'PUT', body, signal, csrf: getCsrf() }),
    probe: (signal?: AbortSignal) =>
      request<IceProbeResult>('/call-ice/probe', { method: 'POST', body: {}, signal, csrf: getCsrf() }),
  };

  return {
    ice,
    ...admin,
    listChatRecalls: (conversationId: string, before: number | null, signal: AbortSignal) => {
      const query = new URLSearchParams({ conversation_id: conversationId });
      if (before !== null) query.set('before', String(before));
      return request<AdminChatRecallPage>(`/chat/recalls?${query}`, { signal });
    },
    getChatRecall: (conversationId: string, messageId: string, signal: AbortSignal) =>
      request<AdminChatRecall>(
        `/chat/recalls/${encodeURIComponent(conversationId)}/${encodeURIComponent(messageId)}`,
        { signal },
      ),
    listUsers: (query: ProfileQuery) =>
      request<AdminProfilePage<AdminUser>>(profilePagePath('/users', query), query),
    listGroups: (query: ProfileQuery) =>
      request<AdminProfilePage<AdminGroup>>(profilePagePath('/groups', query), query),
    listGroupMembers: (number: string, query: ProfileQuery) =>
      request<AdminProfilePage<AdminGroupMember>>(
        profilePagePath(`/groups/${encodeURIComponent(number)}/members`, query), query,
      ),
    editUser: (number: string, body: AdminAvatarEdit & { username?: string }) =>
      request<AdminUser>(`/users/${encodeURIComponent(number)}`, {
        method: 'PATCH', body, csrf: getCsrf(),
      }),
    editGroup: (number: string, body: AdminAvatarEdit & { name?: string }) =>
      request<AdminGroup>(`/groups/${encodeURIComponent(number)}`, {
        method: 'PATCH', body, csrf: getCsrf(),
      }),
    deleteUser: (number: string) =>
      request<void>(`/users/${encodeURIComponent(number)}/delete`, {
        method: 'POST', body: { confirm_account: number }, csrf: getCsrf(),
      }),
    dissolveGroup: (number: string) =>
      request<void>(`/groups/${encodeURIComponent(number)}/dissolve`, {
        method: 'POST', body: { confirm_group_number: number }, csrf: getCsrf(),
      }),
  };
}
