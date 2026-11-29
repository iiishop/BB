import { execFileSync } from 'node:child_process';
import { resolve } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  AdminApiError,
  buildBindDomainBody,
  buildConfirmInvitationBody,
  buildPeerEndpointBody,
  createAdminApi,
} from '../src/api/client';
import { makeFederationStatus, makeInstanceBinding, makeSignedInvitation } from './helpers/fake-api';
import { pythonInvocation } from './helpers/python';

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

function validateWithFederationDto(
  cases: { name: string; model: 'BindDomain' | 'PeerEndpoint' | 'ConfirmInvitation'; body: unknown }[],
) {
  const { command, args, env } = pythonInvocation();
  const output = execFileSync(
    command,
    [...args, resolve(process.cwd(), 'tests/contract/validate_federation_bodies.py')],
    {
      cwd: process.cwd(),
      env,
      input: JSON.stringify({ cases }),
      encoding: 'utf8',
      timeout: 120_000,
    },
  );
  return JSON.parse(output) as {
    results: { name: string; valid: boolean; errors: { loc: string[]; type: string }[] }[];
  };
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe('federation management API client', () => {
  it('reads GET /admin/api/federation with same-origin cookie and no mutation headers', async () => {
    const status = makeFederationStatus({ binding: null, peers: [] });
    const fetchMock = vi.fn(async () => jsonResponse(status));
    vi.stubGlobal('fetch', fetchMock);
    const api = createAdminApi(() => 'csrf-secret');

    const result = await api.getFederationStatus();

    expect(result).toEqual(status);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    const headers = init.headers as Record<string, string>;
    expect(url).toBe('/admin/api/federation');
    expect(init.method).toBe('GET');
    expect(init.credentials).toBe('same-origin');
    expect(init.cache).toBe('no-store');
    expect(headers['X-BB-Admin']).toBeUndefined();
    expect(headers['X-CSRF-Token']).toBeUndefined();
  });

  it('sends PUT /admin/api/federation/binding with CSRF and X-BB-Admin headers', async () => {
    const binding = makeInstanceBinding({ domain: 'alpha.bb.test', revision: 1 });
    const fetchMock = vi.fn(async () => jsonResponse(binding));
    vi.stubGlobal('fetch', fetchMock);
    const api = createAdminApi(() => 'csrf-bind');

    const result = await api.bindFederationDomain(0, 'alpha.bb.test');

    expect(result).toEqual(binding);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    const headers = init.headers as Record<string, string>;
    expect(url).toBe('/admin/api/federation/binding');
    expect(init.method).toBe('PUT');
    expect(init.credentials).toBe('same-origin');
    expect(headers['Content-Type']).toBe('application/json');
    expect(headers['X-BB-Admin']).toBe('1');
    expect(headers['X-CSRF-Token']).toBe('csrf-bind');
    expect(JSON.parse(String(init.body))).toEqual({
      domain: 'alpha.bb.test',
      expected_revision: 0,
    });
  });

  it('sends POST /admin/api/federation/invitations with peer domain and instance_id', async () => {
    const invitation = makeSignedInvitation();
    const fetchMock = vi.fn(async () => jsonResponse(invitation));
    vi.stubGlobal('fetch', fetchMock);
    const api = createAdminApi(() => 'csrf-invite');

    const peerId = '4'.repeat(64);
    const result = await api.inviteFederationPeer('beta.bb.test', peerId);

    expect(result).toEqual(invitation);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    const headers = init.headers as Record<string, string>;
    expect(url).toBe('/admin/api/federation/invitations');
    expect(init.method).toBe('POST');
    expect(headers['X-BB-Admin']).toBe('1');
    expect(headers['X-CSRF-Token']).toBe('csrf-invite');
    expect(JSON.parse(String(init.body))).toEqual({
      domain: 'beta.bb.test',
      instance_id: peerId,
    });
  });

  it('sends POST /admin/api/federation/confirm omitting empty issuer_domain and including non-empty override', async () => {
    const invitation = makeSignedInvitation();
    const peer = makeInstanceBinding({ domain: 'new-alpha.bb.test', revision: 2 });
    const captured: unknown[] = [];
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_url: string, init: RequestInit) => {
        captured.push(JSON.parse(String(init.body)));
        return jsonResponse(peer);
      }),
    );
    const api = createAdminApi(() => 'csrf-confirm');

    await api.confirmFederationInvitation(invitation);
    await api.confirmFederationInvitation(invitation, '   ');
    await api.confirmFederationInvitation(invitation, ' new-alpha.bb.test ');

    expect(captured[0]).toEqual({ invitation });
    expect(captured[0]).not.toHaveProperty('issuer_domain');
    expect(captured[1]).toEqual({ invitation });
    expect(captured[1]).not.toHaveProperty('issuer_domain');
    expect(captured[2]).toEqual({ invitation, issuer_domain: 'new-alpha.bb.test' });
  });

  it('sends POST /admin/api/federation/peers/refresh with target endpoint', async () => {
    const peerId = '6'.repeat(64);
    const refreshed = makeInstanceBinding({
      identity: { instance_id: peerId, public_key: '7'.repeat(64) },
      domain: 'moved.bb.test',
      revision: 3,
    });
    const fetchMock = vi.fn(async () => jsonResponse(refreshed));
    vi.stubGlobal('fetch', fetchMock);
    const api = createAdminApi(() => 'csrf-refresh');

    const result = await api.refreshFederationPeer('moved.bb.test', peerId);

    expect(result).toEqual(refreshed);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    const headers = init.headers as Record<string, string>;
    expect(url).toBe('/admin/api/federation/peers/refresh');
    expect(init.method).toBe('POST');
    expect(headers['X-BB-Admin']).toBe('1');
    expect(headers['X-CSRF-Token']).toBe('csrf-refresh');
    expect(JSON.parse(String(init.body))).toEqual({
      domain: 'moved.bb.test',
      instance_id: peerId,
    });
  });

  it('maps 403, 409, 422, 502 and 503 instance_unavailable errors cleanly', async () => {
    const responses = [
      jsonResponse(
        { error: { code: 'instance_unavailable', message: '请先启动业务服务', fields: [] } },
        503,
      ),
      jsonResponse(
        { error: { code: 'federation_https_unverified', message: '无法通过 HTTPS 验证实例入口', fields: [] } },
        502,
      ),
      jsonResponse(
        { error: { code: 'binding_changed', message: '实例入口已变更，请读取最新状态后重试', fields: [] } },
        409,
      ),
      jsonResponse(
        { error: { code: 'invitation_rejected', message: '实例邀请与接受方不匹配', fields: [] } },
        403,
      ),
      jsonResponse(
        {
          error: {
            code: 'validation_error',
            message: '输入格式错误',
            fields: [{ field: 'domain', code: 'string_pattern_mismatch', message: '域名格式无效' }],
          },
        },
        422,
      ),
    ];
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => responses.shift()!),
    );
    const api = createAdminApi(() => 'csrf-err');

    const err503 = (await api.getFederationStatus().catch((cause: unknown) => cause)) as AdminApiError;
    expect(err503).toBeInstanceOf(AdminApiError);
    expect(err503.status).toBe(503);
    expect(err503.code).toBe('instance_unavailable');
    expect(err503.isInstanceUnavailable).toBe(true);

    const err502 = (await api.bindFederationDomain(0, 'bad.bb.test').catch((cause: unknown) => cause)) as AdminApiError;
    expect(err502.status).toBe(502);
    expect(err502.code).toBe('federation_https_unverified');

    const err409 = (await api.bindFederationDomain(0, 'alpha.bb.test').catch((cause: unknown) => cause)) as AdminApiError;
    expect(err409.status).toBe(409);
    expect(err409.code).toBe('binding_changed');

    const err403 = (await api.confirmFederationInvitation(makeSignedInvitation()).catch((cause: unknown) => cause)) as AdminApiError;
    expect(err403.status).toBe(403);
    expect(err403.code).toBe('invitation_rejected');

    const err422 = (await api.inviteFederationPeer('bad', '0'.repeat(64)).catch((cause: unknown) => cause)) as AdminApiError;
    expect(err422.status).toBe(422);
    expect(err422.fields).toEqual([
      { field: 'domain', code: 'string_pattern_mismatch', message: '域名格式无效' },
    ]);
  });

  it('validates actual request bodies against canonical bb_auth_contract.federation DTOs', () => {
    const invitation = makeSignedInvitation();
    const { results } = validateWithFederationDto([
      {
        name: 'bind-valid',
        model: 'BindDomain',
        body: buildBindDomainBody(0, 'alpha.bb.test'),
      },
      {
        name: 'bind-url-rejected',
        model: 'BindDomain',
        body: buildBindDomainBody(0, 'https://alpha.bb.test'),
      },
      {
        name: 'bind-negative-revision-rejected',
        model: 'BindDomain',
        body: buildBindDomainBody(-1, 'alpha.bb.test'),
      },
      {
        name: 'peer-valid',
        model: 'PeerEndpoint',
        body: buildPeerEndpointBody('beta.bb.test', 'a'.repeat(64)),
      },
      {
        name: 'peer-bad-id-rejected',
        model: 'PeerEndpoint',
        body: buildPeerEndpointBody('beta.bb.test', 'not-hex'),
      },
      {
        name: 'confirm-without-override',
        model: 'ConfirmInvitation',
        body: buildConfirmInvitationBody(invitation),
      },
      {
        name: 'confirm-with-override',
        model: 'ConfirmInvitation',
        body: buildConfirmInvitationBody(invitation, 'new-alpha.bb.test'),
      },
      {
        name: 'confirm-bad-override-rejected',
        model: 'ConfirmInvitation',
        body: buildConfirmInvitationBody(invitation, 'https://new-alpha.bb.test'),
      },
    ]);

    const byName = new Map(results.map((item) => [item.name, item]));
    expect(byName.get('bind-valid')?.valid).toBe(true);
    expect(byName.get('bind-url-rejected')?.valid).toBe(false);
    expect(byName.get('bind-url-rejected')?.errors[0]?.loc).toEqual(['domain']);
    expect(byName.get('bind-negative-revision-rejected')?.valid).toBe(false);
    expect(byName.get('bind-negative-revision-rejected')?.errors[0]?.loc).toEqual(['expected_revision']);
    expect(byName.get('peer-valid')?.valid).toBe(true);
    expect(byName.get('peer-bad-id-rejected')?.valid).toBe(false);
    expect(byName.get('peer-bad-id-rejected')?.errors[0]?.loc).toEqual(['instance_id']);
    expect(byName.get('confirm-without-override')?.valid).toBe(true);
    expect(byName.get('confirm-with-override')?.valid).toBe(true);
    expect(byName.get('confirm-bad-override-rejected')?.valid).toBe(false);
    expect(byName.get('confirm-bad-override-rejected')?.errors[0]?.loc).toEqual(['issuer_domain']);
  });
});
