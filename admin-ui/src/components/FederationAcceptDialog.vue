<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref } from 'vue';
import type { InstanceBinding, InstanceIdentity, SignedInvitation } from '../api/types';
import {
  computeSasWords,
  formatExpiryRemaining,
  formatFingerprint,
  formatTimestamp,
  instanceDisplayName,
  instanceInitial,
  instanceToneClass,
  shortFingerprint,
} from '../lib/federation-format';
import type { FederationBusyAction } from '../stores/federation-state';

const props = defineProps<{
  invitation: SignedInvitation;
  issuerDomainOverride: string;
  localIdentity: InstanceIdentity;
  confirmedPeer: InstanceBinding | null;
  busy: FederationBusyAction;
  error: string | null;
}>();

const emit = defineEmits<{
  confirm: [];
  cancel: [];
  finish: [];
}>();

const checked = ref(false);
const panel = ref<HTMLElement | null>(null);
let previousFocus: HTMLElement | null = null;

const effectiveDomain = computed(
  () => props.issuerDomainOverride.trim() || props.invitation.payload.issuer.domain,
);
const signedDomain = computed(() => props.invitation.payload.issuer.domain);
const hasDomainOverride = computed(
  () => Boolean(props.issuerDomainOverride.trim() && props.issuerDomainOverride.trim() !== signedDomain.value),
);

const issuerId = computed(() => props.invitation.payload.issuer.identity.instance_id);
const sasWords = computed(() =>
  computeSasWords(
    issuerId.value,
    props.invitation.payload.recipient_id,
    signedDomain.value,
  ),
);
const expiryLabel = computed(() => formatExpiryRemaining(props.invitation.payload.expires_at));
const expiryTime = computed(() => formatTimestamp(props.invitation.payload.expires_at));

function close() {
  if (props.confirmedPeer) {
    emit('finish');
  } else {
    emit('cancel');
  }
}

function submit() {
  if (!checked.value || props.busy !== null) return;
  emit('confirm');
}

