<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue';
import { AdminApiError, createAdminApi } from '../api/client';
import type { IceProbeOutcome, IceProbeResult, IceProbeStage, IceSettingsView } from '../api/types';
import { useAdminState } from '../stores/context';

const { session } = useAdminState();
const { ice } = createAdminApi(() => session.value?.csrf_token ?? null);
const lifecycle = new AbortController();
const saved = ref<IceSettingsView | null>(null);
const busy = ref<'load' | 'save' | 'probe' | null>(null);
const error = ref('');
const notice = ref('');
const result = ref<IceProbeResult | null>(null);
const stun = ref('');
const turn = ref('');
const enabled = ref(false);
const paired = ref(false);
const ttl = ref(600);
const secret = ref('');
const clearSecret = ref(false);

const stages: Record<IceProbeStage, string> = {
  dns: 'DNS', transport: '连接', certificate: 'TLS 证书',
  binding: 'STUN Binding', allocate: 'TURN Allocate', relay: '双向中继',
};
const outcomes: Record<IceProbeOutcome, string> = {
  ok: '通过', timeout: '响应超时', refused: '端口拒绝连接', unreachable: '不可达',
  certificate_rejected: 'TLS 验证失败，请检查证书与主机名',
  protocol_error: '协议检查失败', credential_expired: '短时口令已过期，请重测',
  authentication_rejected: '认证被拒，请检查共享密钥、认证模式与两端时钟',
  udp_unavailable_tcp_ok: 'UDP 不通，TCP 中继通过',
};

function urls(value: string): string[] {
  return value.split('\n').map((item) => item.trim()).filter(Boolean);
}

const dirty = computed(() => {
  const current = saved.value;
  return current !== null && (
    JSON.stringify(urls(stun.value)) !== JSON.stringify(current.stun_urls) ||
    JSON.stringify(urls(turn.value)) !== JSON.stringify(current.turn_urls) ||
    enabled.value !== current.turn_enabled || paired.value !== current.allow_paired_relay ||
    ttl.value !== current.turn_ttl_seconds || secret.value !== '' || clearSecret.value
  );
});

function apply(value: IceSettingsView) {
  saved.value = value;
  stun.value = value.stun_urls.join('\n');
  turn.value = value.turn_urls.join('\n');
  enabled.value = value.turn_enabled;
  paired.value = value.allow_paired_relay;
  ttl.value = value.turn_ttl_seconds;
  secret.value = '';
  clearSecret.value = false;
}

function failed(cause: unknown, fallback: string) {
  if (lifecycle.signal.aborted) return;
  error.value = cause instanceof AdminApiError && cause.code === 'stale_revision'
    ? '配置已被其他窗口修改。请重新载入配置后再保存。'
    : fallback;
}

async function load() {
  busy.value = 'load';
  error.value = '';
  notice.value = '';
  result.value = null;
  try {
    apply(await ice.get(lifecycle.signal));
  } catch (cause) {
    failed(cause, '读取通话网络配置失败，请重试。');
  } finally {
    busy.value = null;
  }
}

async function save() {
  if (!saved.value || busy.value || !dirty.value) return;
  busy.value = 'save';
  error.value = '';
  notice.value = '';
  result.value = null;
  try {
    apply(await ice.save({
      expected_revision: saved.value.revision,
      stun_urls: urls(stun.value),
      turn_urls: urls(turn.value),
      turn_enabled: enabled.value,
      turn_ttl_seconds: ttl.value,
      allow_paired_relay: paired.value,
      ...(secret.value ? { shared_secret: secret.value } : {}),
      ...(clearSecret.value ? { clear_secret: true } : {}),
    }, lifecycle.signal));
    notice.value = '通话网络配置已保存。';
  } catch (cause) {
    failed(cause, '保存失败。请检查地址、有效期，以及启用 TURN 时所需的共享密钥。');
  } finally {
    busy.value = null;
  }
}

