import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  ACTION_LABELS,
  CHECK_LABELS,
  CLASSIFICATION_LABELS,
  MANUAL_VERIFICATION_STATUS,
  STAGE_LABELS,
} from '../src/lib/labels';
import { HOME_METRICS } from './helpers/fake-api';

interface Schema {
  required?: string[];
  properties?: Record<string, {
    const?: string | boolean;
    enum?: string[];
    format?: string;
    pattern?: string;
    items?: { enum?: string[] };
    anyOf?: { type?: string }[];
  }>;
}

interface OperationParameter {
  name: string;
  in: string;
  required?: boolean;
  schema?: { const?: string };
}

interface Operation {
  security?: Array<Record<string, string[]>>;
  responses?: Record<string, { content?: { 'application/json'?: { schema?: { $ref?: string } } } }>;
  'x-implementation-stage'?: string;
  parameters?: OperationParameter[];
}

const contract = JSON.parse(
  readFileSync(resolve(process.cwd(), '../server/contract/admin-openapi.json'), 'utf8'),
) as {
  'x-bb-admin-contract'?: string;
  paths: Record<string, Record<string, Operation>>;
  components: { schemas: Record<string, Schema> };
};

function schema(name: string): Schema {
  const found = contract.components.schemas[name];
  if (!found) throw new Error(`missing contract schema ${name}`);
  return found;
}

function sorted(values: Iterable<string>): string[] {
  return [...values].sort();
}

