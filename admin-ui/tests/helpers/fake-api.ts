import { vi } from 'vitest';
import type { AdminApi, TaskStreamHandlers } from '../../src/api/client';
import type {
  ActionPlan,
  AdminSession,
  AdminTask,
  CurrentTask,
  CurrentUpdate,
  FederationBindingEvents,
  FederationStatus,
  InstanceBinding,
  PeerQueueCounts,
  PeerSelector,
  HomeMetrics,
  ManualVerification,
  PublicConfig,
  SignedInvitation,
  UpdateCheck,
  UpdatePlan,
  UpdateTask,
} from '../../src/api/types';

export const SESSION: AdminSession = {
  username: 'admin',
  must_change_password: false,
  csrf_token: 'csrf-test',
  expires_at: 4_102_444_800,
};

export const CONFIG: PublicConfig = {
  version: 3,
  domain: 'bb.example.com',
  active: null,
};

export const HOME_METRICS: HomeMetrics = {
  network: {
    scope: 'host_network_interfaces',
    status: 'available',
    sampled_at: '2026-11-28T20:30:15Z',
    window_seconds: 4.25,
    receive_bytes_per_second: 0,
    send_bytes_per_second: 1234.5,
  },
  storage: {
    scope: 'business_data_volume',
    status: 'available',
    sampled_at: '2026-11-28T20:30:16Z',
    used_bytes: 1_234_567_890,
    available_bytes: 0,
  },
};

export const UPDATE_PLAN: UpdatePlan = {
  plan_id: '55555555-5555-4555-8555-555555555555',
  running_sha: 'a'.repeat(40),
  target_sha: 'b'.repeat(40),
  expires_at: 4_102_444_800,
};

export function makeTask(overrides: Partial<AdminTask> = {}): AdminTask {
  return {
    task_id: '11111111-1111-4111-8111-111111111111',
    seq: 1,
    config_version: 3,
    kind: 'probe',
    stage: 'awaiting_authorization',
    classification: 'unknown',
    issue_code: 'authorization_missing',
    allowed_actions: ['authorize'],
    requires_confirmation: false,
    checks: [],
    resources: [],
    message: '需要管理权限',
    ...overrides,
  };
}

export function makePlan(overrides: Partial<ActionPlan> = {}): ActionPlan {
  return {
    plan_id: '22222222-2222-4222-8222-222222222222',
    config_version: 3,
    digest: 'a'.repeat(64),
    domain: 'bb.example.com',
    target_service: '127.0.0.1:8000',
    resources: [{ kind: 'tunnel', operation: 'create', name: 'bb-admin' }],
    public_scope: ['业务 API'],
    risks: ['将创建 Cloudflare 资源'],
    requires_confirmation: true,
    expires_at: 4_102_444_800,
    ...overrides,
  };
}

export function makeInstanceBinding(overrides: Partial<InstanceBinding> = {}): InstanceBinding {
  return {
    identity: {
      instance_id: '1'.repeat(64),
      public_key: '2'.repeat(64),
    },
    domain: 'alpha.bb.test',
    revision: 1,
    ...overrides,
  };
}

export function makeFederationStatus(overrides: Partial<FederationStatus> = {}): FederationStatus {
  const binding = makeInstanceBinding();
  return {
    identity: binding.identity,
    binding,
    peers: [],
    ...overrides,
  };
}

export function makeSignedInvitation(overrides: Partial<SignedInvitation> = {}): SignedInvitation {
  const issuer = makeInstanceBinding();
  return {
    payload: {
      invite_id: '3'.repeat(64),
      issuer,
      recipient_id: '4'.repeat(64),
      expires_at: 4_102_444_800,
    },
    signature: '5'.repeat(128),
    ...overrides,
  };
}

