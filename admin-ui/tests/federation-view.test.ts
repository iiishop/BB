import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { flushPromises, mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { AdminApiError } from '../src/api/client';
import FederationView from '../src/views/FederationView.vue';
import { createAdminState } from '../src/stores/admin-state';
import { createFederationState } from '../src/stores/federation-state';
import { ADMIN_STATE, FEDERATION_STATE } from '../src/stores/context';
import {
  FakeApi,
  makeFederationStatus,
  makeInstanceBinding,
  makeSignedInvitation,
} from './helpers/fake-api';

function mountFederationView(api: FakeApi) {
  const adminState = createAdminState(() => api);
  const federationState = createFederationState(api);
  const wrapper = mount(FederationView, {
    attachTo: document.body,
    global: {
      provide: {
        [ADMIN_STATE]: adminState,
        [FEDERATION_STATE]: federationState,
      },
      stubs: { teleport: true, Teleport: true },
    },
  });
  return { wrapper, adminState, federationState };
}

describe('FederationView', () => {
  it('renders 503 instance_unavailable notice when business DB is not started', async () => {
    const api = new FakeApi();
    api.federationStatusResult = async () => {
      throw new AdminApiError(503, 'instance_unavailable', '请先启动业务服务');
    };
    const { wrapper } = mountFederationView(api);
    await flushPromises();

    expect(wrapper.text()).toContain('业务服务尚未就绪');
    expect(wrapper.text()).toContain('503 instance_unavailable');
    wrapper.unmount();
  });

  it('enforces 4-word SAS and checkbox verification gate before confirming an invitation', async () => {
    const api = new FakeApi();
    const localId = '4'.repeat(64);
    const localBinding = makeInstanceBinding({
      identity: { instance_id: localId, public_key: '8'.repeat(64) },
      domain: 'beta.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () =>
      makeFederationStatus({
        identity: localBinding.identity,
        binding: localBinding,
        peers: [],
      });

    const invitation = makeSignedInvitation();
    const pairedPeer = invitation.payload.issuer;
    api.confirmFederationResult = async () => pairedPeer;

    const { wrapper } = mountFederationView(api);
    await flushPromises();

    await wrapper.find('#accept-json-input').setValue(JSON.stringify(invitation));
    await flushPromises();

    expect(wrapper.text()).toContain('待你核对');
    expect(wrapper.text()).toContain('alpha.bb.test');

    await wrapper.findAll('button').find((btn) => btn.text().includes('核对并接受'))?.trigger('click');
    await flushPromises();

    const findConfirmButton = () =>
      wrapper.findAll('button').find((btn) => btn.text().includes('接受并互联'));
    expect((findConfirmButton()?.element as HTMLButtonElement).disabled).toBe(true);

    const checkbox = wrapper.find('.fed-ckrow input[type="checkbox"]');
    expect((checkbox.element as HTMLInputElement).disabled).toBe(false);
    await checkbox.setValue(true);
    await flushPromises();
    expect((checkbox.element as HTMLInputElement).checked).toBe(true);
    const enabledConfirm = findConfirmButton();
    expect((enabledConfirm?.element as HTMLButtonElement).disabled).toBe(false);

    await enabledConfirm?.trigger('click');
    await flushPromises();

    expect(api.calls.confirmFederationInvitation).toHaveLength(1);
    expect(wrapper.text()).toContain('配对完成');
    expect(wrapper.text()).toContain('已互联 · 1');
    wrapper.unmount();
  });

  it('displays 2B automatic migration banner and key mismatch conflict warning', async () => {
    const api = new FakeApi();
    const peerV1 = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    const peerV2 = { ...peerV1, domain: 'new-alpha.bb.test', revision: 2 };
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerV1] });

    const { wrapper, federationState } = mountFederationView(api);
    await flushPromises();

    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerV2] });
    await federationState.loadStatus();
    await flushPromises();

    expect(wrapper.text()).toContain('已自动切换入口（2B 换域通知）');
    expect(wrapper.text()).toContain('alpha.bb.test');
    expect(wrapper.text()).toContain('new-alpha.bb.test');

    api.refreshFederationResult = async () => {
      throw new AdminApiError(409, 'instance_identity_mismatch', '实例身份或签名与预期不符');
    };
    await federationState.refreshPeer('alpha.bb.test', peerV1.identity.instance_id);
    await flushPromises();

    expect(wrapper.text()).toContain('旧地址或目标入口已由另一实例应答');
    expect(wrapper.text()).toContain('异钥 · 已隔离');
    expect(wrapper.text()).toContain('409 instance_identity_mismatch');
    wrapper.unmount();
  });

  it('keeps signed issuing domain for 4-word SAS even when issuer_domain override is entered', async () => {
    const api = new FakeApi();
    const localBinding = makeInstanceBinding({
      identity: { instance_id: '4'.repeat(64), public_key: '8'.repeat(64) },
      domain: 'beta.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () =>
      makeFederationStatus({
        identity: localBinding.identity,
        binding: localBinding,
        peers: [],
      });

    const { computeSasWords } = await import('../src/lib/federation-format');
    const invitation = makeSignedInvitation();
    const expectedSignedSas = computeSasWords(
      invitation.payload.issuer.identity.instance_id,
      invitation.payload.recipient_id,
      'alpha.bb.test',
    );
    const wrongOverrideSas = computeSasWords(
      invitation.payload.issuer.identity.instance_id,
      invitation.payload.recipient_id,
      'new-alpha.bb.test',
    );

    const { wrapper } = mountFederationView(api);
    await flushPromises();

    await wrapper.find('#accept-json-input').setValue(JSON.stringify(invitation));
    await wrapper.find('#accept-issuer-override').setValue('new-alpha.bb.test');
    await flushPromises();

    expect(wrapper.text()).toContain('签名域名：alpha.bb.test');
    expect(wrapper.text()).toContain('探测覆盖：new-alpha.bb.test');
    expect(wrapper.text()).toContain(expectedSignedSas.join(' · '));
    expect(wrapper.text()).not.toContain(wrongOverrideSas.join(' · '));

    await wrapper.findAll('button').find((btn) => btn.text().includes('核对并接受'))?.trigger('click');
    await flushPromises();

    expect(wrapper.text()).toContain(expectedSignedSas.join(''));
    expect(wrapper.text()).toContain('alpha.bb.test');
    expect(wrapper.text()).toContain('new-alpha.bb.test');
    wrapper.unmount();
  });

  it('renders persistent bindingEvents and observed conflict identity across reload', async () => {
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
    api.federationEventsResult = async () => ({
      items: [
        {
          sequence: 1,
          kind: 'peer_rebound',
          recorded_at: 1_700_000_001,
          previous: peerV1,
          observed: peerV2,
        },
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
    });

    const { wrapper } = mountFederationView(api);
    await flushPromises();

    expect(wrapper.text()).toContain('持久变更与异钥日志 · 2');
    expect(wrapper.text()).toContain('异钥观察 · 已隔离');
    expect(wrapper.text()).toContain('2B 同钥换域');
    expect(wrapper.text()).toContain('CCCC CCCC CCCC CCCC…');
    expect(wrapper.text()).toContain('已互联 · 1');
    wrapper.unmount();
  });

  it('displays real queue count and supports two-step unpair in partner dialog', async () => {
    const api = new FakeApi();
    const peerA = makeInstanceBinding({
      identity: { instance_id: 'a'.repeat(64), public_key: '2'.repeat(64) },
      domain: 'alpha.bb.test',
      revision: 1,
    });
    api.federationStatusResult = async () => makeFederationStatus({ peers: [peerA] });
    api.federationQueueCountsResult = async () => ({
      peers: [{ instance_id: peerA.identity.instance_id, queued_count: 4 }],
    });

    const { wrapper } = mountFederationView(api);
    await flushPromises();

    expect(wrapper.text()).toContain('队列 4');

    await wrapper.findAll('button').find((btn) => btn.text().trim() === '详情')?.trigger('click');
    await flushPromises();

    expect(wrapper.text()).toContain('4 条');
    await wrapper.findAll('button').find((btn) => btn.text().trim() === '解除互联')?.trigger('click');
    await flushPromises();
    await wrapper.findAll('button').find((btn) => btn.text().trim() === '确认解除互联')?.trigger('click');
    await flushPromises();

    expect(api.calls.unpairFederationPeer).toEqual([[peerA.identity.instance_id]]);
    expect(wrapper.text()).toContain('已互联 · 0');
    wrapper.unmount();
  });

  it('never uses inline style attributes under self-only CSP', () => {
    const files = [
      'src/views/FederationView.vue',
      'src/components/FederationAcceptDialog.vue',
      'src/components/FederationPartnerDialog.vue',
      'src/components/FederationChangeDialog.vue',
    ];
    for (const file of files) {
      const source = readFileSync(resolve(process.cwd(), file), 'utf8');
      expect(source, file).not.toMatch(/(^|\s):?style=/m);
    }
  });
});
