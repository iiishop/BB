<script setup lang="ts">
import { computed, ref, watch } from 'vue';
import type { AdminProfilePage } from '../api/types';
import ProfileAvatar from '../components/ProfileAvatar.vue';
import ProfileDrawer from '../components/ProfileDrawer.vue';
import { profileDate, profileName, profileNumber, useProfilesApi, type Profile, type ProfileKind } from '../lib/admin-profiles';
import { useAdminState } from '../stores/context';
import './profiles.css';

const { session } = useAdminState();
const { api, errorMessage } = useProfilesApi();
const kind = ref<ProfileKind>('users');
const group = computed(() => kind.value === 'groups');
const size = computed(() => group.value ? 6 : 8);
const numberLabel = computed(() => group.value ? '群号' : 'BB 号');
const searchLabel = computed(() => group.value ? '搜索群名或群号' : '搜索昵称或 BB 号');
const query = ref('');
const keyword = computed(() => query.value.trim().toLocaleLowerCase());
const browsePage = ref(0);
const cursors = ref<(string | null)[]>([null]);
const browseRows = ref<Profile[]>([]);
const nextCursor = ref<string | null>(null);
const browseBusy = ref(true);
const browseError = ref('');
const listRevision = ref(0);
const listScroll = ref<HTMLElement>();
const searchPage = ref(0);

const selected = ref<Profile | null>(null);
const opener = ref<HTMLButtonElement>();
const needsIndex = ref(false);
const index = ref<Profile[] | null>(null);
const indexError = ref('');
const indexRevision = ref(0);
const feedback = ref('');

watch([kind, browsePage, listRevision], async ([current, page], _, onCleanup) => {
  const abort = new AbortController();
  onCleanup(() => abort.abort());
  browseBusy.value = true;
  browseError.value = '';
  try {
    const read = current === 'users' ? api.listUsers : api.listGroups;
    const result = await read({ after: cursors.value[page], limit: size.value, signal: abort.signal });
    if (abort.signal.aborted) return;
    if (!result.items.length && page > 0) {
      browsePage.value -= 1;
      return;
    }
    browseRows.value = result.items;
    nextCursor.value = result.next_cursor;
  } catch (cause) {
    if (!abort.signal.aborted) browseError.value = errorMessage(cause, '列表读取失败，请重试。');
  } finally {
    if (!abort.signal.aborted) browseBusy.value = false;
  }
}, { immediate: true });

// The admin contract offers a number cursor. Read all pages only when a search
// or a cross-page same-name lookup needs them.
watch([kind, needsIndex, indexRevision], async ([current, needed], _, onCleanup) => {
  const abort = new AbortController();
  onCleanup(() => abort.abort());
  index.value = null;
  indexError.value = '';
  if (!needed) return;
  const read = current === 'users' ? api.listUsers : api.listGroups;
  try {
    const all: Profile[] = [];
    let after: string | null = null;
    do {
      const result: AdminProfilePage<Profile> = await read({ after, limit: 100, signal: abort.signal });
      if (abort.signal.aborted) return;
      all.push(...result.items);
      after = result.next_cursor;
    } while (after);
    index.value = all;
  } catch (cause) {
    if (!abort.signal.aborted) indexError.value = errorMessage(cause, '无法查找同名资料，请重试。');
  }
});

watch(keyword, (value) => {
  searchPage.value = 0;
  if (value) needsIndex.value = true;
});

const matches = computed(() => (index.value ?? []).filter((row) =>
  profileNumber(row).includes(keyword.value) || profileName(row).toLocaleLowerCase().includes(keyword.value)));
const pageIndex = computed(() => keyword.value ? searchPage.value : browsePage.value);
const lastSearchPage = computed(() => Math.max(0, Math.ceil(matches.value.length / size.value) - 1));
watch(lastSearchPage, (last) => {
  if (index.value && searchPage.value > last) searchPage.value = last;
});
const rows = computed(() => keyword.value
  ? matches.value.slice(pageIndex.value * size.value, (pageIndex.value + 1) * size.value)
  : browseRows.value);
