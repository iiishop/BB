import { describe, expect, it } from 'vitest';
import { AdminApiError } from '../src/api/client';
import type { UpdateCheck, UpdateTask } from '../src/api/types';
import { UPDATE_PLAN } from './helpers/fake-api';
import { deferred, setup } from './helpers/state';

const available: UpdateCheck = {
  state: 'available',
  running_sha: UPDATE_PLAN.running_sha,
  main_sha: UPDATE_PLAN.target_sha,
  plan: UPDATE_PLAN,
};
const deploying: UpdateTask = {
  plan_id: UPDATE_PLAN.plan_id,
  from_sha: UPDATE_PLAN.running_sha,
  target_sha: UPDATE_PLAN.target_sha,
  state: 'deploying',
  issue_code: null,
};

async function ready(now?: () => number) {
  const { api, state } = setup(now);
  api.checkUpdate.mockResolvedValue(available);
  await state.restoreSession();
  await state.checkForUpdate();
  state.openUpdatePlan();
  return { api, state };
}

describe('admin update authority', () => {
  it('replaces an older check when a fresh read sees another tab has deployed', async () => {
    const { api, state } = setup();
    await state.restoreSession();
    api.checkUpdate.mockResolvedValue({
      state: 'up_to_date', running_sha: UPDATE_PLAN.running_sha,
      main_sha: UPDATE_PLAN.running_sha, plan: null,
    });
    await state.checkForUpdate();
    api.currentUpdate.mockResolvedValue({
      running_sha: UPDATE_PLAN.target_sha, task: { ...deploying, state: 'succeeded' },
    });
    await state.loadCurrentUpdate();
    expect(state.updateCheck.value).toBeNull();
    expect(state.updateCurrent.value?.running_sha).toBe(UPDATE_PLAN.target_sha);
  });

  it('does not replay a lost confirmation and recovers from a failed status read', async () => {
    const { api, state } = await ready();
    api.executeUpdate.mockRejectedValueOnce(new TypeError('Connection lost'));
    api.currentUpdate.mockRejectedValueOnce(new TypeError('Connection lost'));

    await Promise.all([state.confirmUpdate(), state.confirmUpdate()]);
    expect(api.executeUpdate).toHaveBeenCalledExactlyOnceWith(UPDATE_PLAN);
    expect(state.updatePlan.value).toBeNull();
    expect(state.updateNeedsPolling.value).toBe(true);
    await state.checkForUpdate();
    expect(api.checkUpdate).toHaveBeenCalledTimes(1);

    api.currentUpdate.mockResolvedValue({
      running_sha: UPDATE_PLAN.running_sha, task: deploying,
    });
    await state.loadCurrentUpdate();
    expect(state.updateCurrent.value?.task).toEqual(deploying);
    expect(state.updateNeedsPolling.value).toBe(true);

    api.currentUpdate.mockResolvedValue({
      running_sha: UPDATE_PLAN.target_sha, task: { ...deploying, state: 'succeeded' },
    });
    await state.loadCurrentUpdate();
    expect(state.updateNeedsPolling.value).toBe(false);
    expect(state.updateError.value).toBeNull();
    expect(api.executeUpdate).toHaveBeenCalledTimes(1);
  });

  it('requires a fresh check when admission rejects a stale plan', async () => {
    const { api, state } = await ready();
    api.executeUpdate.mockRejectedValueOnce(new AdminApiError(
      409, 'update_plan_stale', '请重新检查并确认更新目标',
    ));
    await state.confirmUpdate();
    expect(api.currentUpdate).toHaveBeenCalledTimes(1);
    expect(state.updateCheck.value).toBeNull();
    expect(state.updatePlan.value).toBeNull();
    expect(state.updateError.value).toContain('重新检查');
    expect(state.updateNeedsPolling.value).toBe(false);
  });

  it('refuses a plan after its expiry even if the dialog was already opened', async () => {
    let now = UPDATE_PLAN.expires_at * 1000 - 1;
    const { api, state } = await ready(() => now);
    now += 1;
    await state.confirmUpdate();
    expect(api.executeUpdate).not.toHaveBeenCalled();
    expect(state.updatePlan.value).toBeNull();
    expect(state.updateError.value).toContain('已过期');
  });

  it('discards a check response that arrives after logout', async () => {
    const { api, state } = setup();
    await state.restoreSession();
    const response = deferred<UpdateCheck>();
    api.checkUpdate.mockReturnValueOnce(response.promise);
    const check = state.checkForUpdate();
    await state.logout();
    response.resolve(available);
    await check;
    state.openUpdatePlan();
    expect(state.updatePlan.value).toBeNull();
    expect(state.updateCheck.value).toBeNull();
  });
});
