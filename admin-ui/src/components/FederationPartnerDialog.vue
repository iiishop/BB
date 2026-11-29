<script setup lang="ts">
import { nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import type { InstanceBinding } from '../api/types';
import {
  formatFingerprint,
  isValidBareDomain,
  normalizeDomain,
  shortFingerprint,
} from '../lib/federation-format';
import type { FederationBusyAction } from '../stores/federation-state';

const props = defineProps<{
  peer: InstanceBinding;
  queuedCount?: number;
  busy: FederationBusyAction;
  error: string | null;
}>();

const emit = defineEmits<{
  refresh: [domain: string, instanceId: string];
  unpair: [instanceId: string];
  copy: [value: string, label: string];
  close: [];
}>();

const refreshDomain = ref(props.peer.domain);
const validationError = ref('');
const confirmUnpair = ref(false);
const panel = ref<HTMLElement | null>(null);
let previousFocus: HTMLElement | null = null;

watch(
  () => props.peer.domain,
  (next) => {
    refreshDomain.value = next;
    validationError.value = '';
    confirmUnpair.value = false;
  },
);

function submitRefresh() {
  const normalized = normalizeDomain(refreshDomain.value);
  if (!isValidBareDomain(normalized)) {
    validationError.value = '请输入有效纯域名（例如 new-alpha.bb.test），不要带协议或端口。';
    return;
  }
  validationError.value = '';
  emit('refresh', normalized, props.peer.identity.instance_id);
}

function onKeydown(event: KeyboardEvent) {
  if (event.key === 'Escape') {
    event.preventDefault();
    emit('close');
    return;
  }
  if (event.key !== 'Tab' || !panel.value) return;
  const focusable = panel.value.querySelectorAll<HTMLElement>(
    'button:not([disabled]), input:not([disabled]), [href], select, textarea, [tabindex]:not([tabindex="-1"])',
  );
  if (!focusable.length) return;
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
  previousFocus?.focus?.();
});
</script>

<template>
  <Teleport to="body">
    <div class="fed-overlay" @click.self="emit('close')">
      <div
        ref="panel"
        class="fed-dialog"
        tabindex="-1"
        role="dialog"
        aria-modal="true"
        aria-labelledby="fed-partner-title"
      >
        <header class="fed-dialog__head">
          <span class="fed-cap">LINKED · 已互联</span>
          <h2 id="fed-partner-title" class="fed-dialog__title">{{ peer.domain }}</h2>
          <p class="fed-dialog__lede">
            身份以实例密钥为准；地址可以同钥迁移，密钥不变。
          </p>
        </header>

        <div class="fed-dialog__body">
          <div class="fed-facts">
            <div class="fed-fact">
              <span class="fed-cap">当前入口</span>
              <span class="fed-mono fed-fact__val">{{ peer.domain }}</span>
              <span class="fed-tag fed-tag--ok">v{{ peer.revision }}</span>
            </div>
            <div class="fed-fact">
              <span class="fed-cap">实例密钥</span>
              <span class="fed-mono fed-fact__val">{{ shortFingerprint(peer.identity.instance_id) }}</span>
              <span class="fed-tag">{{ peer.revision > 1 ? '同钥换域' : '同钥' }}</span>
            </div>
            <div class="fed-fact">
              <span class="fed-cap">当前代际待送队列</span>
              <span class="fed-mono fed-fact__val">{{ queuedCount ?? 0 }} 条</span>
              <span class="fed-tag">pending / sending / uncertain</span>
            </div>
          </div>

          <div class="fed-dsec">
            <div class="fed-sechead">
              <span class="fed-cap">完整身份指纹（instance_id）</span>
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--xs"
                @click="emit('copy', peer.identity.instance_id, '伙伴指纹')"
              >
                复制
              </button>
            </div>
            <div class="fed-fp">{{ formatFingerprint(peer.identity.instance_id) }}</div>
          </div>

          <div class="fed-dsec">
            <div class="fed-sechead">
              <span class="fed-cap">手动刷新伙伴新入口</span>
              <span class="fed-cap">POST /peers/refresh</span>
            </div>
            <form class="fed-form" @submit.prevent="submitRefresh">
              <div class="fed-field">
                <label for="partner-refresh-domain">新入口域名</label>
                <input
                  id="partner-refresh-domain"
                  v-model="refreshDomain"
                  class="fed-input"
                  type="text"
                  inputmode="url"
                  autocomplete="off"
                  spellcheck="false"
                  placeholder="new-alpha.bb.test"
                  :disabled="busy !== null"
                />
              </div>
              <p v-if="validationError" class="fed-inline-err" role="alert">{{ validationError }}</p>
              <p v-if="error" class="fed-inline-err" role="alert">{{ error }}</p>
              <div class="fed-actions">
                <button
                  type="submit"
                  class="fed-key fed-key--sm"
                  :disabled="busy !== null"
                >
                  {{ busy === 'refresh' ? '正在验证并刷新…' : '探测并刷新伙伴入口' }}
                </button>
              </div>
            </form>
            <p class="fed-hint">
              当双方同时换域名导致自动通知暂不可达时，可在此输入对方新域名，仅在密钥一致时更新地址。
            </p>
          </div>

          <div class="fed-dsec fed-dsec--risk">
            <span class="fed-cap">主动解除跨服互联</span>
            <ul class="fed-rules">
              <li>解除后本机立即停止业务互访，当前代际待送队列将标为取消。</li>
              <li>双方已确认的私聊历史与此前保存的群历史缓存仍可本地回读。</li>
              <li>日后若与同一密钥重新配对，必须重新发起定向邀请并核对 4 个词。</li>
            </ul>
            <div class="fed-actions">
              <button
                v-if="!confirmUnpair"
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                :disabled="busy !== null"
                @click="confirmUnpair = true"
              >
                解除互联
              </button>
              <template v-else>
                <button
                  type="button"
                  class="fed-key fed-key--rust fed-key--sm"
                  :disabled="busy !== null"
                  @click="emit('unpair', peer.identity.instance_id)"
                >
                  {{ busy === 'unpair' ? '正在解除…' : '确认解除互联' }}
                </button>
                <button
                  type="button"
                  class="fed-key fed-key--paper fed-key--sm"
                  :disabled="busy !== null"
                  @click="confirmUnpair = false"
                >
                  取消
                </button>
              </template>
            </div>
          </div>

          <div class="fed-dsec fed-dsec--risk">
            <span class="fed-cap">换域与异钥边界</span>
            <ul class="fed-rules">
              <li>同一个密钥换到新域名：自动或刷新切换地址，不重新配对。</li>
              <li>地址应答的密钥不同：视为另一台实例，拒绝覆盖原关系与历史。</li>
            </ul>
          </div>
        </div>

        <footer class="fed-dialog__foot">
          <button type="button" class="fed-key fed-key--paper" @click="emit('close')">关闭</button>
        </footer>
      </div>
    </div>
  </Teleport>
</template>