const total = computed(() => keyword.value ? matches.value.length : index.value?.length);
const busy = computed(() => keyword.value ? !index.value && !indexError.value : browseBusy.value);
const listError = computed(() => keyword.value ? indexError.value : browseError.value);
const hasNext = computed(() => keyword.value ? pageIndex.value < lastSearchPage.value : !!nextCursor.value);
const nameCounts = computed(() => {
  const counts = new Map<string, number>();
  for (const row of index.value ?? browseRows.value) {
    const name = profileName(row);
    counts.set(name, (counts.get(name) ?? 0) + 1);
  }
  return counts;
});
const sameNames = computed(() => {
  if (!selected.value) return [];
  const name = profileName(selected.value);
  return (index.value ?? []).filter((row) => profileName(row) === name);
});

function switchKind(next: ProfileKind) {
  if (next === kind.value) return;
  kind.value = next;
  browseRows.value = [];
  cursors.value = [null];
  nextCursor.value = null;
  browsePage.value = 0;
  query.value = '';
  searchPage.value = 0;
  needsIndex.value = false;
  feedback.value = '';
  listScroll.value?.scrollTo({ top: 0 });
}

function goPage(step: number) {
  if (busy.value || (step < 0 ? pageIndex.value === 0 : !hasNext.value)) return;
  if (keyword.value) {
    searchPage.value += step;
  } else {
    if (step > 0) cursors.value[browsePage.value + 1] = nextCursor.value;
    browsePage.value += step;
  }
  listScroll.value?.scrollTo({ top: 0 });
}

function openRecord(row: Profile, event: MouseEvent) {
  opener.value = event.currentTarget as HTMLButtonElement;
  needsIndex.value = true;
  selected.value = row;
  feedback.value = '';
}

function closeRecord(refresh = false) {
  selected.value = null;
  opener.value?.focus({ preventScroll: true });
  if (refresh) refreshList();
}

function acceptSaved(row: Profile) {
  const number = profileNumber(row);
  const replace = (item: Profile) => profileNumber(item) === number ? row : item;
  browseRows.value = browseRows.value.map(replace);
  if (browseBusy.value) listRevision.value += 1;
  if (index.value) index.value = index.value.map(replace);
  else indexRevision.value += 1;
  selected.value = row;
}

function acceptRemoval() {
  feedback.value = group.value ? '群已解散。' : '用户已删除。';
  closeRecord();
  refreshList();
  listScroll.value?.focus({ preventScroll: true });
}

function refreshList() {
  listRevision.value += 1;
  indexRevision.value += 1;
}

function retryList() {
  if (keyword.value) indexRevision.value += 1;
  else listRevision.value += 1;
}
</script>

