// Wire types mirrored from server/contract/admin-openapi.json (contract 1.3.0).
// tests/wire-contract.test.ts fails if these drift from the machine contract.
// Do not add frontend-only semantics here; server DTOs are authoritative.

export type Action =
  | 'install'
  | 'authorize'
  | 'create_and_connect'
  | 'verify'
  | 'reconcile'
  | 'local_admin';

export type Classification =
  | 'pending'
  | 'running'
  | 'passed'
  | 'failed'
  | 'unknown'
  | 'not_applicable';

export type CheckKind =
  | 'installation'
  | 'service'
  | 'connection'
  | 'authorization'
  | 'route'
  | 'instance';

export type TaskKind = 'probe' | 'execute';

export type TaskStage =
  | 'queued'
  | 'detecting'
  | 'awaiting_authorization'
  | 'awaiting_local_admin'
  | 'installing'
  | 'creating_tunnel'
  | 'creating_route'
  | 'connecting'
  | 'verifying'
  | 'reconciling'
  | 'finished';

export type ResourceKind = 'package' | 'service' | 'tunnel' | 'dns';

export interface AdminSession {
  username: 'admin';
  must_change_password: boolean;
  csrf_token: string;
  expires_at: number;
}

export interface AdminAvatar {
  avatar_url: string;
  avatar_version: string;
}

export interface AdminUser extends AdminAvatar {
  account: string;
  username: string;
  registered_at: string | null;
  last_spoke_at: string | null;
}

export interface AdminGroup extends AdminAvatar {
  group_number: string;
  name: string;
  creator: { account: string; username: string };
  created_at: string;
  last_spoke_at: string | null;
  status: 'active' | 'dissolved';
}

export interface AdminGroupMember extends AdminAvatar {
  account: string;
  username: string;
  role: 'owner' | 'member';
}

export interface AdminProfilePage<T> {
  items: T[];
  next_cursor: string | null;
}

export type AdminAvatarMime = 'image/png' | 'image/jpeg' | 'image/webp';

export interface AdminAvatarEdit {
  avatar?: { base64: string; mime_type: AdminAvatarMime };
  reset_avatar?: boolean;
}

export interface NetworkSample {
  scope: 'host_network_interfaces';
  status: 'warming_up' | 'available' | 'unavailable';
  sampled_at: string;
  window_seconds: number | null;
  receive_bytes_per_second: number | null;
  send_bytes_per_second: number | null;
}

export interface StorageSample {
  scope: 'business_data_volume';
  status: 'available' | 'unavailable';
  sampled_at: string;
  used_bytes: number | null;
  available_bytes: number | null;
}

export interface HomeMetrics {
  network: NetworkSample;
  storage: StorageSample;
}

export interface ActiveConfig {
  domain: string;
  verified_at: number;
  instance_id: string;
  tunnel_id: string;
}

export interface PublicConfig {
  version: number;
  domain: string | null;
  active: ActiveConfig | null;
}

export interface ManualVerification {
  config_version: number;
  domain: string | null;
  status: 'not_checked' | 'reachable' | 'target_mismatch' | 'failed';
  checked_at: number | null;
}

export interface CheckResult {
  check: CheckKind;
  classification: Classification;
  issue_code: string | null;
  message: string;
  allowed_actions: Action[];
}

export interface OwnedResource {
  kind: ResourceKind;
  resource_id: string;
  ownership: 'created_by_task' | 'reused' | 'unknown';
}

export interface AdminTask {
  task_id: string;
  seq: number;
  config_version: number;
  kind: TaskKind;
  stage: TaskStage;
  classification: Classification;
  issue_code: string | null;
  allowed_actions: Action[];
  requires_confirmation: boolean;
  checks: CheckResult[];
  resources: OwnedResource[];
  message: string;
}

export interface CurrentTask {
  task: AdminTask | null;
}

export interface UpdatePlan {
  plan_id: string;
  running_sha: string;
  target_sha: string;
  expires_at: number;
}

export interface UpdateCheck {
  state: 'available' | 'up_to_date' | 'remote_unreachable' | 'version_unknown' |
    'local_diverged' | 'local_modified' | 'unavailable' | 'update_in_progress';
  running_sha: string | null;
  main_sha: string | null;
  plan: UpdatePlan | null;
}

export interface UpdateTask {
  plan_id: string;
  from_sha: string;
  target_sha: string;
  state: 'queued' | 'deploying' | 'succeeded' | 'failed' | 'rolled_back' | 'recovery_required';
  issue_code: 'interrupted' | 'target_changed' | 'source_unavailable' | 'preparation_failed' |
    'backup_failed' | 'startup_failed' | 'recovery_failed' | null;
}

