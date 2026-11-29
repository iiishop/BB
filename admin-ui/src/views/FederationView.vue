<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import type { FederationBindingEvent, InstanceBinding } from '../api/types';
import FederationAcceptDialog from '../components/FederationAcceptDialog.vue';
import FederationChangeDialog from '../components/FederationChangeDialog.vue';
import FederationPartnerDialog from '../components/FederationPartnerDialog.vue';
import {
  computeSasWords,
  formatExpiryRemaining,
  formatFingerprint,
  formatTimestamp,
  instanceInitial,
  instanceToneClass,
  isValidBareDomain,
  isValidHex32,
  normalizeDomain,
  normalizeHex32,
  parseSignedInvitation,
  shortFingerprint,
} from '../lib/federation-format';
import { useAdminState, useFederationState } from '../stores/context';
import type { KeyConflictNotice, PeerMigrationNotice } from '../stores/federation-state';
import './federation.css';

const { session } = useAdminState();
const federation = useFederationState();
const {
  busy,
  error,
  errorCode,
  notice,
  identity,
  binding,
  peers,
  bound,
  unavailable,
  lastInvitation,
  lastConfirmedPeer,
  rebindNotices,
  bindingEvents,
  queueCountsByPeer,
  localMigration,
  keyConflict,
} = federation;

const pairingTab = ref<'accept' | 'invite'>('accept');
const bindDomainInput = ref('');
const bindValidationError = ref('');

const inviteDomainInput = ref('');
const inviteInstanceIdInput = ref('');
const inviteValidationError = ref('');

const acceptJsonInput = ref('');
const acceptIssuerDomainOverride = ref('');

const acceptDialogOpen = ref(false);
const activePartnerId = ref<string | null>(null);
const activeChangeMigration = ref<PeerMigrationNotice | null>(null);
const activeChangeConflict = ref<KeyConflictNotice | null>(null);

const toastMessage = ref('');
const scrollContainer = ref<HTMLElement | null>(null);
let toastTimer: ReturnType<typeof setTimeout> | null = null;

watch(
  () => keyConflict.value,
  (next) => {
    if (next && scrollContainer.value) {
      scrollContainer.value.scrollTop = 0;
    }
  },
);

watch(
  () => activePartnerId.value,
  async (next) => {
    if (!next && keyConflict.value) {
      await nextTick();
      if (scrollContainer.value) {
        scrollContainer.value.scrollTop = 0;
      }
    }
  },
);

watch(
  () => binding.value?.domain,
  (next) => {
    if (next) {
      bindDomainInput.value = next;
    }
  },
  { immediate: true },
);

const parsedInvitationState = computed(() => {
  if (!acceptJsonInput.value.trim()) {
    return null;
  }
  return parseSignedInvitation(acceptJsonInput.value, identity.value?.instance_id ?? null);
});

const parsedInvitation = computed(() =>
  parsedInvitationState.value?.ok ? parsedInvitationState.value.invitation : null,
);

const acceptParseError = computed(() =>
  parsedInvitationState.value && !parsedInvitationState.value.ok
    ? parsedInvitationState.value.error
    : '',
);

const acceptPreviewDomain = computed(() => {
  if (!parsedInvitation.value) return '';
  return acceptIssuerDomainOverride.value.trim() || parsedInvitation.value.payload.issuer.domain;
});

const acceptSignedDomain = computed(() => parsedInvitation.value?.payload.issuer.domain ?? '');

const acceptHasDomainOverride = computed(() =>
  Boolean(
    parsedInvitation.value &&
      acceptIssuerDomainOverride.value.trim() &&
      acceptIssuerDomainOverride.value.trim() !== parsedInvitation.value.payload.issuer.domain,
  ),
);

const acceptPreviewSas = computed(() => {
  if (!parsedInvitation.value) return null;
  return computeSasWords(
    parsedInvitation.value.payload.issuer.identity.instance_id,
    parsedInvitation.value.payload.recipient_id,
    parsedInvitation.value.payload.issuer.domain,
  );
});

