<script setup lang="ts">
import { nextTick, onScopeDispose, ref, shallowRef } from 'vue';
import { AdminApiError, createAdminApi } from '../api/client';
import type { AdminChatRecall, AdminChatRecallPage } from '../api/types';
import { profileDate } from '../lib/admin-profiles';
import { useAdminState } from '../stores/context';
import './profiles.css';

const state = useAdminState();
const api = createAdminApi(() => state.session.value?.csrf_token ?? null);
const conversationInput = ref('');
const conversationId = ref('');
const records = shallowRef<AdminChatRecallPage>();
const detail = shallowRef<AdminChatRecall>();
const selectedId = ref('');
const cursors = ref<(number | null)[]>([null]);
const page = ref(0);
const listBusy = ref(false);
const detailBusy = ref(false);
const listError = ref('');
const detailError = ref('');
const detailHeading = ref<HTMLHeadingElement>();
let detailOpener: HTMLElement | null = null;
let listRequest: AbortController | undefined;
let detailRequest: AbortController | undefined;

onScopeDispose(() => {
  listRequest?.abort();
  detailRequest?.abort();
});

function errorMessage(cause: unknown, session: typeof state.session.value, fallback: string) {
  if (cause instanceof AdminApiError) {
    if (cause.isUnauthenticated) state.expireSession(session);
    if (cause.status === 422) return '请核对会话 ID 格式。';
    if (cause.status === 404) return '没有找到这条撤回记录。';
    if (cause.status === 503) return '消息库暂不可用，请重试。';
  }
  return fallback;
}

function clearDetail() {
  detailRequest?.abort();
  detailBusy.value = false;
  detailError.value = '';
  detail.value = undefined;
  selectedId.value = '';
}

function closeDetail() {
  clearDetail();
  detailOpener?.focus();
  detailOpener = null;
}

async function readPage(index: number) {
  listRequest?.abort();
  clearDetail();
  const request = listRequest = new AbortController();
  const session = state.session.value;
  const current = conversationId.value;
  listBusy.value = true;
  listError.value = '';
  records.value = undefined;
  page.value = index;
  try {
    const result = await api.listChatRecalls(current, cursors.value[index] ?? null, request.signal);
    if (!request.signal.aborted && state.session.value === session) records.value = result;
  } catch (cause) {
    if (!request.signal.aborted) listError.value = errorMessage(cause, session, '无法读取撤回记录，请重试。');
  } finally {
    if (!request.signal.aborted) listBusy.value = false;
  }
}

function search() {
  const id = conversationInput.value.trim();
  if (!id) return;
  conversationId.value = id;
  cursors.value = [null];
  void readPage(0);
}

function nextPage() {
  const cursor = records.value?.next_before;
  if (cursor == null) return;
  cursors.value[page.value + 1] = cursor;
  void readPage(page.value + 1);
}

async function openDetail(messageId: string, opener?: EventTarget | null) {
  clearDetail();
  selectedId.value = messageId;
  const request = detailRequest = new AbortController();
  const session = state.session.value;
  const current = conversationId.value;
  if (opener instanceof HTMLElement) {
    detailOpener = opener;
    void nextTick(() => {
      if (!request.signal.aborted) detailHeading.value?.focus();
    });
  }
  detailBusy.value = true;
  try {
    const result = await api.getChatRecall(current, messageId, request.signal);
    if (request.signal.aborted || state.session.value !== session) return;
    if (result.conversation_id !== current || result.message_id !== messageId)
      throw new Error('撤回记录与当前查询不匹配');
    detail.value = result;
  } catch (cause) {
    if (!request.signal.aborted) detailError.value = errorMessage(cause, session, '无法读取这条记录，请重试。');
  } finally {
    if (!request.signal.aborted) detailBusy.value = false;
  }
}
</script>