describe('management wire contract (server/contract/admin-openapi.json)', () => {
  it('uses cookie-guarded recall list and detail, including a nullable original', () => {
    const list = contract.paths['/admin/api/chat/recalls']?.get;
    const detail = contract.paths['/admin/api/chat/recalls/{conversation_id}/{message_id}']?.get;
    expect(list?.security).toEqual([{ AdminCookie: [] }]);
    expect(detail?.security).toEqual(list?.security);
    expect(list?.parameters?.map(({ name, in: location }) => [name, location])).toEqual([
      ['conversation_id', 'query'], ['before', 'query'], ['limit', 'query'],
    ]);
    expect(detail?.parameters?.map(({ name, in: location }) => [name, location])).toEqual([
      ['conversation_id', 'path'], ['message_id', 'path'],
    ]);
    expect(list?.responses?.['200']?.content?.['application/json']?.schema?.$ref).toBe(
      '#/components/schemas/AdminChatRecallPage',
    );
    expect(detail?.responses?.['200']?.content?.['application/json']?.schema?.$ref).toBe(
      '#/components/schemas/AdminChatRecall',
    );
    expect(schema('AdminChatRecall').properties?.original?.anyOf?.map(({ type }) => type)).toEqual(['object', 'null']);
    expect(schema('AdminChatRecall').properties?.status?.const).toBe('recalled');
    expect(schema('RecallInfo').required).toEqual(['recalled_by', 'recalled_by_name', 'recalled_at']);
  });

  it('keeps the paths and implementation stages the UI consumes', () => {
    const operations = Object.entries(contract.paths).flatMap(([path, methods]) =>
      Object.entries(methods).map(([method, operation]) => ({
        key: `${method.toUpperCase()} ${path}`,
        stage: operation['x-implementation-stage'],
      })),
    );
    const stages = new Map(operations.map((operation) => [operation.key, operation.stage]));

    expect(stages.get('POST /admin/api/login')).toBe('A');
    expect(stages.get('GET /admin/api/session')).toBe('A');
    expect(stages.get('POST /admin/api/password')).toBe('A');
    expect(stages.get('POST /admin/api/logout')).toBe('A');
    expect(stages.get('GET /admin/api/public-config')).toBe('B');
    expect(stages.get('PUT /admin/api/public-config')).toBe('B');
    expect(stages.get('GET /admin/api/public-config/verification')).toBe('B');
    expect(stages.get('POST /admin/api/public-config/verification')).toBe('B');
    expect(stages.get('POST /admin/api/probes')).toBe('B');
    expect(stages.get('POST /admin/api/plans')).toBe('B');
    expect(stages.get('POST /admin/api/executions')).toBe('B');
    expect(stages.get('GET /admin/api/tasks/current')).toBe('B');
    expect(stages.get('GET /admin/api/tasks/{task_id}')).toBe('B');
    expect(stages.get('GET /admin/api/tasks/{task_id}/events')).toBe('B');
    expect(stages.get('GET /admin/api/federation')).toBe('A');
    expect(stages.get('PUT /admin/api/federation/binding')).toBe('A');
    expect(stages.get('POST /admin/api/federation/invitations')).toBe('A');
    expect(stages.get('POST /admin/api/federation/confirm')).toBe('A');
    expect(stages.get('POST /admin/api/federation/peers/refresh')).toBe('A');
    expect(contract['x-bb-admin-contract']).toBe('1.3.0');
  });

  it('enforces Origin, X-BB-Admin and X-CSRF-Token headers on federation mutations', () => {
    const mutations = [
      ['put', '/admin/api/federation/binding'],
      ['post', '/admin/api/federation/invitations'],
      ['post', '/admin/api/federation/confirm'],
      ['post', '/admin/api/federation/peers/refresh'],
    ] as const;
    for (const [method, path] of mutations) {
      const params = contract.paths[path]?.[method]?.parameters ?? [];
      const byName = new Map(params.map((item) => [item.name, item]));
      expect(byName.get('Origin')?.required, `${method} ${path} Origin`).toBe(true);
      expect(byName.get('X-BB-Admin')?.required, `${method} ${path} X-BB-Admin`).toBe(true);
      expect(byName.get('X-BB-Admin')?.schema?.const, `${method} ${path} X-BB-Admin`).toBe('1');
      expect(byName.get('X-CSRF-Token')?.required, `${method} ${path} X-CSRF-Token`).toBe(true);
    }
  });

  it('matches the UI snapshot types field-for-field', () => {
    expect(sorted(Object.keys(schema('AdminSession').properties ?? {}))).toEqual(
      sorted(['username', 'must_change_password', 'csrf_token', 'expires_at']),
    );
    expect(sorted(Object.keys(schema('PublicConfig').properties ?? {}))).toEqual(
      sorted(['version', 'domain', 'active']),
    );
    expect(sorted(Object.keys(schema('ActiveConfig').properties ?? {}))).toEqual(
      sorted(['domain', 'verified_at', 'instance_id', 'tunnel_id']),
    );
    expect(sorted(schema('ManualVerification').required ?? [])).toEqual(
      sorted(['config_version', 'domain', 'status', 'checked_at']),
    );
    expect(schema('ManualVerificationStart').required).toEqual(['expected_version']);
    expect(sorted(Object.keys(schema('AdminTask').properties ?? {}))).toEqual(
      sorted([
        'task_id',
        'seq',
        'config_version',
        'kind',
        'stage',
        'classification',
        'issue_code',
        'allowed_actions',
        'requires_confirmation',
        'checks',
        'resources',
        'message',
      ]),
    );
    expect(sorted(Object.keys(schema('CheckResult').properties ?? {}))).toEqual(
      sorted(['check', 'classification', 'issue_code', 'message', 'allowed_actions']),
    );
    expect(sorted(Object.keys(schema('ActionPlan').properties ?? {}))).toEqual(
      sorted([
        'plan_id',
        'config_version',
        'digest',
        'domain',
        'target_service',
        'resources',
        'public_scope',
        'risks',
        'requires_confirmation',
        'expires_at',
      ]),
    );
    expect(sorted(Object.keys(schema('CurrentTask').properties ?? {}))).toEqual(['task']);
    expect(sorted(Object.keys(schema('InstanceIdentity').properties ?? {}))).toEqual(
      sorted(['instance_id', 'public_key']),
    );
    expect(sorted(Object.keys(schema('InstanceBinding').properties ?? {}))).toEqual(
      sorted(['identity', 'domain', 'revision']),
    );
    expect(sorted(Object.keys(schema('FederationStatus').properties ?? {}))).toEqual(
      sorted(['identity', 'binding', 'peers']),
    );
    expect(sorted(Object.keys(schema('BindDomain').properties ?? {}))).toEqual(
      sorted(['domain', 'expected_revision']),
    );
    expect(sorted(Object.keys(schema('PeerEndpoint').properties ?? {}))).toEqual(
      sorted(['domain', 'instance_id']),
    );
    expect(sorted(Object.keys(schema('Invitation').properties ?? {}))).toEqual(
      sorted(['invite_id', 'issuer', 'recipient_id', 'expires_at']),
    );
    expect(sorted(Object.keys(schema('Signed_Invitation_').properties ?? {}))).toEqual(
      sorted(['payload', 'signature']),
    );
    expect(sorted(Object.keys(schema('ConfirmInvitation').properties ?? {}))).toEqual(
      sorted(['invitation', 'issuer_domain']),
    );
    expect(sorted(Object.keys(schema('FederationBindingEvent').properties ?? {}))).toEqual(
      sorted(['sequence', 'kind', 'recorded_at', 'previous', 'observed']),
    );
    expect(sorted(Object.keys(schema('FederationBindingEvents').properties ?? {}))).toEqual(
      sorted(['items', 'next_after_sequence', 'has_more']),
    );
    expect(sorted(Object.keys(schema('PeerSelector').properties ?? {}))).toEqual(['instance_id']);
    expect(sorted(Object.keys(schema('PeerQueueCount').properties ?? {}))).toEqual(
      sorted(['instance_id', 'queued_count']),
    );
    expect(sorted(Object.keys(schema('PeerQueueCounts').properties ?? {}))).toEqual(['peers']);
  });

  it('keeps federation required fields identical to the OpenAPI contract', () => {
    expect(sorted(schema('InstanceIdentity').required ?? [])).toEqual(
      sorted(['instance_id', 'public_key']),
    );
    expect(sorted(schema('InstanceBinding').required ?? [])).toEqual(
      sorted(['identity', 'domain', 'revision']),
    );
    expect(sorted(schema('FederationStatus').required ?? [])).toEqual(
      sorted(['identity', 'binding', 'peers']),
    );
    expect(sorted(schema('BindDomain').required ?? [])).toEqual(
      sorted(['domain', 'expected_revision']),
    );
    expect(sorted(schema('PeerEndpoint').required ?? [])).toEqual(
      sorted(['domain', 'instance_id']),
    );
    expect(sorted(schema('Invitation').required ?? [])).toEqual(
      sorted(['invite_id', 'issuer', 'recipient_id', 'expires_at']),
    );
    expect(sorted(schema('Signed_Invitation_').required ?? [])).toEqual(
      sorted(['payload', 'signature']),
    );
    expect(sorted(schema('ConfirmInvitation').required ?? [])).toEqual(['invitation']);
    expect(sorted(schema('FederationBindingEvent').required ?? [])).toEqual(
      sorted(['sequence', 'kind', 'recorded_at', 'previous', 'observed']),
    );
    expect(sorted(schema('FederationBindingEvents').required ?? [])).toEqual(
      sorted(['items', 'next_after_sequence', 'has_more']),
    );
    expect(sorted(schema('FederationBindingEvent').properties?.kind?.enum ?? [])).toEqual(
      sorted(['peer_rebound', 'peer_identity_conflict']),
    );
  });

  it('matches the authenticated Home read and sample fixtures to OpenAPI', () => {
    const operation = contract.paths['/admin/api/home-metrics']?.get;
    expect(operation?.security).toEqual([{ AdminCookie: [] }]);
    expect(operation?.responses?.['200']?.content?.['application/json']?.schema?.$ref)
      .toBe('#/components/schemas/HomeMetrics');
    expect(sorted(schema('HomeMetrics').required ?? [])).toEqual(sorted(Object.keys(HOME_METRICS)));
    for (const [name, sample, statuses] of [
      ['NetworkSample', HOME_METRICS.network, ['available', 'unavailable', 'warming_up']],
      ['StorageSample', HOME_METRICS.storage, ['available', 'unavailable']],
    ] as const) {
      const definition = schema(name);
      expect(sorted(definition.required ?? [])).toEqual(sorted(Object.keys(sample)));
      expect(definition.properties?.scope?.const).toBe(sample.scope);
      expect(definition.properties?.sampled_at?.format).toBe('date-time');
      expect(sorted(definition.properties?.status?.enum ?? [])).toEqual(sorted(statuses));
    }
  });

  it('keeps classification, stage, action and check vocabularies identical', () => {
    const task = schema('AdminTask').properties ?? {};
    expect(sorted(task.classification?.enum ?? [])).toEqual(sorted(Object.keys(CLASSIFICATION_LABELS)));
    expect(sorted(task.stage?.enum ?? [])).toEqual(sorted(Object.keys(STAGE_LABELS)));
    expect(sorted(task.allowed_actions?.items?.enum ?? [])).toEqual(sorted(Object.keys(ACTION_LABELS)));
    const check = schema('CheckResult').properties ?? {};
    expect(sorted(check.check?.enum ?? [])).toEqual(sorted(Object.keys(CHECK_LABELS)));
    expect(sorted(schema('ManualVerification').properties?.status?.enum ?? [])).toEqual(
      sorted(Object.keys(MANUAL_VERIFICATION_STATUS)),
    );
  });

  it('requires the canonical UUID idempotency key on plan execution', () => {
    const planExecute = schema('PlanExecute').properties ?? {};
    expect(planExecute.idempotency_key?.format).toBe('uuid');
    expect(sorted(schema('PlanExecute').required ?? [])).toContain('idempotency_key');
  });

  it('keeps local update reads and exact plan confirmation on the management contract', () => {
    const paths = contract.paths;
    expect(paths['/admin/api/updates/current']?.get?.['x-implementation-stage']).toBe('DEA-539');
    expect(paths['/admin/api/updates/check']?.post?.['x-implementation-stage']).toBe('DEA-539');
    expect(paths['/admin/api/updates']?.post?.['x-implementation-stage']).toBe('DEA-539');
    expect(schema('UpdateCheckRequest').properties).toEqual({});
    expect(sorted(schema('UpdateExecute').required ?? [])).toEqual(['confirmed', 'plan_id', 'target_sha']);
    expect(schema('UpdateExecute').properties?.confirmed?.const).toBe(true);
    expect(schema('UpdateExecute').properties?.plan_id?.format).toBe('uuid');
    expect(schema('UpdateExecute').properties?.target_sha?.pattern).toBe('^[0-9a-f]{40}$');
    expect(sorted(schema('UpdateCheck').required ?? [])).toEqual(['main_sha', 'plan', 'running_sha', 'state']);
    expect(sorted(schema('UpdatePlan').required ?? [])).toEqual(['expires_at', 'plan_id', 'running_sha', 'target_sha']);
    expect(sorted(schema('CurrentUpdate').required ?? [])).toEqual(['running_sha', 'task']);
    expect(sorted(schema('UpdateTask').required ?? [])).toEqual(['from_sha', 'issue_code', 'plan_id', 'state', 'target_sha']);
  });

  it('requires the session fields the UI relies on after a refresh', () => {
    expect(sorted(schema('AdminSession').required ?? [])).toEqual(
      sorted(['must_change_password', 'csrf_token', 'expires_at']),
    );
    expect(sorted(schema('CurrentTask').required ?? [])).toEqual(['task']);
    expect(sorted(schema('AdminTask').required ?? [])).toEqual(
      sorted(Object.keys(schema('AdminTask').properties ?? {})),
    );
    expect(sorted(schema('ActionPlan').required ?? [])).toEqual(
      sorted([
        'plan_id',
        'config_version',
        'digest',
        'domain',
        'target_service',
        'resources',
        'public_scope',
        'risks',
        'expires_at',
      ]),
    );
  });
});