export class FakeApi implements AdminApi {
  private configSnapshot = CONFIG;
  sessionResult: () => Promise<AdminSession> = async () => SESSION;
  loginResult: () => Promise<AdminSession> = async () => SESSION;
  homeMetricsResult: () => Promise<HomeMetrics> = async () => HOME_METRICS;
  configResult: () => Promise<PublicConfig> = async () => CONFIG;
  saveResult: (version: number, domain: string) => Promise<PublicConfig> = async (version, domain) => ({
    version: version + 1,
    domain,
    active: null,
  });
  probeResult: () => Promise<AdminTask> = async () => makeTask();
  planResult: () => Promise<ActionPlan> = async () => makePlan();
  executeResult: () => Promise<AdminTask> = async () => makeTask({ kind: 'execute', stage: 'queued', classification: 'pending', allowed_actions: [] });
  currentResult: () => Promise<CurrentTask> = async () => ({ task: null });
  currentUpdate = vi.fn(async (): Promise<CurrentUpdate> => ({ running_sha: null, task: null }));
  checkUpdate = vi.fn(async (): Promise<UpdateCheck> => ({
    state: 'unavailable', running_sha: null, main_sha: null, plan: null,
  }));
  executeUpdate = vi.fn(async (plan: UpdatePlan): Promise<UpdateTask> => ({
    plan_id: plan.plan_id, from_sha: plan.running_sha, target_sha: plan.target_sha,
    state: 'queued', issue_code: null,
  }));
  authorizeResult: () => Promise<AdminTask> = async () =>
    makeTask({ seq: 2, stage: 'verifying', classification: 'running', allowed_actions: [] });
  federationStatusResult: () => Promise<FederationStatus> = async () => makeFederationStatus();
  federationEventsResult: (
    afterSequence: number,
    limit: number,
  ) => Promise<FederationBindingEvents> = async (afterSequence) => ({
    items: [],
    next_after_sequence: afterSequence,
    has_more: false,
  });
  bindFederationResult: (expectedRevision: number, domain: string) => Promise<InstanceBinding> =
    async (expectedRevision, domain) =>
      makeInstanceBinding({ domain, revision: expectedRevision + 1 });
  inviteFederationResult: () => Promise<SignedInvitation> = async () => makeSignedInvitation();
  confirmFederationResult: () => Promise<InstanceBinding> = async () =>
    makeInstanceBinding({
      identity: { instance_id: '6'.repeat(64), public_key: '7'.repeat(64) },
      domain: 'beta.bb.test',
      revision: 1,
    });
  refreshFederationResult: (domain: string, instanceId: string) => Promise<InstanceBinding> =
    async (domain, instanceId) =>
      makeInstanceBinding({
        identity: { instance_id: instanceId, public_key: '7'.repeat(64) },
        domain,
        revision: 2,
      });
  federationQueueCountsResult: () => Promise<PeerQueueCounts> = async () => ({ peers: [] });
  unpairFederationResult: (instanceId: string) => Promise<PeerSelector> = async (instanceId) => ({
    instance_id: instanceId,
  });

  calls = {
    login: [] as unknown[][],
    session: 0,
    changePassword: [] as unknown[][],
    logout: 0,
    getPublicConfig: 0,
    savePublicConfig: [] as unknown[][],
    startProbe: [] as unknown[][],
    createPlan: [] as unknown[][],
    executePlan: [] as unknown[][],
    currentTask: 0,
    authorizeTask: [] as unknown[][],
    subscribeTask: [] as unknown[][],
    getFederationStatus: 0,
    getFederationEvents: [] as unknown[][],
    bindFederationDomain: [] as unknown[][],
    inviteFederationPeer: [] as unknown[][],
    confirmFederationInvitation: [] as unknown[][],
    refreshFederationPeer: [] as unknown[][],
    getFederationQueueCounts: 0,
    unpairFederationPeer: [] as unknown[][],
  };

  lastStream: { taskId: string; afterSeq: number; handlers: TaskStreamHandlers } | null = null;
  streamClose = vi.fn();

  login = vi.fn(async (username: string, password: string) => {
    this.calls.login.push([username, password]);
    return this.loginResult();
  });