<template>
  <div class="profiles">
    <header class="profiles-top">
      <strong>聊天审计</strong>
      <div><span class="profiles-tag">仅本机</span><strong>{{ state.session.value?.username }}</strong></div>
    </header>
    <div class="profiles-scroll">
      <section class="profiles-page" aria-labelledby="recall-title">
        <div class="profiles-title">
          <h1 id="recall-title">撤回记录</h1>
        </div>
        <form class="recall-search" @submit.prevent="search">
          <label for="recall-conversation">会话 ID</label>
          <input id="recall-conversation" v-model="conversationInput" class="profiles-field"
            required maxlength="70" autocomplete="off" spellcheck="false" />
          <button type="submit" class="btn btn--primary">查询</button>
        </form>
        <div v-if="conversationId" class="recall-board" :aria-busy="listBusy">
          <p v-if="listBusy" class="profiles-empty" role="status">正在查询撤回记录…</p>
          <div v-else-if="listError" class="profiles-empty">
            <p role="alert">{{ listError }}</p>
            <button type="button" class="btn" @click="readPage(page)">重试</button>
          </div>
          <table v-else-if="records?.items.length" class="recall-table">
            <thead>
              <tr>
                <th scope="col">消息 ID</th><th scope="col">状态</th>
                <th scope="col">撤回人</th><th scope="col">撤回时间</th><th scope="col">原文</th>
              </tr>
            </thead>
            <tbody>
              <tr v-for="row in records.items" :key="row.message_id">
                <td>
                  <button type="button" class="recall-record" :aria-expanded="selectedId === row.message_id"
                    :aria-controls="selectedId === row.message_id ? 'recall-detail' : undefined"
                    @click="selectedId === row.message_id ? closeDetail() : openDetail(row.message_id, $event.currentTarget)">
                    {{ row.message_id }}
                  </button>
                </td>
                <td><span class="profiles-tag">已撤回</span></td>
                <td>{{ row.recall.recalled_by_name }}</td>
                <td><time :datetime="row.recall.recalled_at" :title="row.recall.recalled_at">
                  {{ profileDate(row.recall.recalled_at) }}
                </time></td>
                <td>{{ row.has_original ? '可查' : '本机未保留' }}</td>
              </tr>
            </tbody>
          </table>
          <p v-else class="profiles-empty" role="status">此会话暂无撤回记录。</p>
        </div>
        <nav v-if="records && (page > 0 || records.next_before !== null)" class="profiles-pager" aria-label="撤回记录分页">
          <span aria-current="page">第 {{ page + 1 }} 页</span>
          <div>
            <button type="button" class="btn" :disabled="page === 0" @click="readPage(page - 1)">上一页</button>
            <button type="button" class="btn" :disabled="records.next_before === null" @click="nextPage">下一页</button>
          </div>
        </nav>
        <section v-if="selectedId" id="recall-detail" class="recall-board recall-detail"
          aria-labelledby="recall-detail-title" :aria-busy="detailBusy">
          <header>
            <h2 id="recall-detail-title" ref="detailHeading" tabindex="-1">撤回详情</h2>
            <button type="button" class="btn btn--quiet" @click="closeDetail">关闭详情</button>
          </header>
          <p class="recall-id">{{ selectedId }}</p>
          <p v-if="detailBusy" role="status">正在读取撤回详情…</p>
          <template v-else-if="detailError">
            <p role="alert">{{ detailError }}</p>
            <button type="button" class="btn" @click="openDetail(selectedId)">重试</button>
          </template>
          <template v-else-if="detail">
            <dl>
              <div><dt>状态</dt><dd>已撤回</dd></div>
              <div><dt>撤回人</dt><dd>{{ detail.recall.recalled_by_name }}（{{ detail.recall.recalled_by }}）</dd></div>
              <div><dt>撤回时间</dt><dd><time :datetime="detail.recall.recalled_at">{{ detail.recall.recalled_at }}</time></dd></div>
            </dl>
            <h3>原消息记录</h3>
            <p v-if="detail.original === null">此服务器仅保留撤回记录，原文已抹除。</p>
            <pre v-else>{{ JSON.stringify(detail.original, null, 2) }}</pre>
          </template>
        </section>
      </section>
    </div>
  </div>
</template>

<style scoped>
.recall-search {
  display: grid;
  grid-template-columns: auto minmax(240px, 620px) auto;
  align-items: center;
  justify-content: start;
  gap: 12px;
}

.recall-search input,
.recall-id { font-family: var(--mono); }

.recall-board {
  background: var(--p-face);
  border: var(--p-w) solid var(--p-line);
  border-radius: 16px;
}

.recall-table {
  width: 100%;
  border-collapse: collapse;
  text-align: left;
}

.recall-table :is(th, td) { padding: 12px 16px; }
.recall-table th { color: var(--p-muted); }
.recall-table td { border-top: 1px solid var(--p-edge); }

.recall-record {
  min-height: 28px;
  padding: 6px 0;
  border: 0;
  background: none;
  color: var(--p-rust);
  cursor: pointer;
  text-align: left;
  text-decoration: underline;
  overflow-wrap: anywhere;
}

.recall-detail { display: grid; gap: 10px; padding: 20px; }
.recall-detail header { display: flex; align-items: center; justify-content: space-between; gap: 12px; }
.recall-detail dl { display: grid; gap: 6px; margin: 0; }
.recall-detail dl div { display: grid; grid-template-columns: 6em minmax(0, 1fr); }
.recall-detail :is(dt, .recall-id) { color: var(--p-muted); }
.recall-detail :is(dd, pre) { overflow-wrap: anywhere; }
.recall-detail dd { margin: 0; }
.recall-detail pre { margin: 0; padding: 14px; background: var(--p-soft); white-space: pre-wrap; }
.recall-detail button { justify-self: start; }
</style>
