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
const publicStun = ref(true);
const publicTurn = ref(true);
const groups = ref<{ key: number; index?: number; addresses: string; secret: string }[]>([]);
let nextGroupKey = 0;

function addGroup() {
  groups.value.push({ key: nextGroupKey++, addresses: '', secret: '' });
}

function removeGroup(key: number) {
  groups.value = groups.value.filter((group) => group.key !== key);
}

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
    publicStun.value !== current.public_stun_enabled || publicTurn.value !== current.public_turn_enabled ||
    ttl.value !== current.turn_ttl_seconds || secret.value !== '' || clearSecret.value ||
    groups.value.length !== current.managed_turn_groups.length ||
    groups.value.some((group, index) => group.index !== index || group.secret !== '' ||
      JSON.stringify(urls(group.addresses)) !== JSON.stringify(current.managed_turn_groups[index]?.urls))
  );
});

function apply(value: IceSettingsView) {
  saved.value = value;
  stun.value = value.stun_urls.join('\n');
  turn.value = value.turn_urls.join('\n');
  enabled.value = value.turn_enabled;
  paired.value = value.allow_paired_relay;
  publicStun.value = value.public_stun_enabled;
  publicTurn.value = value.public_turn_enabled;
  groups.value = value.managed_turn_groups.map((group, index) => ({
    key: nextGroupKey++, index, addresses: group.urls.join('\n'), secret: '',
  }));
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
      public_stun_enabled: publicStun.value,
      public_turn_enabled: publicTurn.value,
      managed_turn_groups: groups.value.map((group) => ({
        urls: urls(group.addresses),
        ...(group.index !== undefined ? { index: group.index } : {}),
        ...(group.secret ? { shared_secret: group.secret } : {}),
      })),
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
  groups.value = [];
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
    <form v-if="saved" class="stack" aria-labelledby="ice-config-title" @submit.prevent="save">
      <h3 id="ice-config-title">配置项</h3>
      <label>
        <input v-model="publicStun" type="checkbox" :disabled="busy !== null" />
        启用公共 STUN
      </label>
      <label class="field">
        <span>自定义 STUN 地址</span>
        <textarea v-model="stun" class="input" rows="2" spellcheck="false" :disabled="busy !== null" />
        <span class="field__hint">每行一个地址。填写后优先使用自定义列表，例如 <code>stun:stun.example.net:3478</code>。</span>
      </label>
      <label>
        <input v-model="enabled" type="checkbox" :disabled="busy !== null" />
        启用 TURN 中继（主组）
      </label>
      <template v-if="enabled || saved.has_secret">
        <label class="field">
          <span>TURN 地址</span>
          <textarea v-model="turn" class="input" rows="2" spellcheck="false" :required="enabled" :disabled="busy !== null" />
          <span class="field__hint">每行一个地址。分别填写 UDP 与 TCP 地址可比较两种传输的自检结果。</span>
        </label>
        <label class="field">
          <span>共享密钥</span>
          <input v-model="secret" class="input" type="password" autocomplete="new-password" :required="enabled && !saved.has_secret" :disabled="busy !== null || clearSecret" />
          <span class="field__hint">{{ saved.has_secret ? '已设置。留空会保留现有密钥。' : '请输入 coturn 的共享密钥。' }}</span>
        </label>
        <label v-if="saved.has_secret && !enabled">
          <input v-model="clearSecret" type="checkbox" :disabled="busy !== null || secret !== ''" />
          清除已保存的共享密钥
        </label>
      </template>
      <fieldset v-for="(group, index) in groups" :key="group.key" class="ice-group stack" :disabled="busy !== null">
        <legend>自建备用 TURN 组 {{ index + 1 }}</legend>
        <label class="field">
          <span>TURN 地址</span>
          <textarea v-model="group.addresses" class="input" rows="2" spellcheck="false" required />
          <span class="field__hint">每行一个地址。同组节点共用一套短时口令。</span>
        </label>
        <label class="field">
          <span>共享密钥</span>
          <input v-model="group.secret" class="input" type="password" autocomplete="new-password" :required="group.index === undefined" />
          <span v-if="group.index !== undefined" class="field__hint">已设置。留空会保留现有密钥。</span>
        </label>
        <div class="actions">
          <button type="button" class="btn btn--quiet" @click="removeGroup(group.key)">移除第 {{ index + 1 }} 组</button>
        </div>
      </fieldset>
      <div class="actions">
        <button type="button" class="btn btn--quiet" :disabled="busy !== null || groups.length >= 4" @click="addGroup">添加自建 TURN 组</button>
      </div>
      <label v-if="enabled || groups.length" class="field">
        <span>自建 TURN 短时口令有效期（秒）</span>
        <input v-model.number="ttl" class="input" type="number" min="121" max="86400" required :disabled="busy !== null" />
      </label>
      <label>
        <input v-model="publicTurn" type="checkbox" :disabled="busy !== null" aria-describedby="ice-public-turn-note" />
        启用内置免费 TURN 兜底
      </label>
      <p id="ice-public-turn-note" class="banner banner--warning">
        内置免费 TURN 不保证可用性、速率与国内连通率，且中继方可见双方连接 IP、通话时长与流量元信息；移动数据稳定语音建议自建 TURN
      </p>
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
    <section v-if="saved" class="stack" aria-labelledby="ice-effective-title">
      <h3 id="ice-effective-title">实际生效节点池</h3>
      <div>
        <h4>STUN</h4>
        <ul v-if="saved.effective_stun_urls.length" class="ice-urls">
          <li v-for="url in saved.effective_stun_urls" :key="url"><code>{{ url }}</code></li>
        </ul>
        <p v-else>没有启用的 STUN 节点。</p>
      </div>
      <div>
        <h4>TURN 优先顺序</h4>
        <ol v-if="saved.effective_turn_groups.length" class="ice-urls">
          <li v-for="(group, index) in saved.effective_turn_groups" :key="index">
            <span>{{ group.source === 'managed' ? '自建 TURN' : '内置免费 TURN' }}</span>
            <ul>
              <li v-for="url in group.urls" :key="url"><code>{{ url }}</code></li>
            </ul>
          </li>
        </ol>
        <p v-else>没有启用的 TURN 节点。</p>
      </div>
    </section>
    <div v-if="result" class="stack" role="status">
      <h3>管理主机自检结果</h3>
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

<style scoped>
.ice-group {
  min-inline-size: 0;
  border: 1px solid var(--border);
  border-radius: var(--radius-field);
  padding: 1rem;
}
.ice-group legend { padding-inline: 0.4rem; }
h4 { margin: 0; }
.ice-urls { overflow-wrap: anywhere; margin-block: 0.4rem; }
</style>