function onKeydown(event: KeyboardEvent) {
  if (event.key === 'Escape') {
    event.preventDefault();
    close();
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
    <div class="fed-overlay" @click.self="close">
      <div
        ref="panel"
        class="fed-dialog"
        tabindex="-1"
        role="dialog"
        aria-modal="true"
        aria-labelledby="fed-accept-title"
      >
        <template v-if="confirmedPeer">
          <header class="fed-dialog__head">
            <span class="fed-cap">DONE · 已接受</span>
            <h2 id="fed-accept-title" class="fed-dialog__title">
              已和 {{ instanceDisplayName(confirmedPeer.domain, confirmedPeer.identity.instance_id) }} 互联
            </h2>
            <p class="fed-dialog__lede">
              双方服务端已核验 HTTPS 入口与签名回执。身份以实例密钥为准，域名可在后续同钥迁移。
            </p>
          </header>

          <div class="fed-dialog__body">
            <div class="fed-donebox">
              <span class="fed-donebox__check" aria-hidden="true">✓</span>
              <b>配对完成</b>
              <p class="fed-hint">
                对方账号库没有复制到本站；双方仅保存该实例的配对公钥与入口绑定（版本 v{{ confirmedPeer.revision }}）。
              </p>
            </div>

            <div class="fed-facts">
              <div class="fed-fact">
                <span class="fed-cap">入口</span>
                <span class="fed-mono fed-fact__val">{{ confirmedPeer.domain }}</span>
                <span class="fed-tag fed-tag--ok">HTTPS 已验证</span>
              </div>
              <div class="fed-fact">
                <span class="fed-cap">实例密钥</span>
                <span class="fed-mono fed-fact__val" :title="formatFingerprint(confirmedPeer.identity.instance_id)">
                  {{ shortFingerprint(confirmedPeer.identity.instance_id) }}
                </span>
                <span class="fed-tag">已核对</span>
              </div>
            </div>
          </div>

          <footer class="fed-dialog__foot">
            <button type="button" class="fed-key" @click="emit('finish')">完成</button>
          </footer>
        </template>

        <template v-else>
          <header class="fed-dialog__head">
            <span class="fed-cap">ACCEPT INVITE · 接受邀请</span>
            <h2 id="fed-accept-title" class="fed-dialog__title">
              {{ effectiveDomain }} 想和本站互联
            </h2>
            <p class="fed-dialog__lede">
              先核对身份指纹、4 个核对词和入口地址，再决定是否接受。核对完成前不会建立配对。
            </p>
          </header>

          <div class="fed-dialog__body">
            <div class="fed-target">
              <span
                class="fed-av fed-av--lg"
                :class="instanceToneClass(issuerId)"
                aria-hidden="true"
              >
                {{ instanceInitial(effectiveDomain, issuerId) }}
              </span>
              <div class="fed-target__text">
                <span class="fed-target__name">
                  {{ effectiveDomain }}
                  <span class="fed-tag">邀请方</span>
                </span>
                <span class="fed-mono">
                  邀请版本 v{{ invitation.payload.issuer.revision }} · {{ expiryLabel }}（{{ expiryTime }}）
                </span>
                <span class="fed-mono" v-if="issuerDomainOverride.trim() && issuerDomainOverride.trim() !== invitation.payload.issuer.domain">
                  已覆盖发起方新域名（原邀请域名：{{ invitation.payload.issuer.domain }}）
                </span>
              </div>
            </div>

            <div class="fed-dsec">
              <span class="fed-cap">对方实例身份密钥（完整公钥指纹）</span>
              <div class="fed-fp">{{ formatFingerprint(issuerId) }}</div>
            </div>

            <div class="fed-dsec">
              <span class="fed-cap">本机实例身份指纹</span>
              <div class="fed-fp">{{ formatFingerprint(localIdentity.instance_id) }}</div>
            </div>

            <div class="fed-dsec">
              <span class="fed-cap">和对方管理员核对这 4 个词</span>
              <div class="fed-code">
                <span v-for="(word, index) in sasWords" :key="index">{{ word }}</span>
              </div>
              <p class="fed-hint">
                这 4 个词由发起方指纹、接收方指纹与签名签发域名（<code>{{ signedDomain }}</code>）共同算出。两边念出来一致，再对比完整指纹，才能确认没有被替换。
                <template v-if="hasDomainOverride">
                  当前填写的探测覆盖域名为 <code>{{ effectiveDomain }}</code>，核对词仍以签名域名 <code>{{ signedDomain }}</code> 为准。
                </template>
              </p>
            </div>

            <label class="fed-ckrow">
              <input v-model="checked" type="checkbox" :disabled="busy !== null" />
              <span>
                <b>对方念的也是这 4 个词</b>，且完整身份指纹与入口地址 <code>{{ effectiveDomain }}</code> 一致。
              </span>
            </label>

            <div class="fed-dsec fed-dsec--risk">
              <span class="fed-cap">接受后会发生什么</span>
              <ul class="fed-rules">
                <li>确认后，服务端会向 <code>{{ effectiveDomain }}</code> 发起 HTTPS 验证并提交签名回执。</li>
                <li>不会复制对方注册账号库，也不会借对方实例做全站搜索。</li>
                <li>私钥始终留在本机，不出现在邀请、协议或日志里。</li>
              </ul>
            </div>

            <p v-if="error" class="fed-inline-err" role="alert">{{ error }}</p>
          </div>

          <footer class="fed-dialog__foot">
            <button
              type="button"
              class="fed-key fed-key--paper"
              :disabled="busy !== null"
              @click="emit('cancel')"
            >
              取消
            </button>
            <button
              type="button"
              class="fed-key"
              :disabled="!checked || busy !== null"
              @click="submit"
            >
              {{ busy === 'confirm' ? '正在确认并验证…' : '接受并互联' }}
            </button>
          </footer>
        </template>
      </div>
    </div>
  </Teleport>
</template>