async function probe() {
  if (!saved.value || busy.value || dirty.value) return;
  busy.value = 'probe';
  result.value = null;
  error.value = '';
  notice.value = '';
  try {
    const checked = await ice.probe(lifecycle.signal);
    if (checked.revision !== saved.value.revision) {
      error.value = '自检期间配置已更新。请重新载入后自检。';
      return;
    }
    result.value = checked;
  } catch (cause) {
    failed(cause, '通话网络自检失败，请重试。');
  } finally {
    busy.value = null;
  }
}

onMounted(load);
onUnmounted(() => {
  lifecycle.abort();
  secret.value = '';
});
</script>

<template>
  <section class="card" aria-labelledby="call-ice-title" :aria-busy="busy !== null">
    <header class="card__header">
      <h2 id="call-ice-title" class="card__title">通话网络</h2>
    </header>
    <p v-if="busy === 'load'" role="status">正在读取通话网络配置…</p>
    <p v-if="error" class="banner banner--warning" role="alert">{{ error }}</p>
    <p v-if="notice" role="status">{{ notice }}</p>
    <form v-if="saved" class="stack" @submit.prevent="save">
      <label class="field">
        <span>STUN 地址</span>
        <textarea v-model="stun" class="input" rows="2" spellcheck="false" :disabled="busy !== null" />
        <span class="field__hint">每行一个地址，例如 <code>stun:stun.example.net:3478</code>。</span>
      </label>
      <label>
        <input v-model="enabled" type="checkbox" :disabled="busy !== null" />
        启用 TURN 中继
      </label>
      <template v-if="enabled || saved.has_secret">
        <label class="field">
          <span>TURN 地址</span>
          <textarea v-model="turn" class="input" rows="2" spellcheck="false" :disabled="busy !== null" />
          <span class="field__hint">每行一个地址。分别填写 UDP 与 TCP 地址可比较两种传输的自检结果。</span>
        </label>
        <label class="field">
          <span>短时口令有效期（秒）</span>
          <input v-model.number="ttl" class="input" type="number" min="121" max="86400" required :disabled="busy !== null" />
        </label>
        <label class="field">
          <span>共享密钥</span>
          <input v-model="secret" class="input" type="password" autocomplete="new-password" :disabled="busy !== null || clearSecret" />
          <span class="field__hint">{{ saved.has_secret ? '已设置。留空会保留现有密钥。' : '请输入 coturn 的共享密钥。' }}</span>
        </label>
        <label v-if="saved.has_secret && !enabled">
          <input v-model="clearSecret" type="checkbox" :disabled="busy !== null || secret !== ''" />
          清除已保存的共享密钥
        </label>
      </template>
      <label>
        <input v-model="paired" type="checkbox" :disabled="busy !== null" />
        允许本服与直连配对服的通话共用中继
      </label>
      <div class="actions">
        <button type="submit" class="btn" :disabled="busy !== null || !dirty">{{ busy === 'save' ? '正在保存…' : '保存通话网络' }}</button>
        <button type="button" class="btn btn--quiet" :disabled="busy !== null || dirty" @click="probe">{{ busy === 'probe' ? '正在自检…' : '自检已保存的配置' }}</button>
        <button v-if="error" type="button" class="btn btn--quiet" :disabled="busy !== null" @click="load">重新载入</button>
      </div>
    </form>
    <button v-else-if="busy === null" type="button" class="btn btn--quiet" @click="load">重新读取</button>
    <div v-if="result" class="stack" role="status">
      <p v-if="!result.endpoints.length">没有已启用的 STUN 或 TURN 地址。</p>
      <ul v-else class="stack">
        <li v-for="endpoint in result.endpoints" :key="endpoint.url">
          <code>{{ endpoint.url }}</code> · {{ endpoint.transport.toUpperCase() }} · {{ outcomes[endpoint.outcome] }}
          <ul>
            <li v-for="step in endpoint.stages" :key="step.stage">{{ stages[step.stage] }} · {{ outcomes[step.outcome] }}</li>
          </ul>
        </li>
      </ul>
    </div>
  </section>
</template>
