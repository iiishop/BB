import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import { AdminApiError, createAdminApi, type AdminApi } from '../src/api/client';
import { createFederationState } from '../src/stores/federation-state';
import { pythonInvocation } from './helpers/python';

interface LiveEndpoints {
  a_admin: string;
  a_business: string;
  b_admin: string;
  b_business: string;
  c_admin: string;
}

const nativeFetch = globalThis.fetch.bind(globalThis);

function createBrowserOriginSession(baseUrl: string) {
  let cookieHeader: string | null = null;
  let csrfToken: string | null = null;

  const sameOriginFetch: typeof fetch = async (input, init) => {
    const rawUrl = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    const url = rawUrl.startsWith('/') ? `${baseUrl}${rawUrl}` : rawUrl;
    const headers = new Headers(init?.headers);
    const method = (init?.method ?? 'GET').toUpperCase();
    if (method !== 'GET') {
      headers.set('Origin', baseUrl);
    }
    if (init?.credentials === 'same-origin' && cookieHeader) {
      headers.set('Cookie', cookieHeader);
    }
    const response = await nativeFetch(url, { ...init, headers });
    const setCookie = response.headers.get('set-cookie');
    if (setCookie) {
      if (/max-age=0/i.test(setCookie)) {
        cookieHeader = null;
      } else {
        const pair = setCookie.split(';', 1)[0];
        if (pair) cookieHeader = pair;
      }
    }
    return response;
  };

  function createClient(): AdminApi {
    return createAdminApi(() => csrfToken, sameOriginFetch);
  }

  return {
    baseUrl,
    setCsrf: (token: string | null) => {
      csrfToken = token;
    },
    getCookie: () => cookieHeader,
    createClient,
  };
}

async function loginAndRotatePassword(
  session: ReturnType<typeof createBrowserOriginSession>,
  newPassword: string,
): Promise<AdminApi> {
  const api = session.createClient();
  const initial = await api.login('admin', 'admin');
  expect(initial.must_change_password).toBe(true);
  session.setCsrf(initial.csrf_token);
  await api.changePassword('admin', newPassword);
  session.setCsrf(null);
  const rotated = await api.login('admin', newPassword);
  expect(rotated.must_change_password).toBe(false);
  session.setCsrf(rotated.csrf_token);
  return api;
}