  session = vi.fn(async () => {
    this.calls.session += 1;
    return this.sessionResult();
  });

  changePassword = vi.fn(async (oldPassword: string, newPassword: string) => {
    this.calls.changePassword.push([oldPassword, newPassword]);
  });

  logout = vi.fn(async () => {
    this.calls.logout += 1;
  });

  getHomeMetrics = vi.fn(async (_signal: AbortSignal) => this.homeMetricsResult());

  getPublicConfig = vi.fn(async () => {
    this.calls.getPublicConfig += 1;
    this.configSnapshot = await this.configResult();
    return this.configSnapshot;
  });

  savePublicConfig = vi.fn(async (expectedVersion: number, domain: string) => {
    this.calls.savePublicConfig.push([expectedVersion, domain]);
    return this.saveResult(expectedVersion, domain);
  });

  getManualVerification = vi.fn(async (): Promise<ManualVerification> => {
    const config = this.configSnapshot;
    return { config_version: config.version, domain: config.domain, status: 'not_checked', checked_at: null };
  });

  runManualVerification = vi.fn(async (expectedVersion: number): Promise<ManualVerification> => ({
    config_version: expectedVersion,
    domain: this.configSnapshot.domain,
    status: 'reachable',
    checked_at: 1_800_000_000,
  }));

  startProbe = vi.fn(async (version: number, key: string, token?: string) => {
    this.calls.startProbe.push([version, key, token]);
    return this.probeResult();
  });

  createPlan = vi.fn(async (version: number, probeTaskId: string, action: string) => {
    this.calls.createPlan.push([version, probeTaskId, action]);
    return this.planResult();
  });

  executePlan = vi.fn(async (plan: ActionPlan, key: string, token?: string) => {
    this.calls.executePlan.push([plan, key, token]);
    return this.executeResult();
  });

  currentTask = vi.fn(async () => {
    this.calls.currentTask += 1;
    return this.currentResult();
  });

  authorizeTask = vi.fn(async (taskId: string, token: string) => {
    this.calls.authorizeTask.push([taskId, token]);
    return this.authorizeResult();
  });

  subscribeTask = vi.fn((taskId: string, afterSeq: number, handlers: TaskStreamHandlers) => {
    this.calls.subscribeTask.push([taskId, afterSeq]);
    this.lastStream = { taskId, afterSeq, handlers };
    return () => {
      this.streamClose();
    };
  });

  getFederationStatus = vi.fn(async () => {
    this.calls.getFederationStatus += 1;
    return this.federationStatusResult();
  });

  getFederationEvents = vi.fn(async (afterSequence = 0, limit = 50) => {
    this.calls.getFederationEvents.push([afterSequence, limit]);
    return this.federationEventsResult(afterSequence, limit);
  });

  bindFederationDomain = vi.fn(async (expectedRevision: number, domain: string) => {
    this.calls.bindFederationDomain.push([expectedRevision, domain]);
    return this.bindFederationResult(expectedRevision, domain);
  });

  inviteFederationPeer = vi.fn(async (domain: string, instanceId: string) => {
    this.calls.inviteFederationPeer.push([domain, instanceId]);
    return this.inviteFederationResult();
  });

  confirmFederationInvitation = vi.fn(
    async (invitation: SignedInvitation, issuerDomain?: string | null) => {
      this.calls.confirmFederationInvitation.push([invitation, issuerDomain]);
      return this.confirmFederationResult();
    },
  );

  refreshFederationPeer = vi.fn(async (domain: string, instanceId: string) => {
    this.calls.refreshFederationPeer.push([domain, instanceId]);
    return this.refreshFederationResult(domain, instanceId);
  });

  getFederationQueueCounts = vi.fn(async () => {
    this.calls.getFederationQueueCounts += 1;
    return this.federationQueueCountsResult();
  });

  unpairFederationPeer = vi.fn(async (instanceId: string) => {
    this.calls.unpairFederationPeer.push([instanceId]);
    return this.unpairFederationResult(instanceId);
  });
}