export interface CurrentUpdate {
  running_sha: string | null;
  task: UpdateTask | null;
}

export interface ResourceIntent {
  kind: ResourceKind;
  operation: 'create' | 'reuse';
  name: string;
}

export interface ActionPlan {
  plan_id: string;
  config_version: number;
  digest: string;
  domain: string;
  target_service: string;
  resources: ResourceIntent[];
  public_scope: string[];
  risks: string[];
  requires_confirmation: true;
  expires_at: number;
}

export interface ErrorField {
  field?: string;
  code?: string;
  message?: string;
}

export interface ApiErrorBody {
  error: {
    code: string;
    message: string;
    fields: ErrorField[];
  };
}

/** Request body for the stage B authorization-resume seam (B/C addendum). */
export interface TaskAuthorizationRequest {
  management_token: string;
}

export interface InstanceIdentity {
  instance_id: string;
  public_key: string;
}

export interface InstanceBinding {
  identity: InstanceIdentity;
  domain: string;
  revision: number;
}

export interface FederationStatus {
  identity: InstanceIdentity;
  binding: InstanceBinding | null;
  peers: InstanceBinding[];
}

export type FederationBindingEventKind = 'peer_rebound' | 'peer_identity_conflict';

export interface FederationBindingEvent {
  sequence: number;
  kind: FederationBindingEventKind;
  recorded_at: number;
  previous: InstanceBinding;
  observed: InstanceBinding;
}

export interface FederationBindingEvents {
  items: FederationBindingEvent[];
  next_after_sequence: number;
  has_more: boolean;
}

export interface BindDomain {
  domain: string;
  expected_revision: number;
}

export interface PeerEndpoint {
  domain: string;
  instance_id: string;
}

export interface PeerSelector {
  instance_id: string;
}

export interface PeerQueueCount {
  instance_id: string;
  queued_count: number;
}

export interface PeerQueueCounts {
  peers: PeerQueueCount[];
}

export interface Invitation {
  invite_id: string;
  issuer: InstanceBinding;
  recipient_id: string;
  expires_at: number;
}

export interface SignedInvitation {
  payload: Invitation;
  signature: string;
}

export interface ConfirmInvitation {
  invitation: SignedInvitation;
  issuer_domain?: string | null;
}

export function isTerminalTask(task: AdminTask): boolean {
  return task.stage === 'finished';
}

export function isNonTerminalTask(task: AdminTask): boolean {
  return task.stage !== 'finished';
}
export interface AdminChatRecallSummary {
  conversation_id: string;
  message_id: string;
  position: number;
  status: 'recalled';
  recall: { recalled_by: string; recalled_by_name: string; recalled_at: string };
  has_original: boolean;
}

export interface AdminChatRecall extends AdminChatRecallSummary {
  original: Record<string, unknown> | null;
}

export interface AdminChatRecallPage {
  items: AdminChatRecallSummary[];
  next_before: number | null;
}

export interface IceSettings {
  stun_urls: string[];
  turn_urls: string[];
  turn_enabled: boolean;
  turn_ttl_seconds: number;
  allow_paired_relay: boolean;
  public_stun_enabled: boolean;
  public_turn_enabled: boolean;
}

export interface IceSettingsView extends IceSettings {
  revision: number;
  has_secret: boolean;
  managed_turn_groups: { urls: string[] }[];
  effective_stun_urls: string[];
  effective_turn_groups: { urls: string[]; source: 'managed' | 'public' }[];
}

export interface SaveIceSettings extends IceSettings {
  expected_revision: number;
  shared_secret?: string;
  clear_secret?: boolean;
  managed_turn_groups?: { urls: string[]; index?: number; shared_secret?: string }[];
}

export type IceProbeStage = 'dns' | 'transport' | 'certificate' | 'binding' | 'allocate' | 'relay';
export type IceProbeOutcome =
  | 'ok' | 'timeout' | 'refused' | 'unreachable' | 'certificate_rejected'
  | 'protocol_error' | 'credential_expired' | 'authentication_rejected'
  | 'udp_unavailable_tcp_ok';

export interface IceProbeResult {
  revision: number;
  endpoints: {
    url: string;
    transport: 'udp' | 'tcp';
    stages: { stage: IceProbeStage; outcome: IceProbeOutcome }[];
    outcome: IceProbeOutcome;
  }[];
}
