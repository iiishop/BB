import { flushPromises, mount } from '@vue/test-utils';
import { describe, expect, it, vi } from 'vitest';
import { AdminApiError } from '../src/api/client';
import type { HomeMetrics } from '../src/api/types';
import { ADMIN_STATE } from '../src/stores/context';
import HomeView from '../src/views/HomeView.vue';
import { HOME_METRICS } from './helpers/fake-api';
import { deferred, setup } from './helpers/state';

async function openHome(configure?: (api: ReturnType<typeof setup>['api']) => void) {
  const { api, state } = setup();
  configure?.(api);
  await state.restoreSession();
  const wrapper = mount(HomeView, {
    global: { provide: { [ADMIN_STATE]: state }, stubs: { RouterLink: true } },
  });
  return { api, state, wrapper };
}

describe('HomeView local load overview', () => {
  it('shows loading, then the scoped rates and volume totals with their own sample times', async () => {
    const pending = deferred<HomeMetrics>();
    const { api, wrapper } = await openHome((api) => {
      api.homeMetricsResult = () => pending.promise;
    });

    expect(wrapper.get('[role="status"]').text()).toContain('正在读取本机负载');
    const refresh = wrapper.get('button');
    expect(refresh.attributes('aria-disabled')).toBe('true');
    await refresh.trigger('click');
    expect(api.getHomeMetrics).toHaveBeenCalledTimes(1);

    pending.resolve(HOME_METRICS);
    await flushPromises();
    expect(refresh.attributes('aria-disabled')).toBe('false');
    const network = wrapper.get('[aria-labelledby="host-network-heading"]');
    expect(network.text()).toContain('包含回环、虚拟接口和其他进程的流量');
    expect(network.findAll('dd').map((value) => value.text())).toEqual([
      '0 B/s', '1,234.5 B/s', '4.25 秒',
    ]);
    expect(network.get('time').attributes('datetime')).toBe(HOME_METRICS.network.sampled_at);
    expect(network.get('time').text()).toContain('20:30:15 UTC');
    const storage = wrapper.get('[aria-labelledby="data-volume-heading"]');
    expect(storage.text()).toContain('业务数据库所在的整个数据卷');
    expect(storage.findAll('dd').map((value) => value.text())).toEqual(['1,234,567,890 B', '0 B']);
    expect(storage.get('time').attributes('datetime')).toBe(HOME_METRICS.storage.sampled_at);
    expect(storage.get('time').text()).toContain('20:30:16 UTC');
    wrapper.unmount();
  });

  it('renders warmup and unavailable independently and replaces them on refresh', async () => {
    const { api, wrapper } = await openHome((api) => {
      api.homeMetricsResult = async () => ({
        network: {
          ...HOME_METRICS.network,
          status: 'warming_up',
          window_seconds: null,
          receive_bytes_per_second: null,
          send_bytes_per_second: null,
        },
        storage: HOME_METRICS.storage,
      });
    });
    await flushPromises();
    const network = wrapper.get('[aria-labelledby="host-network-heading"]');
    const storage = wrapper.get('[aria-labelledby="data-volume-heading"]');
    expect(network.text()).toContain('正在建立网络采样基线');
    expect(network.findAll('dd')).toHaveLength(0);
    expect(storage.text()).toContain('1,234,567,890 B');

    const warming = await api.homeMetricsResult();
    api.homeMetricsResult = async () => ({
      network: { ...warming.network, status: 'unavailable' },
      storage: {
        ...HOME_METRICS.storage, status: 'unavailable', used_bytes: null, available_bytes: null,
      },
    });
    await wrapper.get('button').trigger('click');
    await flushPromises();
    expect(network.text()).toContain('网络采样不可用');
    expect(storage.text()).toContain('存储采样不可用');
    expect(wrapper.findAll('dd')).toHaveLength(0);
    expect(wrapper.findAll('time')).toHaveLength(2);

    api.homeMetricsResult = async () => HOME_METRICS;
    await wrapper.get('button').trigger('click');
    await flushPromises();
    expect(network.text()).toContain('1,234.5 B/s');
    expect(storage.text()).toContain('1,234,567,890 B');
    wrapper.unmount();
  });

  it('clears values on a failed refresh and allows retry', async () => {
    const { api, wrapper } = await openHome();
    await flushPromises();
    api.homeMetricsResult = async () => { throw new TypeError('offline'); };
    await wrapper.get('button').trigger('click');
    await flushPromises();
    expect(wrapper.get('[role="alert"]').text()).toContain('读取本机负载失败');
    expect(wrapper.findAll('dd')).toHaveLength(0);

    api.homeMetricsResult = async () => HOME_METRICS;
    await wrapper.get('button').trigger('click');
    await flushPromises();
    expect(wrapper.find('[role="alert"]').exists()).toBe(false);
    expect(wrapper.findAll('dd')).toHaveLength(5);
    wrapper.unmount();
  });

  it('routes a current 401 through the shared session-expiry handler', async () => {
    const { api, state, wrapper } = await openHome();
    await flushPromises();
    const unauthorized = vi.fn();
    state.setUnauthorizedHandler(unauthorized);
    api.homeMetricsResult = async () => { throw new AdminApiError(401, 'expired', 'expired'); };
    await wrapper.get('button').trigger('click');
    await flushPromises();
    expect(unauthorized).toHaveBeenCalledOnce();
    expect(state.session.value).toBeNull();
    expect(wrapper.findAll('dd')).toHaveLength(0);
    wrapper.unmount();
  });

  it.each(['success', '401'])('ignores a late %s after leaving Home and reopening', async (outcome) => {
    const oldSample = deferred<HomeMetrics | AdminApiError>();
    const first = await openHome((api) => {
      api.homeMetricsResult = async () => {
        const result = await oldSample.promise;
        if (result instanceof AdminApiError) throw result;
        return result;
      };
    });
    const signal = first.api.getHomeMetrics.mock.calls[0]![0];
    first.wrapper.unmount();
    expect(signal.aborted).toBe(true);

    const unauthorized = vi.fn();
    first.state.setUnauthorizedHandler(unauthorized);
    first.api.homeMetricsResult = async () => HOME_METRICS;
    const reopened = mount(HomeView, {
      global: { provide: { [ADMIN_STATE]: first.state }, stubs: { RouterLink: true } },
    });
    oldSample.resolve(outcome === '401'
      ? new AdminApiError(401, 'expired', 'expired')
      : { ...HOME_METRICS, network: { ...HOME_METRICS.network, send_bytes_per_second: 987 } });
    await flushPromises();
    expect(reopened.text()).toContain('1,234.5 B/s');
    expect(reopened.text()).not.toContain('987 B/s');
    expect(unauthorized).not.toHaveBeenCalled();
    reopened.unmount();
  });
});