const outgoingInvitationJson = computed(() =>
  lastInvitation.value ? JSON.stringify(lastInvitation.value, null, 2) : '',
);

const outgoingSasWords = computed(() => {
  if (!lastInvitation.value) return null;
  return computeSasWords(
    lastInvitation.value.payload.issuer.identity.instance_id,
    lastInvitation.value.payload.recipient_id,
    lastInvitation.value.payload.issuer.domain,
  );
});

const activePartner = computed<InstanceBinding | null>(() => {
  if (!activePartnerId.value) return null;
  return peers.value.find((item) => item.identity.instance_id === activePartnerId.value) ?? null;
});

const migratedPeerIds = computed(
  () => new Set(rebindNotices.value.map((item) => item.instanceId)),
);

const showGenericError = computed(
  () =>
    Boolean(error.value) &&
    !unavailable.value &&
    !(errorCode.value === 'instance_identity_mismatch' && keyConflict.value !== null),
);

function showToast(message: string) {
  toastMessage.value = message;
  if (toastTimer) clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    toastMessage.value = '';
    toastTimer = null;
  }, 2600);
}

async function copyValue(value: string, label: string) {
  try {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      await navigator.clipboard.writeText(value);
      showToast(`已复制${label}`);
      return;
    }
  } catch {
    // Fall through to manual prompt.
  }
  showToast(`浏览器不允许自动复制，请手动选中${label}`);
}

async function submitBindDomain() {
  const normalized = normalizeDomain(bindDomainInput.value);
  if (!isValidBareDomain(normalized)) {
    bindValidationError.value = '请输入有效纯域名（例如 alpha.bb.test），不要带 https:// 或端口。';
    return;
  }
  bindValidationError.value = '';
  const updated = await federation.bindDomain(normalized);
  if (updated) {
    bindDomainInput.value = updated.domain;
  }
}

async function submitInvite() {
  const domain = normalizeDomain(inviteDomainInput.value);
  const instanceId = normalizeHex32(inviteInstanceIdInput.value);
  if (!isValidBareDomain(domain)) {
    inviteValidationError.value = '请输入有效的对方纯域名（例如 beta.bb.test）。';
    return;
  }
  if (!isValidHex32(instanceId)) {
    inviteValidationError.value = '请输入完整的 64 位小写十六进制实例指纹（instance_id）。';
    return;
  }
  inviteValidationError.value = '';
  await federation.invitePeer(domain, instanceId);
}

function openAcceptModal() {
  if (!parsedInvitation.value || !bound.value) return;
  if (acceptIssuerDomainOverride.value.trim() && !isValidBareDomain(acceptIssuerDomainOverride.value)) {
    showToast('发起方覆盖域名格式无效，请填写纯域名。');
    return;
  }
  federation.lastConfirmedPeer.value = null;
  acceptDialogOpen.value = true;
}

async function submitConfirmAccept() {
  if (!parsedInvitation.value) return;
  const override = acceptIssuerDomainOverride.value.trim()
    ? normalizeDomain(acceptIssuerDomainOverride.value)
    : undefined;
  await federation.confirmInvitation(parsedInvitation.value, override);
}

function finishAcceptDialog() {
  acceptDialogOpen.value = false;
  acceptJsonInput.value = '';
  acceptIssuerDomainOverride.value = '';
}

async function submitRefreshPeer(domain: string, instanceId: string) {
  await federation.refreshPeer(domain, instanceId);
}

async function submitUnpairPeer(instanceId: string) {
  const ok = await federation.unpairPeer(instanceId);
  if (ok) {
    activePartnerId.value = null;
  }
}

function openMigrationDialog(migration: PeerMigrationNotice) {
  activeChangeConflict.value = null;
  activeChangeMigration.value = migration;
}

function openConflictDialog(conflict: KeyConflictNotice) {
  activeChangeMigration.value = null;
  activeChangeConflict.value = conflict;
}