<template>
  <div class="profiles">
    <svg class="profiles-filter" width="0" height="0" aria-hidden="true">
      <filter id="profile-ink" x="-3%" y="-6%" width="106%" height="112%" color-interpolation-filters="sRGB">
        <feTurbulence type="fractalNoise" baseFrequency=".021" numOctaves="2" seed="4" result="warp" />
        <feDisplacementMap in="SourceGraphic" in2="warp" scale="1.2" xChannelSelector="R" yChannelSelector="G" />
      </filter>
    </svg>
    <header class="profiles-top">
      <div><small>站点资料 / SITE DATA</small> <strong>用户与群组</strong></div>
      <div><span class="profiles-tag">仅本机</span><strong>{{ session?.username }}</strong></div>
    </header>
    <div ref="listScroll" class="profiles-scroll" tabindex="-1">
      <section class="profiles-page" aria-labelledby="profiles-title">
        <div class="profiles-title">
          <small>本站数据 / SITE DATA</small>
          <h1 id="profiles-title">本站用户与群组</h1>
          <p>修改昵称、群名和头像，查看群成员。删除用户与移除群前，先核对号码与影响。</p>
        </div>

        <div class="profiles-tools">
          <div class="profiles-segment" role="group" aria-label="对象类型">
            <button type="button" :aria-pressed="!group" @click="switchKind('users')">用户</button>
            <button type="button" :aria-pressed="group" @click="switchKind('groups')">群组</button>
          </div>
          <label class="profiles-field profiles-search">
            <svg viewBox="0 0 20 20" width="17" height="17" fill="none" stroke="currentColor"
              stroke-width="1.6" stroke-linecap="round" aria-hidden="true">
              <circle cx="8.5" cy="8.5" r="5.5" /><path d="m12.5 12.5 4.5 4.5" />
            </svg>
            <input v-model="query" type="search" :placeholder="searchLabel" :aria-label="searchLabel"
              autocomplete="off" spellcheck="false" />
            <span v-if="keyword && index" class="profiles-tag">{{ matches.length }} 条</span>
          </label>
        </div>

        <div class="profiles-list-meta">
          <small>按{{ numberLabel }}排序</small>
          <small>同名对象按{{ numberLabel }}区分</small>
        </div>
        <p v-if="feedback" class="profiles-feedback" role="status">{{ feedback }}</p>
        <div class="profiles-board profiles-results" :aria-busy="busy">
          <p v-if="busy" class="profiles-empty" role="status">{{ keyword ? '正在搜索…' : '正在读取列表…' }}</p>
          <div v-else-if="listError" class="profiles-empty">
            <p role="alert">{{ listError }}</p>
            <button type="button" class="profiles-key" @click="retryList">重试</button>
          </div>
          <div v-else-if="!rows.length" class="profiles-empty">
            <strong>{{ keyword ? '没有找到匹配的资料' : (group ? '暂无群组' : '暂无用户') }}</strong>
            <button v-if="keyword" type="button" class="profiles-key" @click="query = ''">清空搜索</button>
          </div>
          <table v-else class="profiles-table" :class="{ 'profiles-table--groups': group }">
            <thead>
              <tr>
                <th scope="col">{{ group ? '群组' : '用户' }}</th>
                <th v-if="group" scope="col">创建者</th>
                <th scope="col">{{ group ? '创建时间' : '注册时间' }}</th>
                <th scope="col">最后发言</th>
                <th scope="col"><span class="visually-hidden">查看资料</span></th>
              </tr>
            </thead>
            <tbody>
              <tr v-for="row in rows" :key="profileNumber(row)">
                <td>
                  <button type="button" class="profiles-record" @click="openRecord(row, $event)">
                    <ProfileAvatar :avatar="row" :name="profileName(row)" />
                    <span class="profiles-record-text">
                      <span class="profiles-record-name">
                        <strong :title="profileName(row)">{{ profileName(row) }}</strong>
                        <span v-if="(nameCounts.get(profileName(row)) ?? 0) > 1" class="profiles-tag is-warning">
                          同名<span v-if="index">&nbsp;{{ nameCounts.get(profileName(row)) }}</span>
                        </span>
                        <span v-if="'status' in row && row.status === 'dissolved'" class="profiles-tag">已解散</span>
                      </span>
                      <span class="profiles-id">{{ numberLabel }} {{ profileNumber(row) }}</span>
                    </span>
                  </button>
                </td>
                <td v-if="'creator' in row" :title="row.creator.username">{{ row.creator.username }}</td>
                <td><span>{{ profileDate('created_at' in row ? row.created_at : row.registered_at, '未记录') }}</span></td>
                <td><span :class="{ 'profiles-tag': !row.last_spoke_at }">{{ profileDate(row.last_spoke_at) }}</span></td>
                <td aria-hidden="true">↗</td>
              </tr>
            </tbody>
          </table>
        </div>
        <nav v-if="!busy && !listError && rows.length" class="profiles-pager" aria-label="列表分页">
          <small>
            {{ total === undefined ? `本页 ${rows.length} 条` : `共 ${total} 条` }} · 第 {{ pageIndex + 1 }} 页
          </small>
          <div>
            <button type="button" class="profiles-key" :disabled="pageIndex === 0" @click="goPage(-1)">← 上一页</button>
            <span class="profiles-page-number" aria-current="page">{{ pageIndex + 1 }}</span>
            <button type="button" class="profiles-key" :disabled="!hasNext" @click="goPage(1)">下一页 →</button>
          </div>
        </nav>
      </section>
    </div>

    <ProfileDrawer v-if="selected" :record="selected" :same-names="sameNames" :index-error="indexError"
      @retry-index="indexRevision += 1" @switch="selected = $event" @close="closeRecord"
      @saved="acceptSaved" @removed="acceptRemoval" />
  </div>
</template>
