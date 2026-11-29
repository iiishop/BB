<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, ref, watch } from 'vue';
import type { UpdateCheck, UpdateTask } from '../api/types';
import { useAdminState } from '../stores/context';
import ConfirmPlanDialog from './ConfirmPlanDialog.vue';

const state = useAdminState();
const {
  updateCurrent, updateCheck, updatePlan, updateError, updateReadFailed, updateBusy,
  updateAwaitingPlanId, updateNeedsPolling, updateLocked, busy, plan, authorizationPrompt,
} = state;
const heading = ref<HTMLElement | null>(null);
const checkLabels: Record<UpdateCheck['state'], string> = {
  available: '发现可用更新',
  up_to_date: '当前已是最新版本',
  remote_unreachable: '无法连接 GitHub main，请检查网络后重试。',
  version_unknown: '无法确定当前服务端版本。',
  local_diverged: '本地版本与 main 已分叉，无法更新。',
  local_modified: '本地存在修改，无法更新。',
  unavailable: '当前启动方式未启用服务端更新。',
  update_in_progress: '已有更新或恢复任务。',
};
const taskLabels: Record<UpdateTask['state'], string> = {
  queued: '更新已排队。',
  deploying: '正在部署并重启服务端…',
  succeeded: '更新任务已完成，待核对当前运行提交。',
  failed: '更新失败，尚未切换服务。',
  rolled_back: '更新失败，已回滚至原服务版本。',
  recovery_required: '服务仍待恢复，请检查本机管理进程。',
};

const runningSha = computed(() => updateCheck.value
  ? updateCheck.value.running_sha
  : updateCurrent.value?.running_sha,
);
const updateTask = computed(() => updateCurrent.value?.task);
const currentTargetVerified = computed(() => updateTask.value?.state === 'succeeded' &&
  !updateReadFailed.value && !updateAwaitingPlanId.value &&
  updateCurrent.value?.running_sha === updateTask.value.target_sha &&
  runningSha.value === updateTask.value.target_sha,
);
const controlsBusy = computed(() => Boolean(updateBusy.value || busy.value || plan.value || authorizationPrompt.value));

// The page polls reads only and stops on navigation. The next visit restores
// the latest task from the same management session.
watch([updateNeedsPolling, updateBusy], ([poll, pending], _, onCleanup) => {
  if (!poll || pending) return;
  const timer = window.setTimeout(() => void state.loadCurrentUpdate(), 2_000);
  onCleanup(() => window.clearTimeout(timer));
}, { immediate: true });

onBeforeUnmount(state.cancelUpdatePlan);

async function confirm() {
  const completion = state.confirmUpdate();
  await nextTick();
  heading.value?.focus();
  await completion;
}
</script>

<template>
  <section class="card" aria-labelledby="server-update-title">
    <header class="card__header">
      <div class="stack">
        <h2 id="server-update-title" ref="heading" class="card__title" tabindex="-1">服务端更新</h2>
        <span class="card__meta">iiishop/BB · main</span>
      </div>
    </header>

    <dl class="kv" aria-live="polite">
      <dt>{{ updateReadFailed && !updateCheck ? '上次读取的运行提交' : '当前运行提交' }}</dt>
      <dd class="mono commit-sha">{{ runningSha ?? '未知' }}</dd>
      <template v-if="updateCheck?.main_sha">
        <dt>main 提交（检查时）</dt>
        <dd class="mono commit-sha">{{ updateCheck.main_sha }}</dd>
      </template>
      <template v-if="updateTask">
        <dt>最近任务的目标提交</dt>
        <dd class="mono commit-sha">{{ updateTask.target_sha }}</dd>
      </template>
    </dl>

    <p v-if="updateError" class="banner banner--warning" role="alert">
      {{ updateError }}
    </p>
    <p v-if="updateCheck" class="small" role="status">
      {{ checkLabels[updateCheck.state] }}
    </p>
    <p v-if="updateAwaitingPlanId || updateBusy === 'execute'" class="small" role="status">
      正在读取本次更新状态…
    </p>
    <p v-else-if="updateTask" class="small" role="status">
      {{ currentTargetVerified ? '更新成功，服务端正在运行目标提交。' : taskLabels[updateTask.state] }}
      <code v-if="updateTask.issue_code">{{ updateTask.issue_code }}</code>
    </p>
    <p v-else-if="!updateCurrent && updateBusy === 'read'" class="small" role="status">
      正在读取当前运行版本…
    </p>

    <div class="actions">
      <button
        type="button"
        class="btn btn--secondary"
        :disabled="controlsBusy || updateLocked"
        @click="state.checkForUpdate()"
      >
        {{ updateBusy === 'check' ? '正在检查…' : '检查更新' }}
      </button>
      <button
        v-if="updateCheck?.state === 'available' && updateCheck.plan && !updateLocked"
        type="button"
        class="btn"
        :disabled="controlsBusy"
        @click="state.openUpdatePlan()"
      >
        更新服务端
      </button>
      <button
        v-if="updateError || updateLocked"
        type="button"
        class="btn btn--quiet"
        :disabled="updateBusy !== null"
        @click="state.loadCurrentUpdate()"
      >
        刷新更新状态
      </button>
    </div>

    <ConfirmPlanDialog
      v-if="updatePlan"
      :update="{ runningSha: updatePlan.running_sha, targetSha: updatePlan.target_sha }"
      :busy="busy"
      @confirm="confirm"
      @cancel="state.cancelUpdatePlan()"
    />
  </section>
</template>

<style scoped>
.commit-sha {
  overflow-wrap: anywhere;
}
</style>