function openEventDialog(event: FederationBindingEvent) {
  if (event.kind === 'peer_rebound') {
    openMigrationDialog({
      instanceId: event.observed.identity.instance_id,
      fromDomain: event.previous.domain,
      toDomain: event.observed.domain,
      revision: event.observed.revision,
      via: 'auto',
      detectedAt: Math.round(event.recorded_at * 1000),
      sequence: event.sequence,
    });
    return;
  }
  const existingPeer =
    peers.value.find((item) => item.identity.instance_id === event.previous.identity.instance_id) ??
    null;
  openConflictDialog({
    action: 'refresh',
    domain: event.observed.domain,
    expectedInstanceId: event.previous.identity.instance_id,
    observedInstanceId: event.observed.identity.instance_id,
    message: `${event.observed.domain} 应答了不同的实例身份密钥`,
    existingPeer,
    detectedAt: Math.round(event.recorded_at * 1000),
    sequence: event.sequence,
  });
}

function closeChangeDialog() {
  activeChangeMigration.value = null;
  activeChangeConflict.value = null;
}

onMounted(() => {
  void federation.loadStatus();
});

onBeforeUnmount(() => {
  if (toastTimer) clearTimeout(toastTimer);
});
</script>

<template>
  <div class="fed">
    <header class="fed-topbar">
      <div class="fed-crumb">
        <span class="fed-cap">站点资料 / SITE DATA</span>
        <span class="fed-crumb__sep" aria-hidden="true">/</span>
        <b>跨服互联</b>
      </div>
      <div class="fed-topright">
        <span class="fed-tag fed-tag--dash">仅本机 · 不开放公网</span>
        <span class="fed-whoami">
          <span class="fed-av fed-av--sm fed-av--admin" aria-hidden="true">
            {{ (session?.username ?? 'A').slice(0, 1).toUpperCase() }}
          </span>
          {{ session?.username ?? 'admin' }}
        </span>
        <button
          type="button"
          class="fed-key fed-key--paper fed-key--sm"
          :disabled="busy !== null"
          @click="federation.loadStatus()"
        >
          {{ busy === 'load' ? '正在刷新…' : '刷新状态' }}
        </button>
      </div>
    </header>

    <div ref="scrollContainer" class="fed-scroll">
      <div class="fed-page">
        <div class="fed-pagehead">
          <span class="fed-cap">FEDERATION · 跨服互联</span>
          <h1>跨服互联</h1>
          <p class="fed-lede">
            和对方的 BB 实例配对。域名只是入口，身份以实例密钥为准；本站账号库不共享，私钥始终留在本机。
          </p>
        </div>

        <section v-if="unavailable" class="fed-board fed-board--amber" role="alert">
          <div class="fed-sechead">
            <h2>业务服务尚未就绪</h2>
            <span class="fed-tag fed-tag--warn">503 instance_unavailable</span>
          </div>
          <p class="fed-hint fed-hint--tone">
            {{ error ?? '请先启动 bb-server 业务服务以初始化本机持久实例密钥，然后再刷新此页面。' }}
          </p>
          <div class="fed-actions">
            <button
              type="button"
              class="fed-key fed-key--sm"
              :disabled="busy !== null"
              @click="federation.loadStatus()"
            >
              重新读取状态
            </button>
          </div>
        </section>

        <template v-else>
          <section v-if="keyConflict" class="fed-board fed-board--rust" role="alert">
            <div class="fed-sechead">
              <h2>
                {{
                  keyConflict.existingPeer
                    ? '旧地址或目标入口已由另一实例应答'
                    : '目标入口应答了不同实例密钥'
                }}
              </h2>
              <span class="fed-tag fed-tag--rust">异钥 · 已隔离</span>
            </div>
            <p class="fed-hint fed-hint--tone">
              <code>{{ keyConflict.domain }}</code> 应答的身份密钥与预期不一致（<code>409 instance_identity_mismatch</code>）。
              <template v-if="keyConflict.existingPeer">
                当前已配对关系仍保留在 <code>{{ keyConflict.existingPeer.domain }}</code>，新密钥不会继承原关系、历史或排队消息。
              </template>
              <template v-else>
                本次操作已拒绝，请重新向对方管理员核对域名与完整公钥指纹。
              </template>
            </p>
            <div class="fed-diff">
              <div class="fed-diff__side">
                <span>预期实例指纹</span>
                <b>{{ shortFingerprint(keyConflict.expectedInstanceId) }}</b>
              </div>
              <div class="fed-diff__arrow">≠</div>
              <div class="fed-diff__side">
                <span>{{ keyConflict.domain }} 实际应答</span>
                <b>
                  {{
                    keyConflict.observedInstanceId
                      ? shortFingerprint(keyConflict.observedInstanceId)
                      : '另一密钥（未匹配）'
                  }}
                </b>
              </div>
              <span class="fed-tag fed-tag--rust">不同实例</span>
            </div>
            <div class="fed-actions">
              <button
                type="button"
                class="fed-key fed-key--rust fed-key--sm"
                @click="openConflictDialog(keyConflict)"
              >
                查看差异
              </button>
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                @click="federation.dismissConflict()"
              >
                清除提示
              </button>
            </div>
          </section>

          <section
            v-for="migration in rebindNotices"
            :key="migration.instanceId"
            class="fed-board fed-board--green"
            role="status"
          >
            <div class="fed-sechead">
              <h2>
                {{ migration.via === 'auto' ? '已自动切换入口（2B 换域通知）' : '已切换至伙伴新入口' }}
              </h2>
              <span class="fed-tag fed-tag--ok">
                {{ migration.via === 'auto' ? '无需你操作' : '已验证' }}
              </span>
            </div>
            <p class="fed-hint fed-hint--tone">
              伙伴实例用同一个密钥更换了入口域名。身份密钥一致，已更新为新地址并保留原配对关系。
            </p>
            <div class="fed-diff">
              <div class="fed-diff__side">
                <span>原入口</span>
                <b>{{ migration.fromDomain }}</b>
              </div>
              <div class="fed-diff__arrow">→</div>
              <div class="fed-diff__side">
                <span>新入口</span>
                <b>{{ migration.toDomain }}</b>
              </div>
              <span class="fed-tag fed-tag--ok">同钥 · v{{ migration.revision }}</span>
            </div>
            <div class="fed-facts">
              <div class="fed-fact">
                <span class="fed-cap">实例密钥</span>
                <span class="fed-mono fed-fact__val">{{ shortFingerprint(migration.instanceId) }}</span>
                <span class="fed-tag fed-tag--ok">与原来一致</span>
              </div>
            </div>
            <div class="fed-actions">
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                @click="openMigrationDialog(migration)"
              >
                查看记录
              </button>
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                @click="federation.dismissRebindNotice(migration.instanceId)"
              >
                知道了
              </button>
            </div>
          </section>

          <section v-if="localMigration" class="fed-board fed-board--green" role="status">
            <div class="fed-sechead">
              <h2>本机域名已迁移</h2>
              <span class="fed-tag fed-tag--ok">版本 v{{ localMigration.revision }}</span>
            </div>
            <div class="fed-diff">
              <div class="fed-diff__side">
                <span>原入口</span>
                <b>{{ localMigration.fromDomain }}</b>
              </div>
              <div class="fed-diff__arrow">→</div>
              <div class="fed-diff__side">
                <span>新入口</span>
                <b>{{ localMigration.toDomain }}</b>
              </div>
              <span class="fed-tag fed-tag--ok">同钥迁移</span>
            </div>
            <p class="fed-hint fed-hint--tone">
              业务进程会使用原密钥签名并持续向已互联伙伴发送 <code>/federation/v1/rebind</code> 自动换域通知；伙伴无需重新配对。
            </p>
            <div class="fed-actions">
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                @click="federation.dismissLocalMigration()"
              >
                知道了
              </button>
            </div>
          </section>

          <section v-if="showGenericError" class="fed-board fed-board--rust" role="alert">
            <div class="fed-sechead">
              <h2>操作未完成</h2>
              <span v-if="errorCode" class="fed-tag fed-tag--rust">{{ errorCode }}</span>
            </div>
            <p class="fed-hint fed-hint--tone">{{ error }}</p>
          </section>

          <section v-if="notice" class="fed-board fed-board--green" role="status">
            <p class="fed-hint fed-hint--tone fed-hint--strong">{{ notice }}</p>
          </section>

          <div class="fed-grid2">
            <section class="fed-board" aria-labelledby="self-card-title">
              <div class="fed-sechead">
                <h2 id="self-card-title">本机身份</h2>
                <span class="fed-cap">THIS INSTANCE</span>
              </div>

              <div v-if="identity" class="fed-idrow">
                <span
                  class="fed-av fed-av--lg"
                  :class="instanceToneClass(binding?.domain ?? identity.instance_id)"
                  aria-hidden="true"
                >
                  {{ instanceInitial(binding?.domain, identity.instance_id) }}
                </span>
                <div class="fed-idrow__text">
                  <b>{{ binding ? binding.domain : '尚未绑定公网域名' }}</b>
                  <span class="fed-mono">
                    {{ binding ? `绑定版本 v${binding.revision}` : '请先验证并绑定指向本机业务的 HTTPS 域名' }}
                  </span>
                </div>
                <span class="fed-tag" :class="bound ? 'fed-tag--ok' : 'fed-tag--warn'">
                  {{ bound ? 'HTTPS 正常' : '未绑定' }}
                </span>
              </div>
              <p v-else class="fed-hint">正在读取本机实例身份…</p>

              <div v-if="identity" class="fed-facts">
                <div class="fed-fact">
                  <span class="fed-cap">密钥指纹</span>
                  <span class="fed-mono fed-fact__val" :title="formatFingerprint(identity.instance_id)">
                    {{ shortFingerprint(identity.instance_id) }}
                  </span>
                  <div class="fed-fact__right">
                    <button
                      type="button"
                      class="fed-key fed-key--paper fed-key--xs"
                      @click="copyValue(identity.instance_id, '本机实例指纹')"
                    >
                      复制
                    </button>
                  </div>
                </div>
                <div class="fed-fact">
                  <span class="fed-cap">管理入口</span>
                  <b class="fed-fact__strong">仅本机回环</b>
                  <div class="fed-fact__right">
                    <span class="fed-tag fed-tag--dash">不开放公网</span>
                  </div>
                </div>
              </div>

              <form class="fed-form" @submit.prevent="submitBindDomain">
                <div class="fed-field">
                  <label for="bind-domain-input">
                    {{ bound ? '公网 HTTPS 域名（同钥换域或重验）' : '绑定公网 HTTPS 域名' }}
                  </label>
                  <input
                    id="bind-domain-input"
                    v-model="bindDomainInput"
                    class="fed-input"
                    type="text"
                    inputmode="url"
                    autocomplete="off"
                    spellcheck="false"
                    placeholder="alpha.bb.test"
                    :disabled="!identity || busy !== null"
                  />
                </div>
                <p v-if="bindValidationError" class="fed-inline-err" role="alert">
                  {{ bindValidationError }}
                </p>
                <div class="fed-actions">
                  <button
                    type="submit"
                    class="fed-key"
                    :disabled="!identity || busy !== null"
                  >
                    {{
                      busy === 'bind'
                        ? '正在验证 HTTPS…'
                        : bound
                          ? '更换 / 重新验证域名'
                          : '绑定本机域名'
                    }}
                  </button>
                </div>
              </form>

              <p class="fed-hint">
                私钥不出现在页面、协议与日志。对方管理员应能用这串完整 64 位指纹对上这台实例。
              </p>
            </section>

            <div class="fed-col">
              <section class="fed-board" aria-labelledby="pairing-card-title">
                <div class="fed-sechead">
                  <h2 id="pairing-card-title">配对与身份核对</h2>
                  <div class="fed-tabs" role="tablist" aria-label="配对方向">
                    <button
                      type="button"
                      role="tab"
                      class="fed-tab"
                      :class="{ 'fed-tab--on': pairingTab === 'accept' }"
                      :aria-selected="pairingTab === 'accept'"
                      @click="pairingTab = 'accept'"
                    >
                      接受邀请
                    </button>
                    <button
                      type="button"
                      role="tab"
                      class="fed-tab"
                      :class="{ 'fed-tab--on': pairingTab === 'invite' }"
                      :aria-selected="pairingTab === 'invite'"
                      @click="pairingTab = 'invite'"
                    >
                      发起邀请
                    </button>
                  </div>
                </div>

                <template v-if="pairingTab === 'accept'">
                  <div v-if="lastConfirmedPeer" class="fed-board fed-board--green fed-board--compact">
                    <div class="fed-sechead">
                      <h2>配对完成</h2>
                      <span class="fed-tag fed-tag--ok">已互联</span>
                    </div>
                    <p class="fed-hint fed-hint--tone">
                      已与 <b>{{ lastConfirmedPeer.domain }}</b>（{{ shortFingerprint(lastConfirmedPeer.identity.instance_id) }}）完成互联。
                    </p>
                  </div>

                  <div v-if="parsedInvitation" class="fed-pendbox">
                    <div class="fed-sechead">
                      <h2>待你核对 · 1</h2>
                      <span class="fed-tag fed-tag--warn">PENDING</span>
                    </div>
                    <div class="fed-pendrow">
                      <span
                        class="fed-av"
                        :class="instanceToneClass(parsedInvitation.payload.issuer.identity.instance_id)"
                        aria-hidden="true"
                      >
                        {{ instanceInitial(acceptPreviewDomain, parsedInvitation.payload.issuer.identity.instance_id) }}
                      </span>
                      <div class="fed-pendrow__text">
                        <b>{{ acceptPreviewDomain }}</b>
                        <p>
                          指纹 {{ shortFingerprint(parsedInvitation.payload.issuer.identity.instance_id) }}
                          · {{ formatExpiryRemaining(parsedInvitation.payload.expires_at) }}
                        </p>
                        <p v-if="acceptHasDomainOverride" class="fed-mono">
                          签名域名：{{ acceptSignedDomain }} · 探测覆盖：{{ acceptPreviewDomain }}
                        </p>
                        <p v-if="acceptPreviewSas" class="fed-mono">
                          核对词（按签名域名）：{{ acceptPreviewSas.join(' · ') }}
                        </p>
                      </div>
                      <button
                        type="button"
                        class="fed-key fed-key--sm"
                        :disabled="!bound || busy !== null"
                        @click="openAcceptModal"
                      >
                        核对并接受
                      </button>
                    </div>
                    <p v-if="!bound" class="fed-inline-err">
                      请先在左侧绑定本机公网域名，才能确认接受配对。
                    </p>
                  </div>

                  <div class="fed-form">
                    <div class="fed-field">
                      <label for="accept-json-input">粘贴对方发来的定向邀请 JSON</label>
                      <textarea
                        id="accept-json-input"
                        v-model="acceptJsonInput"
                        class="fed-textarea"
                        spellcheck="false"
                        placeholder='{"payload":{"invite_id":"...","issuer":{...},"recipient_id":"...","expires_at":...},"signature":"..."}'
                        :disabled="busy !== null"
                      />
                    </div>
                    <div class="fed-field">
                      <label for="accept-issuer-override">发起方新域名（可选，仅发起方签发后换域时填写）</label>
                      <input
                        id="accept-issuer-override"
                        v-model="acceptIssuerDomainOverride"
                        class="fed-input"
                        type="text"
                        inputmode="url"
                        autocomplete="off"
                        spellcheck="false"
                        placeholder="留空则使用邀请内原域名"
                        :disabled="busy !== null"
                      />
                    </div>
                    <p v-if="acceptParseError" class="fed-inline-err" role="alert">
                      {{ acceptParseError }}
                    </p>
                  </div>
                </template>

                <template v-else>
                  <p v-if="!bound" class="fed-inline-err">
                    请先在左侧绑定本机公网域名，再向其他实例发起配对邀请。
                  </p>
                  <form class="fed-form" @submit.prevent="submitInvite">
                    <div class="fed-field">
                      <label for="invite-domain-input">对方公网域名</label>
                      <input
                        id="invite-domain-input"
                        v-model="inviteDomainInput"
                        class="fed-input"
                        type="text"
                        inputmode="url"
                        autocomplete="off"
                        spellcheck="false"
                        placeholder="beta.bb.test"
                        :disabled="!bound || busy !== null"
                      />
                    </div>
                    <div class="fed-field">
                      <label for="invite-instance-id-input">对方实例指纹（64 位 instance_id）</label>
                      <input
                        id="invite-instance-id-input"
                        v-model="inviteInstanceIdInput"
                        class="fed-input fed-mono"
                        type="text"
                        autocomplete="off"
                        spellcheck="false"
                        placeholder="64 位小写十六进制公钥指纹"
                        :disabled="!bound || busy !== null"
                      />
                    </div>
                    <p v-if="inviteValidationError" class="fed-inline-err" role="alert">
                      {{ inviteValidationError }}
                    </p>
                    <div class="fed-actions">
                      <button
                        type="submit"
                        class="fed-key"
                        :disabled="!bound || busy !== null"
                      >
                        {{ busy === 'invite' ? '正在探测并生成…' : '生成定向邀请' }}
                      </button>
                    </div>
                  </form>

                  <div v-if="lastInvitation" class="fed-invite-out">
                    <div class="fed-sechead">
                      <span class="fed-cap">定向邀请已生成</span>
                      <button
                        type="button"
                        class="fed-key fed-key--paper fed-key--xs"
                        @click="copyValue(outgoingInvitationJson, '邀请 JSON')"
                      >
                        复制邀请 JSON
                      </button>
                    </div>
                    <p class="fed-hint">
                      接收方：<code>{{ shortFingerprint(lastInvitation.payload.recipient_id) }}</code> ·
                      有效期至 {{ formatTimestamp(lastInvitation.payload.expires_at) }}
                    </p>
                    <div v-if="outgoingSasWords" class="fed-dsec">
                      <span class="fed-cap">请与对方管理员核对这 4 个词</span>
                      <div class="fed-code">
                        <span v-for="(word, index) in outgoingSasWords" :key="index">{{ word }}</span>
                      </div>
                    </div>
                    <textarea
                      class="fed-textarea"
                      readonly
                      aria-label="生成的定向邀请 JSON"
                      :value="outgoingInvitationJson"
                    />
                  </div>
                </template>
              </section>

              <section class="fed-board fed-board--soft">
                <div class="fed-sechead">
                  <h2>边界</h2>
                  <span class="fed-cap">RULES</span>
                </div>
                <ul class="fed-rules">
                  <li><b>一个域名只绑一个实例。</b>换域名只改地址，不改密钥；伙伴不用重新配对。</li>
                  <li><b>密钥不同就是另一台实例。</b>旧域名被新密钥接管时，不继承关系、历史或排队消息。</li>
                  <li><b>配对只带授权关系。</b>不复制对方账号库，也不借对方做全站搜索。</li>
                </ul>
              </section>
            </div>
          </div>

          <section class="fed-board" aria-labelledby="linked-card-title">
            <div class="fed-sechead">
              <h2 id="linked-card-title">已互联 · {{ peers.length }}</h2>
              <span class="fed-cap">LINKED</span>
            </div>

            <p v-if="!peers.length" class="fed-hint">
              暂无已互联伙伴实例。绑定本机公网域名后，可通过上方「发起邀请」或「接受邀请」建立信任配对。
            </p>

            <div v-else>
              <div
                v-for="peer in peers"
                :key="peer.identity.instance_id"
                class="fed-linkrow"
              >
                <span
                  class="fed-av"
                  :class="instanceToneClass(peer.identity.instance_id)"
                  aria-hidden="true"
                >
                  {{ instanceInitial(peer.domain, peer.identity.instance_id) }}
                </span>
                <div class="fed-linkrow__text">
                  <div class="fed-linkrow__title">
                    <span>{{ peer.domain }}</span>
                    <span class="fed-mono fed-linkrow__ver">v{{ peer.revision }}</span>
                  </div>
                  <div class="fed-linkrow__meta">
                    指纹 {{ shortFingerprint(peer.identity.instance_id) }}
                  </div>
                </div>
                <span class="fed-tag fed-tag--ok">正常</span>
                <span class="fed-tag">
                  {{ peer.revision > 1 || migratedPeerIds.has(peer.identity.instance_id) ? '同钥换域' : '同钥 · 已验证' }}
                </span>
                <span class="fed-tag">
                  队列 {{ queueCountsByPeer[peer.identity.instance_id] ?? 0 }}
                </span>
                <button
                  type="button"
                  class="fed-key fed-key--paper fed-key--sm"
                  @click="copyValue(peer.identity.instance_id, '伙伴指纹')"
                >
                  指纹
                </button>
                <button
                  type="button"
                  class="fed-key fed-key--paper fed-key--sm"
                  @click="activePartnerId = peer.identity.instance_id"
                >
                  详情
                </button>
              </div>
            </div>
          </section>

          <section
            v-if="bindingEvents.length"
            class="fed-board fed-board--soft"
            aria-labelledby="federation-events-title"
          >
            <div class="fed-sechead">
              <h2 id="federation-events-title">持久变更与异钥日志 · {{ bindingEvents.length }}</h2>
              <span class="fed-cap">EVENTS · 非可信列表</span>
            </div>
            <p class="fed-hint">
              由服务端持久保存的换域与异钥观察记录。异钥记录与上方可信伙伴严格隔离，不会自动建立或继承配对关系。
            </p>
            <div
              v-for="ev in bindingEvents"
              :key="ev.sequence"
              class="fed-linkrow"
            >
              <span
                class="fed-av"
                :class="instanceToneClass(ev.observed.identity.instance_id)"
                aria-hidden="true"
              >
                {{ instanceInitial(ev.observed.domain, ev.observed.identity.instance_id) }}
              </span>
              <div class="fed-linkrow__text">
                <div class="fed-linkrow__title">
                  <span>{{ ev.previous.domain }} → {{ ev.observed.domain }}</span>
                  <span class="fed-mono fed-linkrow__ver">#{{ ev.sequence }} · v{{ ev.observed.revision }}</span>
                </div>
                <div class="fed-linkrow__meta">
                  预期 {{ shortFingerprint(ev.previous.identity.instance_id) }} ·
                  实际 {{ shortFingerprint(ev.observed.identity.instance_id) }} ·
                  {{ formatTimestamp(ev.recorded_at) }}
                </div>
              </div>
              <span
                class="fed-tag"
                :class="ev.kind === 'peer_identity_conflict' ? 'fed-tag--rust' : 'fed-tag--ok'"
              >
                {{ ev.kind === 'peer_identity_conflict' ? '异钥观察 · 已隔离' : '2B 同钥换域' }}
              </span>
              <button
                type="button"
                class="fed-key fed-key--paper fed-key--sm"
                @click="openEventDialog(ev)"
              >
                查看详情
              </button>
            </div>
          </section>
        </template>
      </div>
    </div>

    <FederationAcceptDialog
      v-if="acceptDialogOpen && parsedInvitation && identity"
      :invitation="parsedInvitation"
      :issuer-domain-override="acceptIssuerDomainOverride"
      :local-identity="identity"
      :confirmed-peer="lastConfirmedPeer"
      :busy="busy"
      :error="error"
      @confirm="submitConfirmAccept"
      @cancel="acceptDialogOpen = false"
      @finish="finishAcceptDialog"
    />

    <FederationPartnerDialog
      v-if="activePartner"
      :peer="activePartner"
      :queued-count="queueCountsByPeer[activePartner.identity.instance_id] ?? 0"
      :busy="busy"
      :error="error"
      @refresh="submitRefreshPeer"
      @unpair="submitUnpairPeer"
      @copy="copyValue"
      @close="activePartnerId = null"
    />

    <FederationChangeDialog
      v-if="activeChangeMigration || activeChangeConflict"
      :migration="activeChangeMigration"
      :conflict="activeChangeConflict"
      @close="closeChangeDialog"
    />

    <div v-if="toastMessage" class="fed-toast" role="status">{{ toastMessage }}</div>
  </div>
</template>
