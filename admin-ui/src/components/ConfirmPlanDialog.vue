<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref } from 'vue';
import type { ActionPlan } from '../api/types';
import type { BusyAction } from '../stores/admin-state';

const props = defineProps<{
  busy: BusyAction;
} & (
  | { plan: ActionPlan; update?: never }
  | { update: { runningSha: string; targetSha: string }; plan?: never }
)>();

const emit = defineEmits<{
  confirm: [managementToken?: string];
  cancel: [];
}>();

const acknowledged = ref(false);
const updateSubmitted = ref(false);
const managementToken = ref('');
const panel = ref<HTMLElement | null>(null);
let previousFocus: HTMLElement | null = null;

const resourceKindLabels = {
  package: '系统软件',
  service: '系统服务',
  tunnel: 'Tunnel',
  dns: 'DNS 路由',
} as const;
const operationLabels = { create: '新建', reuse: '复用' } as const;

const expiry = computed(() => props.plan
  ? new Date(props.plan.expires_at * 1000).toLocaleString('zh-CN', { hour12: false })
  : '',
);
const shortDigest = computed(() => props.plan?.digest.slice(0, 12));
const controlsDisabled = computed(() => props.busy !== null || updateSubmitted.value);

function cancel() {
  if (props.update && controlsDisabled.value) return;
  emit('cancel');
}

function confirm() {
  if (!acknowledged.value || controlsDisabled.value) return;
  if (props.update) updateSubmitted.value = true;
  emit('confirm', managementToken.value.trim() || undefined);
  managementToken.value = '';
}

function onKeydown(event: KeyboardEvent) {
  if (event.key === 'Escape') {
    event.preventDefault();
    cancel();
    return;
  }
  if (event.key !== 'Tab' || !panel.value) return;
  const focusable = panel.value.querySelectorAll<HTMLElement>(
    'button:not([disabled]), input:not([disabled]), [href], select, textarea',
  );
  if (focusable.length === 0) return;
  const first = focusable[0];
  const last = focusable[focusable.length - 1];
  if (event.shiftKey && document.activeElement === first) {
    event.preventDefault();
    last.focus();
  } else if (!event.shiftKey && document.activeElement === last) {
    event.preventDefault();
    first.focus();
  }
}

onMounted(async () => {
  previousFocus = document.activeElement as HTMLElement | null;
  document.addEventListener('keydown', onKeydown);
  document.body.style.overflow = 'hidden';
  await nextTick();
  panel.value?.focus();
});

onBeforeUnmount(() => {
  document.removeEventListener('keydown', onKeydown);
  document.body.style.overflow = '';
  managementToken.value = '';
  previousFocus?.focus?.();
});
</script>

<template>
  <Teleport to="body">
    <div class="overlay" @click.self="cancel">
      <div
        ref="panel"
        class="dialog"
        tabindex="-1"
        role="dialog"
        aria-modal="true"
        aria-labelledby="plan-dialog-title"
        aria-describedby="plan-dialog-lede"
      >
        <header class="dialog__header">
          <h2 id="plan-dialog-title" class="dialog__title">
            {{ update ? '确认服务端更新' : '确认公网执行计划' }}
          </h2>
          <p v-if="update" id="plan-dialog-lede" class="dialog__lede">
            将部署下方指定的提交并重启 BB 服务端，服务可能短暂中断。
          </p>
          <p v-else id="plan-dialog-lede" class="dialog__lede">
            只有确认下方这一份计划后才会执行。计划绑定当前配置版本与目标，任一变化都会使确认失效。
          </p>
        </header>

        <div class="dialog__body">
        <template v-if="update">
          <section class="dialog__section">
            <span class="dialog__label">当前运行提交</span>
            <span class="dialog__value mono update-sha">{{ update.runningSha }}</span>
          </section>
          <section class="dialog__section">
            <span class="dialog__label">目标提交</span>
            <span class="dialog__value mono update-sha">{{ update.targetSha }}</span>
          </section>
        </template>
        <template v-else-if="plan">
        <section class="dialog__section">
          <span class="dialog__label">域名</span>
          <span class="dialog__value">{{ plan.domain }}</span>
        </section>

        <section class="dialog__section">
          <span class="dialog__label">目标服务（服务端选择）</span>
          <span class="dialog__value mono">{{ plan.target_service }}</span>
        </section>

        <section class="dialog__section">
          <span class="dialog__label">将创建或复用的资源</span>
          <ul class="dialog__list">
            <li v-for="(resource, index) in plan.resources" :key="`${resource.kind}-${index}`">
              <span>
                {{ resourceKindLabels[resource.kind] }} ·
                {{ operationLabels[resource.operation] }} ·
                <code>{{ resource.name }}</code>
              </span>
            </li>
          </ul>
        </section>

        <section class="dialog__section">
          <span class="dialog__label">公开范围</span>
          <ul class="dialog__list">
            <li v-for="scope in plan.public_scope" :key="scope">{{ scope }}</li>
          </ul>
        </section>

        <section class="dialog__section dialog__risk">
          <span class="dialog__label">风险</span>
          <ul class="dialog__list">
            <li v-for="risk in plan.risks" :key="risk">{{ risk }}</li>
          </ul>
        </section>

        <section class="dialog__section">
          <label class="field">
            <span>管理 API Token（可选，仅本机提交）</span>
            <input
              v-model="managementToken"
              class="input"
              type="password"
              autocomplete="off"
              spellcheck="false"
              placeholder="仅在服务端要求补充时填写"
            />
            <span class="field__hint">
              凭据不回显、不写入浏览器存储，也不进入计划摘要。Tunnel 运行 token 不是管理凭据。
            </span>
          </label>
        </section>
        </template>

        <label class="dialog__checkbox">
          <input v-model="acknowledged" type="checkbox" />
          <span v-if="update">我已核对目标提交，并确认更新和重启服务端。</span>
          <span v-else>我已核对域名、目标服务、资源与公开范围，并确认执行这份计划。</span>
        </label>

        <p v-if="plan" class="dialog__footnote">
          计划 {{ shortDigest }} · 配置 v{{ plan.config_version }} · 有效期至 {{ expiry }}。
          确认不代表 Cloudflare 账号授权、sudo/UAC 或后续修改的授权。
        </p>
        </div>

        <footer class="dialog__footer">
          <button
            type="button"
            class="btn btn--secondary"
            :disabled="controlsDisabled"
            @click="cancel"
          >
            取消
          </button>
          <button
            type="button"
            class="btn"
            :disabled="!acknowledged || controlsDisabled"
            @click="confirm"
          >
            {{ busy === 'execute' || (update && controlsDisabled) ? '正在提交…' : update ? '确认并更新' : '确认并执行' }}
          </button>
        </footer>
      </div>
    </div>
  </Teleport>
</template>

<style scoped>
.update-sha {
  overflow-wrap: anywhere;
}
</style>
