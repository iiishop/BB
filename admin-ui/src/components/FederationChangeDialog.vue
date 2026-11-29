<script setup lang="ts">
import { nextTick, onBeforeUnmount, onMounted, ref } from 'vue';
import { formatFingerprint, shortFingerprint } from '../lib/federation-format';
import type { KeyConflictNotice, PeerMigrationNotice } from '../stores/federation-state';

const props = defineProps<{
  migration: PeerMigrationNotice | null;
  conflict: KeyConflictNotice | null;
}>();

const emit = defineEmits<{
  close: [];
}>();

const panel = ref<HTMLElement | null>(null);
let previousFocus: HTMLElement | null = null;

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
        aria-labelledby="fed-change-title"
      >
        <template v-if="conflict">
          <header class="fed-dialog__head">
            <span class="fed-cap">KEY MISMATCH · 异钥隔离</span>
            <h2 id="fed-change-title" class="fed-dialog__title">
              {{ conflict.domain }} 应答了不同实例密钥
            </h2>
            <p class="fed-dialog__lede">
              核对未通过。密钥不同即视为另一台实例，已停止本次绑定或地址切换。
            </p>
          </header>

          <div class="fed-dialog__body">
            <div class="fed-diff">
              <div class="fed-diff__side">
                <span>预期实例指纹</span>
                <b>{{ shortFingerprint(conflict.expectedInstanceId) }}</b>
              </div>
              <div class="fed-diff__arrow">≠</div>
              <div class="fed-diff__side">
                <span>{{ conflict.domain }} 实际应答</span>
                <b>
                  {{
                    conflict.observedInstanceId
                      ? shortFingerprint(conflict.observedInstanceId)
                      : '另一密钥（未匹配）'
                  }}
                </b>
              </div>
              <span class="fed-tag fed-tag--rust">不同实例</span>
            </div>

            <div class="fed-facts">
              <div v-if="conflict.existingPeer" class="fed-fact">
                <span class="fed-cap">保留入口</span>
                <span class="fed-mono fed-fact__val">{{ conflict.existingPeer.domain }}</span>
                <span class="fed-tag fed-tag--ok">v{{ conflict.existingPeer.revision }} · 未受影响</span>
              </div>
              <div class="fed-fact">
                <span class="fed-cap">异常地址</span>
                <span class="fed-mono fed-fact__val">{{ conflict.domain }}</span>
                <span class="fed-tag fed-tag--rust">已拒绝</span>
              </div>
            </div>

            <div class="fed-dsec">
              <span class="fed-cap">预期完整身份密钥</span>
              <div class="fed-fp">{{ formatFingerprint(conflict.expectedInstanceId) }}</div>
            </div>

            <div v-if="conflict.observedInstanceId" class="fed-dsec">
              <span class="fed-cap">实际观察到的异钥指纹</span>
              <div class="fed-fp">{{ formatFingerprint(conflict.observedInstanceId) }}</div>
            </div>

            <div class="fed-dsec fed-dsec--risk">
              <span class="fed-cap">不会发生的事</span>
              <ul class="fed-rules">
                <li>旧域名如果换成了另一个密钥，不会自动把关系、历史或排队消息交过去。</li>
                <li>若确需与新实例建交，请由管理员重新核对新指纹并发起新邀请。</li>
              </ul>
            </div>
          </div>
        </template>

        <template v-else-if="migration">
          <header class="fed-dialog__head">
            <span class="fed-cap">ADDRESS CHANGE · 换域 2B</span>
            <h2 id="fed-change-title" class="fed-dialog__title">
              {{ migration.fromDomain }} → {{ migration.toDomain }}
            </h2>
            <p class="fed-dialog__lede">
              已验证新入口由同一实例密钥签名并控制 HTTPS，原配对关系保留。
            </p>
          </header>

          <div class="fed-dialog__body">
            <div class="fed-facts">
              <div class="fed-fact">
                <span class="fed-cap">原入口</span>
                <span class="fed-mono fed-fact__val">{{ migration.fromDomain }}</span>
              </div>
              <div class="fed-fact">
                <span class="fed-cap">新入口</span>
                <span class="fed-mono fed-fact__val">{{ migration.toDomain }}</span>
                <span class="fed-tag fed-tag--ok">v{{ migration.revision }} · 已验证</span>
              </div>
              <div class="fed-fact">
                <span class="fed-cap">实例密钥</span>
                <span class="fed-mono fed-fact__val">{{ shortFingerprint(migration.instanceId) }}</span>
                <span class="fed-tag fed-tag--ok">与原来一致</span>
              </div>
              <div class="fed-fact">
                <span class="fed-cap">切换方式</span>
                <span class="fed-fact__val">
                  {{ migration.via === 'auto' ? '同钥自动切换（2B 通知）' : '管理员手动刷新验证' }}
                </span>
              </div>
            </div>

            <div class="fed-dsec">
              <span class="fed-cap">完整身份密钥</span>
              <div class="fed-fp">{{ formatFingerprint(migration.instanceId) }}</div>
            </div>

            <div class="fed-dsec fed-dsec--risk">
              <span class="fed-cap">不会发生的事</span>
              <ul class="fed-rules">
                <li>旧域名如果换成另一个密钥，不会自动把关系、历史或排队消息交过去。</li>
                <li>同钥换域不需要重新配对，也不会复制对方的注册账号。</li>
              </ul>
            </div>
          </div>
        </template>

        <footer class="fed-dialog__foot">
          <button type="button" class="fed-key fed-key--paper" @click="emit('close')">关闭</button>
        </footer>
      </div>
    </div>
  </Teleport>
</template>
