import { describe, expect, it, vi } from 'vitest';
import { AdminApiError } from '../src/api/client';
import { createFederationState } from '../src/stores/federation-state';
import {
  FakeApi,
  makeFederationStatus,
  makeInstanceBinding,
  makeSignedInvitation,
} from './helpers/fake-api';
import { deferred } from './helpers/state';

describe('federation pairing state', () => {
  it('loads unbound status and tracks identity and peers', async () => {
    const api = new FakeApi();
    const initial = makeFederationStatus({ binding: null, peers: [] });
    api.federationStatusResult = async () => initial;
    const state = createFederationState(api);

    const loaded = await state.loadStatus();

    expect(loaded).toEqual(initial);
    expect(state.loadState.value).toBe('ready');
    expect(state.bound.value).toBe(false);
    expect(state.revision.value).toBe(0);
    expect(state.identity.value).toEqual(initial.identity);
    expect(state.peers.value).toEqual([]);
  });

  it('marks unavailable on 503 instance_unavailable', async () => {
    const api = new FakeApi();
    api.federationStatusResult = async () => {
      throw new AdminApiError(503, 'instance_unavailable', '请先启动业务服务');
    };
    const state = createFederationState(api);

    expect(await state.loadStatus()).toBeNull();
    expect(state.loadState.value).toBe('unavailable');
    expect(state.unavailable.value).toBe(true);
    expect(state.errorCode.value).toBe('instance_unavailable');
    expect(state.error.value).toBe('请先启动业务服务');
  });

  it('resets and triggers onUnauthorized on 401', async () => {
    const api = new FakeApi();
    const onUnauthorized = vi.fn();
    const state = createFederationState(api, { onUnauthorized });
    await state.loadStatus();
    expect(state.status.value).not.toBeNull();

    api.bindFederationResult = async () => {
      throw new AdminApiError(401, 'unauthenticated', '管理会话已失效');
    };

    expect(await state.bindDomain('alpha.bb.test')).toBeNull();
    expect(onUnauthorized).toHaveBeenCalledTimes(1);
    expect(state.status.value).toBeNull();
    expect(state.loadState.value).toBe('idle');
  });

  it('binds first domain, re-verifies same domain, and clears stale invitation on migration', async () => {
    const api = new FakeApi();
    api.federationStatusResult = async () => makeFederationStatus({ binding: null, peers: [] });
    const state = createFederationState(api);
    await state.loadStatus();

    api.bindFederationResult = async (rev, domain) =>
      makeInstanceBinding({ domain, revision: rev + 1 });
    const bound = await state.bindDomain(' alpha.bb.test ');
    expect(bound?.revision).toBe(1);
    expect(api.calls.bindFederationDomain[0]).toEqual([0, 'alpha.bb.test']);
    expect(state.revision.value).toBe(1);

    await state.invitePeer('beta.bb.test', '4'.repeat(64));
    expect(state.lastInvitation.value).not.toBeNull();

    // Same-domain re-verification keeps revision and retains invitation.
    api.bindFederationResult = async (rev, domain) =>
      makeInstanceBinding({ domain, revision: rev });
    await state.bindDomain('alpha.bb.test');
    expect(state.revision.value).toBe(1);
    expect(state.lastInvitation.value).not.toBeNull();

    // Domain change bumps revision and clears unredeemed invitation.
    api.bindFederationResult = async (rev, domain) =>
      makeInstanceBinding({ domain, revision: rev + 1 });
    await state.bindDomain('new-alpha.bb.test');
    expect(state.revision.value).toBe(2);
    expect(state.lastInvitation.value).toBeNull();
  });

  it('refreshes status when bindDomain receives 409 binding_changed without erasing error', async () => {
    const api = new FakeApi();
    api.federationStatusResult = async () =>
      makeFederationStatus({ binding: makeInstanceBinding({ revision: 1 }) });
    const state = createFederationState(api);
    await state.loadStatus();

    const serverLatest = makeFederationStatus({
      binding: makeInstanceBinding({ domain: 'latest.bb.test', revision: 2 }),
    });
    api.bindFederationResult = async () => {
      throw new AdminApiError(409, 'binding_changed', '实例入口已变更，请读取最新状态后重试');
    };
    api.federationStatusResult = async () => serverLatest;

    expect(await state.bindDomain('other.bb.test')).toBeNull();
    expect(state.errorCode.value).toBe('binding_changed');
    expect(state.error.value).toContain('实例入口已变更');
    expect(state.status.value).toEqual(serverLatest);
    expect(state.revision.value).toBe(2);
  });

  it('confirms invitation, upserts sorted peers, and updates peer on refresh', async () => {
    const api = new FakeApi();
    const peerB = makeInstanceBinding({
      identity: { instance_id: 'b'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'beta.bb.test',
      revision: 1,
    });
    const peerA = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '3'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerB] });
    const state = createFederationState(api);
    await state.loadStatus();

    const invitation = makeSignedInvitation();
    api.confirmFederationResult = async () => peerA;
    const confirmed = await state.confirmInvitation(invitation, 'alpha.bb.test');

    expect(confirmed).toEqual(peerA);
    expect(state.lastConfirmedPeer.value).toEqual(peerA);
    expect(state.peers.value).toEqual([peerA, peerB]);

    const peerAUpdated = { ...peerA, domain: 'new-alpha.bb.test', revision: 2 };
    api.refreshFederationResult = async () => peerAUpdated;
    const refreshed = await state.refreshPeer(' new-alpha.bb.test ', peerA.identity.instance_id);

    expect(refreshed).toEqual(peerAUpdated);
    expect(state.lastRefreshedPeer.value).toEqual(peerAUpdated);
    expect(state.peers.value).toEqual([peerAUpdated, peerB]);
  });

  it('discards stale loadStatus responses that finish after a newer mutation or reset', async () => {
    const api = new FakeApi();
    const staleLoad = deferred<ReturnType<typeof makeFederationStatus>>();
    api.federationStatusResult = () => staleLoad.promise;
    const state = createFederationState(api);

    const pending = state.loadStatus();
    state.reset();
    staleLoad.resolve(makeFederationStatus());
    expect(await pending).toBeNull();
    expect(state.status.value).toBeNull();
    expect(state.loadState.value).toBe('idle');
  });

  it('prevents concurrent duplicate mutations while busy', async () => {
    const api = new FakeApi();
    const pendingBind = deferred<ReturnType<typeof makeInstanceBinding>>();
    api.bindFederationResult = () => pendingBind.promise;
    const state = createFederationState(api);

    const first = state.bindDomain('alpha.bb.test', 0);
    const second = state.bindDomain('alpha.bb.test', 0);
    expect(await second).toBeNull();
    expect(api.calls.bindFederationDomain).toHaveLength(1);

    pendingBind.resolve(makeInstanceBinding({ domain: 'alpha.bb.test', revision: 1 }));
    expect((await first)?.revision).toBe(1);
    expect(state.busy.value).toBeNull();
  });

  it('records 2B peer migration notices when loadStatus or refreshPeer observes a domain/revision change', async () => {
    const api = new FakeApi();
    const peerV1 = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    const peerV2 = { ...peerV1, domain: 'new-alpha.bb.test', revision: 2 };
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerV1] });
    const state = createFederationState(api, { now: () => 1_700_000_000_000 });
    await state.loadStatus();
    expect(state.rebindNotices.value).toEqual([]);

    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerV2] });
    await state.loadStatus();
    expect(state.rebindNotices.value).toEqual([
      {
        instanceId: peerV1.identity.instance_id,
        fromDomain: 'alpha.bb.test',
        toDomain: 'new-alpha.bb.test',
        revision: 2,
        via: 'auto',
        detectedAt: 1_700_000_000_000,
      },
    ]);

    state.dismissRebindNotice(peerV1.identity.instance_id);
    expect(state.rebindNotices.value).toEqual([]);
  });

  it('records keyConflict on 409 instance_identity_mismatch while keeping existing peer intact', async () => {
    const api = new FakeApi();
    const peerA = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'new-alpha.bb.test',
      revision: 2,
    });
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerA] });
    const state = createFederationState(api, { now: () => 1_700_000_000_000 });
    await state.loadStatus();

    api.refreshFederationResult = async () => {
      throw new AdminApiError(409, 'instance_identity_mismatch', '实例身份或签名与预期不符');
    };

    expect(await state.refreshPeer('alpha.bb.test', peerA.identity.instance_id)).toBeNull();
    expect(state.keyConflict.value).toEqual({
      action: 'refresh',
      domain: 'alpha.bb.test',
      expectedInstanceId: peerA.identity.instance_id,
      message: '实例身份或签名与预期不符',
      existingPeer: peerA,
      detectedAt: 1_700_000_000_000,
    });
    expect(state.peers.value).toEqual([peerA]);

    state.dismissConflict();
    expect(state.keyConflict.value).toBeNull();
  });

  it('paginates persistent federation events across reloads and distinguishes conflicts from trusted peers', async () => {
    const api = new FakeApi();
    const peerV1 = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    const peerV2 = { ...peerV1, domain: 'new-alpha.bb.test', revision: 2 };
    const charlie = makeInstanceBinding({
      identity: { instance_id: 'c'.repeat(64), public_key: '9'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerV2] });
    api.federationEventsResult = async (afterSequence) => {
      if (afterSequence === 0) {
        return {
          items: [
            {
              sequence: 1,
              kind: 'peer_rebound',
              recorded_at: 1_700_000_001,
              previous: peerV1,
              observed: peerV2,
            },
          ],
          next_after_sequence: 1,
          has_more: true,
        };
      }
      return {
        items: [
          {
            sequence: 2,
            kind: 'peer_identity_conflict',
            recorded_at: 1_700_000_002,
            previous: peerV2,
            observed: charlie,
          },
        ],
        next_after_sequence: 2,
        has_more: false,
      };
    };

    const state = createFederationState(api);
    await state.loadStatus();

    expect(api.calls.getFederationEvents).toEqual([
      [0, 50],
      [1, 50],
    ]);
    expect(state.peers.value).toEqual([peerV2]);
    expect(state.rebindNotices.value).toEqual([
      {
        instanceId: peerV2.identity.instance_id,
        fromDomain: 'alpha.bb.test',
        toDomain: 'new-alpha.bb.test',
        revision: 2,
        via: 'auto',
        detectedAt: 1_700_000_001_000,
        sequence: 1,
      },
    ]);
    expect(state.keyConflict.value).toEqual({
      action: 'refresh',
      domain: 'alpha.bb.test',
      expectedInstanceId: peerV2.identity.instance_id,
      observedInstanceId: charlie.identity.instance_id,
      message: 'alpha.bb.test 应答了与预期不一致的实例身份密钥',
      existingPeer: peerV2,
      detectedAt: 1_700_000_002_000,
      sequence: 2,
    });
    expect(state.bindingEvents.value.map((ev) => ev.sequence)).toEqual([2, 1]);

    // Dismissing hides the active banners in-session while keeping event history intact.
    state.dismissRebindNotice(peerV2.identity.instance_id);
    state.dismissConflict();
    await state.loadStatus();
    expect(state.rebindNotices.value).toEqual([]);
    expect(state.keyConflict.value).toBeNull();
    expect(state.bindingEvents.value).toHaveLength(2);
  });

  it('loads real per-peer queue counts and unpairs peer cleanly', async () => {
    const api = new FakeApi();
    const peerA = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerA] });
    api.federationQueueCountsResult = async () => ({
      peers: [{ instance_id: peerA.identity.instance_id, queued_count: 3 }],
    });

    const state = createFederationState(api);
    await state.loadStatus();

    expect(state.queueCountsByPeer.value).toEqual({
      [peerA.identity.instance_id]: 3,
    });

    const unpaired = await state.unpairPeer(peerA.identity.instance_id);
    expect(unpaired).toBe(true);
    expect(api.calls.unpairFederationPeer).toEqual([[peerA.identity.instance_id]]);
    expect(state.peers.value).toEqual([]);
    expect(state.queueCountsByPeer.value).toEqual({});
    expect(state.notice.value).toContain('主动解除');
  });
});