describe('federation API integration against real bb-admin and bb-server', () => {
  let child: ChildProcessWithoutNullStreams | null = null;
  let endpoints: LiveEndpoints;

  beforeAll(async () => {
    const { command, args, env } = pythonInvocation();
    const script = resolve(process.cwd(), 'tests/contract/federation_live_server.py');
    child = spawn(command, [...args, script], {
      cwd: process.cwd(),
      env,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    const proc = child;

    endpoints = await new Promise<LiveEndpoints>((resolveReady, rejectReady) => {
      let stderr = '';
      const timer = setTimeout(() => {
        rejectReady(new Error(`Timed out starting live federation servers. stderr:\n${stderr}`));
      }, 25_000);

      proc.stderr.on('data', (chunk: Buffer) => {
        stderr += chunk.toString('utf8');
      });

      proc.once('exit', (code) => {
        clearTimeout(timer);
        rejectReady(new Error(`Live federation harness exited (${code}). stderr:\n${stderr}`));
      });

      const lines = createInterface({ input: proc.stdout });
      lines.once('line', (line) => {
        clearTimeout(timer);
        lines.close();
        try {
          resolveReady(JSON.parse(line) as LiveEndpoints);
        } catch (err) {
          rejectReady(err);
        }
      });
    });
  }, 30_000);

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  afterAll(async () => {
    if (!child) return;
    const proc = child;
    child = null;
    await new Promise<void>((done) => {
      const timeout = setTimeout(() => {
        proc.kill('SIGKILL');
        done();
      }, 10_000);
      proc.once('exit', () => {
        clearTimeout(timeout);
        done();
      });
      proc.stdin.end();
    });
  }, 15_000);

  it('enforces auth, initial password change, CSRF/Origin protection and 503 instance_unavailable', async () => {
    const nodeC = createBrowserOriginSession(endpoints.c_admin);
    const apiC = nodeC.createClient();

    // 1. Unauthenticated access -> 401
    const unauth = (await apiC.getFederationStatus().catch((e: unknown) => e)) as AdminApiError;
    expect(unauth).toBeInstanceOf(AdminApiError);
    expect(unauth.status).toBe(401);
    expect(unauth.isUnauthenticated).toBe(true);

    // 2. Initial login with must_change_password=true -> 403 password_change_required
    const firstSession = await apiC.login('admin', 'admin');
    expect(firstSession.must_change_password).toBe(true);
    nodeC.setCsrf(firstSession.csrf_token);
    const pwRequired = (await apiC.getFederationStatus().catch((e: unknown) => e)) as AdminApiError;
    expect(pwRequired.status).toBe(403);
    expect(pwRequired.code).toBe('password_change_required');

    // 3. After password change, node C without started business DB returns 503 instance_unavailable
    await loginAndRotatePassword(nodeC, 'Synthetic-NodeC-Pass-123!');
    const stateC = createFederationState(apiC);
    expect(await stateC.loadStatus()).toBeNull();
    expect(stateC.loadState.value).toBe('unavailable');
    expect(stateC.unavailable.value).toBe(true);
    expect(stateC.errorCode.value).toBe('instance_unavailable');

    // 4. Missing X-BB-Admin / X-CSRF-Token / wrong Origin are rejected with 403
    const cookie = nodeC.getCookie();
    expect(cookie).toBeTruthy();

    const noAdminHeader = await nativeFetch(`${endpoints.c_admin}/admin/api/federation/binding`, {
      method: 'PUT',
      headers: {
        'Content-Type': 'application/json',
        Origin: endpoints.c_admin,
        'X-CSRF-Token': firstSession.csrf_token,
        Cookie: cookie!,
      },
      body: JSON.stringify({ domain: 'alpha.bb.test', expected_revision: 0 }),
    });
    expect(noAdminHeader.status).toBe(403);

    const badOrigin = await nativeFetch(`${endpoints.c_admin}/admin/api/federation/binding`, {
      method: 'PUT',
      headers: {
        'Content-Type': 'application/json',
        Origin: 'https://evil.example',
        'X-BB-Admin': '1',
        'X-CSRF-Token': firstSession.csrf_token,
        Cookie: cookie!,
      },
      body: JSON.stringify({ domain: 'alpha.bb.test', expected_revision: 0 }),
    });
    expect(badOrigin.status).toBe(403);

    // 5. Business listener never exposes /admin/api/federation (404)
    const bizRes = await nativeFetch(`${endpoints.a_business}/admin/api/federation`);
    expect(bizRes.status).toBe(404);
  });

  it('executes real A <-> B bind, invite, confirm, error branches and peer refresh via admin-ui client/store', async () => {
    const nodeA = createBrowserOriginSession(endpoints.a_admin);
    const nodeB = createBrowserOriginSession(endpoints.b_admin);
    const apiA = await loginAndRotatePassword(nodeA, 'Synthetic-NodeA-Pass-123!');
    const apiB = await loginAndRotatePassword(nodeB, 'Synthetic-NodeB-Pass-123!');

    const stateA = createFederationState(apiA);
    const stateB = createFederationState(apiB);

    // Unbound initial status
    const statusA0 = await stateA.loadStatus();
    const statusB0 = await stateB.loadStatus();
    expect(statusA0?.binding).toBeNull();
    expect(statusB0?.binding).toBeNull();
    expect(statusA0?.peers).toEqual([]);
    expect(statusB0?.peers).toEqual([]);
    expect(statusA0?.identity.instance_id).not.toBe(statusB0?.identity.instance_id);

    // 422 validation error when passing URL instead of bare domain
    expect(await stateA.bindDomain('https://alpha.bb.test', 0)).toBeNull();
    expect(stateA.errorCode.value).toBeTruthy();

    // 502 federation_https_unverified for unrouted domain
    expect(await stateA.bindDomain('unrouted.bb.test', 0)).toBeNull();
    expect(stateA.errorCode.value).toBe('federation_https_unverified');

    // Bind A -> alpha.bb.test (rev 1) and B -> beta.bb.test (rev 1)
    const a1 = await stateA.bindDomain('alpha.bb.test');
    expect(a1?.domain).toBe('alpha.bb.test');
    expect(a1?.revision).toBe(1);

    // Same-domain re-verification keeps revision 1
    const a1Again = await stateA.bindDomain('alpha.bb.test');
    expect(a1Again?.revision).toBe(1);

    // Stale expected_revision triggers 409 binding_changed
    expect(await stateA.bindDomain('new-alpha.bb.test', 0)).toBeNull();
    expect(stateA.errorCode.value).toBe('binding_changed');
    expect(stateA.revision.value).toBe(1);

    const b1 = await stateB.bindDomain('beta.bb.test');
    expect(b1?.domain).toBe('beta.bb.test');
    expect(b1?.revision).toBe(1);

    // Self-pairing rejected with 409 self_pairing
    expect(await stateA.invitePeer('alpha.bb.test', a1!.identity.instance_id)).toBeNull();
    expect(stateA.errorCode.value).toBe('self_pairing');

    // A invites B
    const invite = await stateA.invitePeer('beta.bb.test', b1!.identity.instance_id);
    expect(invite).not.toBeNull();
    expect(invite?.payload.issuer.identity.instance_id).toBe(a1!.identity.instance_id);
    expect(invite?.payload.recipient_id).toBe(b1!.identity.instance_id);

    // Tampered signature rejected with 409 instance_identity_mismatch
    expect(
      await stateB.confirmInvitation({
        ...invite!,
        signature: '0'.repeat(128),
      }),
    ).toBeNull();
    expect(stateB.errorCode.value).toBe('instance_identity_mismatch');

    // B confirms A's invitation
    const pairedA = await stateB.confirmInvitation(invite!);
    expect(pairedA).toEqual(a1);
    expect(stateB.peers.value).toEqual([a1]);

    // A now sees B in peers
    await stateA.loadStatus();
    expect(stateA.peers.value).toEqual([b1]);

    // Re-inviting already-paired peer returns 409 already_paired
    expect(await stateA.invitePeer('beta.bb.test', b1!.identity.instance_id)).toBeNull();
    expect(stateA.errorCode.value).toBe('already_paired');

    // Unknown peer refresh returns 403 peer_required
    expect(await stateB.refreshPeer('alpha.bb.test', 'f'.repeat(64))).toBeNull();
    expect(stateB.errorCode.value).toBe('peer_required');

    // A migrates to new-alpha.bb.test (rev 2)
    const a2 = await stateA.bindDomain('new-alpha.bb.test');
    expect(a2?.domain).toBe('new-alpha.bb.test');
    expect(a2?.revision).toBe(2);

    // B refreshes A via explicit peer refresh (also verifies issuer_domain override path)
    const refreshedA = await stateB.refreshPeer('new-alpha.bb.test', a1!.identity.instance_id);
    expect(refreshedA).toEqual(a2);
    expect(stateB.peers.value).toEqual([a2]);

    // Confirming with explicit issuer_domain against new domain also returns a2
    const reconfirmedA = await stateB.confirmInvitation(invite!, 'new-alpha.bb.test');
    expect(reconfirmedA).toEqual(a2);

    // Refreshing A with beta.bb.test (wrong key at domain) fails with 409 instance_identity_mismatch
    expect(await stateB.refreshPeer('beta.bb.test', a1!.identity.instance_id)).toBeNull();
    expect(stateB.errorCode.value).toBe('instance_identity_mismatch');
  }, 20_000);
});
