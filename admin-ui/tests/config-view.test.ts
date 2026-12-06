import { flushPromises, mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import ConfigView from '../src/views/ConfigView.vue';
import { createAdminState } from '../src/stores/admin-state';
import { ADMIN_STATE } from '../src/stores/context';
import type { ActionPlan, AdminTask, ManualVerification, PublicConfig } from '../src/api/types';
import { CONFIG, FakeApi, makePlan, makeTask } from './helpers/fake-api';
import { deferred, setup } from './helpers/state';

describe('ConfigView unsaved domain boundary', () => {
  it('does not create a plan for the saved domain while a new draft is unsaved', async () => {
    const api = new FakeApi();
    const task = makeTask({
      stage: 'finished',
      classification: 'passed',
      allowed_actions: ['create_and_connect'],
    });
    api.probeResult = async () => task;
    api.currentResult = async () => ({ task });
    const state = createAdminState(() => api);
    await state.restoreSession();
    await state.loadConfig();
    await state.startProbe();

    const wrapper = mount(ConfigView, {
      global: {
        provide: { [ADMIN_STATE]: state },
        stubs: { teleport: true, Teleport: true, CallIceCard: true },
      },
    });
    await flushPromises();

    await wrapper.find('input[placeholder="bb.example.com"]').setValue('draft.example.com');
    await flushPromises();

    const planButton = wrapper
      .findAll('button')
      .find((button) => button.text().includes('创建并连接 Tunnel'));
    expect(planButton).toBeTruthy();
    await planButton?.trigger('click');
    await flushPromises();

    expect(api.calls.createPlan).toHaveLength(0);
    const manualCheck = wrapper.get('section[aria-labelledby="manual-title"] button');
    expect(manualCheck.attributes('disabled')).toBeDefined();
    await manualCheck.trigger('click');
    expect(api.runManualVerification).not.toHaveBeenCalled();
    expect(wrapper.text()).toContain('域名草稿尚未保存');
    expect(wrapper.text()).toContain('已保存');
    wrapper.unmount();
  });
});

describe('ConfigView manual verification', () => {
  const reachable: ManualVerification = {
    config_version: CONFIG.version,
    domain: CONFIG.domain,
    status: 'reachable',
    checked_at: 1_800_000_000,
  };

  it('keeps a completed check when an earlier refresh returns its unchecked snapshot', async () => {
    const { api, state } = setup();
    await state.restoreSession();
    const wrapper = mount(ConfigView, { global: { provide: { [ADMIN_STATE]: state }, stubs: { CallIceCard: true } } });
    try {
      await flushPromises();
      const manual = wrapper.get('section[aria-labelledby="manual-title"]');
      const pending = deferred<ManualVerification>();
      api.runManualVerification.mockReturnValueOnce(pending.promise);
      await manual.get('button').trigger('click');
      expect(manual.text()).toContain('正在检查');
      expect(manual.get('button').attributes('disabled')).toBeDefined();

      const refreshRead = deferred<ManualVerification>();
      api.getManualVerification.mockReturnValueOnce(refreshRead.promise);
      const refresh = state.refreshWorkspace();
      await flushPromises();
      pending.resolve(reachable);
      await flushPromises();
      refreshRead.resolve({ ...reachable, status: 'not_checked', checked_at: null });
      await refresh;
      await flushPromises();

      expect(manual.text()).toContain('已确认当前 BB 实例');
      expect(manual.get('time').attributes('datetime')).toBe('2027-01-15T08:00:00.000Z');
      expect(api.runManualVerification).toHaveBeenCalledExactlyOnceWith(CONFIG.version);
      expect(api.calls.startProbe).toHaveLength(0);
    } finally { wrapper.unmount(); }
  });

  it.each(['version', 'session'])('discards an earlier check after a %s change', async (change) => {
    const { api, state } = setup();
    await state.restoreSession();
    await state.loadConfig();
    const pending = deferred<ManualVerification>();
    api.runManualVerification.mockReturnValueOnce(pending.promise);
    const check = state.runManualVerification();

    if (change === 'session') {
      await state.logout();
      await state.login('admin', 'test-password');
    } else {
      api.configResult = async () => ({ ...CONFIG, version: CONFIG.version + 1, domain: 'new.example.com' });
    }
    await state.loadConfig();
    pending.resolve(reachable);
    await check;

    expect(state.verification.value).toMatchObject({
      config_version: state.config.value?.version,
      domain: state.config.value?.domain,
      status: 'not_checked',
      checked_at: null,
    });
    expect(state.busy.value).toBeNull();
  });
});

describe('ConfigView specific timing reachability', () => {
  it.each([false, true])('confirms a save already observed by refresh (new active: %s)', async (promoteActive) => {
    const { api, state } = setup();
    await state.restoreSession();
    const wrapper = mount(ConfigView, {
      global: { provide: { [ADMIN_STATE]: state }, stubs: { teleport: true, Teleport: true, CallIceCard: true } },
    });
    try {
      await flushPromises();
      const response = deferred<PublicConfig>();
      let committed = state.config.value!;
      api.saveResult = async (version, domain) => {
        committed = { ...committed, version: version + 1, domain };
        return response.promise;
      };
      api.configResult = async () => committed;
      await wrapper.find('input[placeholder="bb.example.com"]').setValue('new.example.com');
      const button = (text: string) => wrapper.findAll('button').find(b => b.text() === text)!;
      await button('保存域名草稿').trigger('click');
      await flushPromises();
      expect(state.busy.value).toBe('save');
      const saved = committed;
      if (promoteActive) {
        committed = { ...saved, active: {
          domain: saved.domain!, instance_id: '33333333-3333-4333-8333-333333333333',
          tunnel_id: '44444444-4444-4444-8444-444444444444', verified_at: 1_800_000_000,
        } };
      }
      expect(button('刷新当前状态').attributes('disabled')).toBeUndefined();
      await button('刷新当前状态').trigger('click');
      await flushPromises();
      expect(state.config.value).toEqual(committed);
      response.resolve(saved);
      await flushPromises();
      expect(state.config.value).toEqual(committed);
      expect(state.draftDirty.value).toBe(false);
      expect(state.busy.value).toBeNull();
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(state.notice.value).toContain('域名已保存为草稿');
    } finally { wrapper.unmount(); }
  });

  it('keeps the newer probe busy state after a stale plan response returns', async () => {
    const { api, state } = setup();
    const task = makeTask({
      stage: 'finished',
      classification: 'passed',
      allowed_actions: ['create_and_connect'],
    });
    api.probeResult = async () => task;
    api.currentResult = async () => ({ task });
    await state.restoreSession();
    await state.loadConfig();
    await state.startProbe();

    const wrapper = mount(ConfigView, {
      global: {
        provide: { [ADMIN_STATE]: state },
        stubs: { teleport: true, Teleport: true, CallIceCard: true },
      },
    });
    await flushPromises();

    const planGate = deferred<ActionPlan>();
    api.planResult = () => planGate.promise;
    await wrapper.findAll('button').find((button) => button.text().includes('创建并连接 Tunnel'))?.trigger('click');
    await flushPromises();
    expect(state.busy.value).toBe('plan');

    await state.logout();
    await state.login('admin', 'admin');
    await state.loadConfig();
    await flushPromises();
    expect(state.task.value).toBeNull();

    const probeGate = deferred<AdminTask>();
    api.probeResult = () => probeGate.promise;
    await wrapper.findAll('button').find((button) => button.text().includes('开始只读探测'))?.trigger('click');
    await flushPromises();
    expect(state.busy.value).toBe('probe');
    expect(wrapper.text()).toContain('正在启动…');

    planGate.resolve(makePlan());
    await flushPromises();
    expect(state.error.value).toBeNull();
    expect(state.busy.value).toBe('probe');
    expect(wrapper.text()).toContain('正在启动…');
    expect(wrapper.text()).not.toContain('任务已被更新');

    probeGate.resolve(
      makeTask({ task_id: '88888888-8888-4888-8888-888888888888', stage: 'creating_tunnel', classification: 'running', allowed_actions: [] }),
    );
    await flushPromises();
    expect(state.busy.value).toBeNull();
    wrapper.unmount();
  });
});
