<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { onBeforeRouteLeave } from 'vue-router';
import type { AdminAvatarEdit, AdminAvatarMime, AdminGroupMember } from '../api/types';
import { avatarSource, profileDate, profileName, profileNumber, useProfilesApi, type Profile } from '../lib/admin-profiles';
import { useAdminState } from '../stores/context';
import ProfileAvatar from './ProfileAvatar.vue';

const props = defineProps<{ record: Profile; sameNames: Profile[]; indexError: string }>();
const emit = defineEmits<{
  close: [refresh: boolean];
  switch: [record: Profile];
  saved: [record: Profile];
  removed: [];
  retryIndex: [];
}>();
const { authenticated } = useAdminState();
const { api, errorMessage } = useProfilesApi();
const drawer = ref<HTMLDialogElement>();
const confirmation = ref<HTMLDialogElement>();
const drawerBody = ref<HTMLElement>();
const closeButton = ref<HTMLButtonElement>();
const fileInput = ref<HTMLInputElement>();
const canvas = ref<HTMLCanvasElement>();

const number = computed(() => profileNumber(props.record));
const numberLabel = computed(() => group.value ? '群号' : 'BB 号');
const name = computed(() => profileName(props.record));
const group = computed(() => 'group_number' in props.record ? props.record : null);
const registeredAt = computed(() => 'registered_at' in props.record ? props.record.registered_at : null);
const dissolved = computed(() => group.value?.status === 'dissolved');
const actionLabel = computed(() => group.value ? '移除' : '删除');
const sameIndex = computed(() => props.sameNames.findIndex((row) => profileNumber(row) === number.value));

const panel = ref<'profile' | 'members'>('profile');
const draftName = ref('');
const avatarEdit = ref<AdminAvatarEdit>({});
const picking = ref(false);
let fileSelection = 0;
const saving = ref(false);
const saveError = ref('');
const saved = ref(false);
const receipt = ref<{ record: Profile; avatarChanged: boolean }>();
const dirty = computed(() => !receipt.value &&
  (draftName.value.trim() !== name.value || !!avatarEdit.value.avatar || !!avatarEdit.value.reset_avatar));

const mode = ref<'danger' | 'discard'>('discard');
const pending = ref<() => void>();
const removing = ref(false);
const removeError = ref('');
let active = true;

const members = ref<AdminGroupMember[]>([]);
const memberCursor = ref<string | null>(null);
const memberBusy = ref(false);
const memberError = ref('');
const membersLoaded = ref(false);
let memberRequest: AbortController | undefined;
const repeatedMemberNames = computed(() => {
  const seen = new Set<string>();
  const repeated = new Set<string>();
  for (const member of members.value) {
    if (seen.has(member.username)) repeated.add(member.username);
    seen.add(member.username);
  }
  return repeated;
});

const validMimes: readonly AdminAvatarMime[] = ['image/png', 'image/jpeg', 'image/webp'];

function resetAvatarDraft() {
  fileSelection += 1;
  picking.value = false;
  avatarEdit.value = {};
  if (fileInput.value) fileInput.value.value = '';
}

function resetDraft(row: Profile = props.record) {
  draftName.value = profileName(row);
  resetAvatarDraft();
  saveError.value = '';
  saved.value = false;
}

watch(number, () => {
  memberRequest?.abort();
  members.value = [];
  memberCursor.value = null;
  memberBusy.value = false;
  memberError.value = '';
  membersLoaded.value = false;
  receipt.value = undefined;
  panel.value = 'profile';
  resetDraft();
  drawerBody.value?.scrollTo({ top: 0 });
}, { immediate: true });

onMounted(() => drawer.value?.showModal());
onBeforeUnmount(() => {
  active = false;
  fileSelection += 1;
  memberRequest?.abort();
});
onBeforeRouteLeave(() => {
  if (!authenticated.value) return true;
  if (saving.value || removing.value) return false;
  return !dirty.value || window.confirm('放弃未保存的修改？');
});

function showConfirmation(nextMode: 'danger' | 'discard', next?: () => void) {
  mode.value = nextMode;
  pending.value = next;
  removeError.value = '';
  void nextTick(() => confirmation.value?.showModal());
}

function guarded(next: () => void) {
  if (saving.value || removing.value || picking.value) return;
  if (dirty.value) showConfirmation('discard', next);
  else next();
}

function closeDrawer() {
  drawer.value?.close();
  emit('close', !!receipt.value);
}

function requestClose() {
  guarded(closeDrawer);
}

function switchSame(step: number) {
  const items = props.sameNames;
  const next = items[(sameIndex.value + step + items.length) % items.length];
  if (next) guarded(() => {
    emit('switch', next);
    closeButton.value?.focus({ preventScroll: true });
  });
}

function cancelConfirmation() {
  if (removing.value) return;
  pending.value = undefined;
  confirmation.value?.close();
}

function keepDialogFocus(event: KeyboardEvent) {
  const dialog = event.currentTarget as HTMLDialogElement;
  const controls = [...dialog.querySelectorAll<HTMLElement>('button:not(:disabled), input:not(:disabled)')]
    .filter((control) => control.getClientRects().length);
  const first = controls[0];
  const last = controls.at(-1);
  const boundary = event.shiftKey ? first : last;
  if (!boundary || document.activeElement !== boundary) return;
  event.preventDefault();
  (event.shiftKey ? last : first)?.focus();
}

function discard() {
  const next = pending.value;
  pending.value = undefined;
  cancelConfirmation();
  resetDraft();
  next?.();
}

async function loadMembers() {
  if (!group.value || dissolved.value || memberBusy.value) return;
  const current = new AbortController();
  memberRequest = current;
  memberBusy.value = true;
  memberError.value = '';
  try {
    const page = await api.listGroupMembers(number.value, {
      after: memberCursor.value, limit: 25, signal: current.signal,
    });
    if (current.signal.aborted) return;
    members.value = [...members.value, ...page.items];
    memberCursor.value = page.next_cursor;
    membersLoaded.value = true;
  } catch (cause) {
    if (!current.signal.aborted) memberError.value = errorMessage(cause, '群成员读取失败，请重试。');
  } finally {
    if (!current.signal.aborted) memberBusy.value = false;
  }
}

function showMembers() {
  panel.value = 'members';
  if (!membersLoaded.value) void loadMembers();
}

function readBase64(file: File) {
  return new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result).split(',', 2)[1] ?? '');
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(file);
  });
}

async function chooseAvatar(event: Event) {
  const input = event.target as HTMLInputElement;
  const file = input.files?.[0];
  input.value = '';
  if (!file) return;
  if (!validMimes.some((mime) => mime === file.type) || !file.size || file.size > 5 * 1024 * 1024) {
    saveError.value = '请选择 5 MiB 以内的 PNG、JPEG 或 WebP 图片。';
    return;
  }

  const selection = ++fileSelection;
  picking.value = true;
  saveError.value = '';
  try {
    const base64 = await readBase64(file);
    const bitmap = await createImageBitmap(file);
    try {
      if (selection !== fileSelection) return;
      avatarEdit.value = { avatar: { base64, mime_type: file.type as AdminAvatarMime } };
      await nextTick();
      const context = canvas.value?.getContext('2d');
      const square = Math.min(bitmap.width, bitmap.height);
      context?.clearRect(0, 0, 56, 56);
      context?.drawImage(bitmap, (bitmap.width - square) / 2, (bitmap.height - square) / 2, square, square, 0, 0, 56, 56);
    } finally {
      bitmap.close();
    }
  } catch {
    if (selection === fileSelection) saveError.value = '无法读取这张图片，请重新选择。';
  } finally {
    if (selection === fileSelection) picking.value = false;
  }
}

async function verifySaved() {
  const expected = receipt.value;
  if (!expected) return;
  const id = profileNumber(expected.record);
  const read = 'group_number' in expected.record ? api.listGroups : api.listUsers;
  // The list cursor is exclusive and numbers are ordered as eight-digit strings.
  const result = await read({ after: id === '10000000' ? null : String(Number(id) - 1), limit: 1 });
  const found = result.items[0];
  if (!found || profileNumber(found) !== id || profileName(found) !== profileName(expected.record) ||
      (expected.avatarChanged && found.avatar_version !== expected.record.avatar_version)) {
    throw new Error('readback_mismatch');
  }
  if (expected.avatarChanged) {
    const image = new Image();
    image.src = avatarSource(found);
    await image.decode();
  }
  if (!active) return;
  receipt.value = undefined;
  resetDraft(found);
  emit('saved', found);
  saved.value = true;
}

async function save() {
  if (saving.value || picking.value || dissolved.value || (!dirty.value && !receipt.value)) return;
  const trimmed = draftName.value.trim();
  const changedName = trimmed !== name.value;
  const length = Array.from(trimmed).length;
  const min = group.value ? 1 : 3;
  const max = group.value ? 80 : 24;
  if (!receipt.value && changedName && (length < min || length > max)) {
    saveError.value = `${group.value ? '群名' : '昵称'}须为 ${min}–${max} 个字符。`;
    return;
  }

  saving.value = true;
  saved.value = false;
  saveError.value = '';
  try {
    if (!receipt.value) {
      const avatarChanged = !!avatarEdit.value.avatar || !!avatarEdit.value.reset_avatar;
      const wrote = group.value
        ? await api.editGroup(number.value, { ...avatarEdit.value, ...(changedName ? { name: trimmed } : {}) })
        : await api.editUser(number.value, { ...avatarEdit.value, ...(changedName ? { username: trimmed } : {}) });
      if (!active) return;
      receipt.value = { record: wrote, avatarChanged };
    }
    await verifySaved();
  } catch (cause) {
    if (active) {
      const message = errorMessage(cause, '请检查连接后重试。');
      saveError.value = receipt.value ? `资料已写入，读回失败。${message}` : `保存失败。${message}`;
    }
  } finally {
    saving.value = false;
  }
}

function askRemoval() {
  if (dissolved.value || receipt.value) return;
  guarded(() => showConfirmation('danger'));
}

async function remove() {
  if (removing.value || mode.value !== 'danger' || dissolved.value) return;
  removing.value = true;
  removeError.value = '';
  try {
    if (group.value) await api.dissolveGroup(number.value);
    else await api.deleteUser(number.value);
    if (!active) return;
    confirmation.value?.close();
    drawer.value?.close();
    emit('removed');
  } catch (cause) {
    if (active) removeError.value = errorMessage(cause, `${actionLabel.value}失败，请重试。`);
  } finally {
    removing.value = false;
  }
}
</script>

<template>
  <dialog ref="drawer" class="profiles-drawer" aria-labelledby="profile-drawer-title"
    @cancel.prevent="requestClose" @click.self="requestClose" @keydown.tab="keepDialogFocus">
    <header class="profiles-band">
      <ProfileAvatar :avatar="record" :name="name" />
      <div class="profiles-band-text">
        <small>{{ group ? '群资料 / GROUP' : '用户资料 / USER' }}</small>
        <h2 id="profile-drawer-title">
          {{ name }}
          <span v-if="sameNames.length > 1" class="profiles-tag">同名 {{ sameNames.length }}</span>
          <span v-if="dissolved" class="profiles-tag">已解散</span>
        </h2>
        <span class="profiles-id">
          {{ numberLabel }} {{ number }}
          <template v-if="group">
            · 创建 {{ profileDate(group.created_at) }}<br />
            创建者 {{ group.creator.username }} · BB 号 {{ group.creator.account }}<br />
          </template>
          <template v-else>
            <br />注册 {{ profileDate(registeredAt, '未记录') }} ·
          </template>
          最后发言 {{ profileDate(record.last_spoke_at) }}
        </span>
      </div>
      <button ref="closeButton" type="button" class="profiles-key" autofocus
        :disabled="saving || picking" @click="requestClose">关闭</button>
    </header>

    <div ref="drawerBody" class="profiles-drawer-body">
      <div v-if="sameIndex >= 0 && sameNames.length > 1" class="profiles-same" role="group" aria-label="同名对象">
        <p>同名{{ group ? '群组' : '用户' }} {{ sameNames.length }} 个 · 当前第 {{ sameIndex + 1 }} 个<br />
          核对{{ numberLabel }}后再操作</p>
        <div>
          <button type="button" class="profiles-key" :disabled="saving || picking || !!receipt" @click="switchSame(-1)">← 上一个</button>
          <button type="button" class="profiles-key" :disabled="saving || picking || !!receipt" @click="switchSame(1)">下一个 →</button>
        </div>
      </div>
      <div v-if="indexError" class="profiles-same">
        <p>{{ indexError }}</p><button class="profiles-key" type="button" @click="emit('retryIndex')">重试</button>
      </div>
      <div v-if="saved" class="profiles-board profiles-saved" role="status">
        <strong>✓ 已保存 · 从客户端读回</strong>
        <span class="profiles-id">{{ name }} · {{ numberLabel }} {{ number }}</span>
      </div>

      <div v-if="group" class="profiles-segment" role="group" aria-label="群资料分区">
        <button type="button" :aria-pressed="panel === 'profile'" @click="panel = 'profile'">群资料</button>
        <button type="button" :aria-pressed="panel === 'members'" @click="showMembers">
          群成员<span v-if="membersLoaded && !memberCursor" class="profiles-tag">{{ members.length }}</span>
        </button>
      </div>

      <section v-show="panel === 'profile'" class="profiles-board profiles-edit" aria-labelledby="profile-section-title">
        <h3 id="profile-section-title">{{ group ? '群资料' : '资料编辑' }}</h3>
        <p v-if="dissolved">此群已解散。资料可按群号查阅。</p>
        <form v-else @submit.prevent="save">
          <fieldset :disabled="saving || !!receipt">
            <label for="profile-name">{{ group ? '群名' : '昵称' }}</label>
            <input id="profile-name" v-model="draftName" class="profiles-field" autocomplete="off"
              aria-describedby="profile-name-hint" @input="saved = false" />
            <p id="profile-name-hint" class="profiles-hint">
              {{ group ? '群名 1–80 个字符。' : '昵称 3–24 个字符。' }}
            </p>

            <strong class="profiles-edit-label">头像</strong>
            <div class="profiles-avatar-edit">
              <canvas v-if="avatarEdit.avatar" ref="canvas" width="56" height="56" class="profiles-avatar"
                role="img" aria-label="新头像预览"></canvas>
              <ProfileAvatar v-else :avatar="avatarEdit.reset_avatar ? undefined : record" :name="draftName || name" />
              <div>
                <input id="profile-avatar-file" ref="fileInput" class="visually-hidden" type="file"
                  accept="image/png,image/jpeg,image/webp" @change="chooseAvatar" />
                <label for="profile-avatar-file" class="profiles-key profiles-pick">选择图片</label>
                <button v-if="avatarEdit.avatar || avatarEdit.reset_avatar" type="button" class="profiles-key"
                  @click="resetAvatarDraft">恢复原头像</button>
                <button v-else type="button" class="profiles-key" @click="avatarEdit = { reset_avatar: true }">
                  使用默认头像
                </button>
              </div>
            </div>
            <p class="profiles-hint">PNG、JPEG 或 WebP，最大 5 MiB。</p>
          </fieldset>
          <p v-if="saveError" class="profiles-error" role="alert">{{ saveError }}</p>
          <div class="profiles-form-actions">
            <button type="submit" class="profiles-key is-primary" :disabled="saving || picking || (!dirty && !receipt)">
              {{ saving ? '正在保存…' : receipt ? '重试读回' : '保存资料' }}
            </button>
            <button type="button" class="profiles-key" :disabled="!dirty || saving || picking" @click="resetDraft()">
              撤销修改
            </button>
            <span v-if="dirty" class="profiles-tag is-warning">未保存</span>
          </div>
        </form>
      </section>

      <section v-if="panel === 'members'" class="profiles-board profiles-members" aria-labelledby="profile-members-title">
        <div class="profiles-members-head">
          <h3 id="profile-members-title">群成员</h3>
          <small v-if="membersLoaded">{{ memberCursor ? '已加载 ' : '' }}{{ members.length }} 人</small>
        </div>
        <ul v-if="members.length">
          <li v-for="member in members" :key="member.account">
            <ProfileAvatar :avatar="member" :name="member.username" />
            <span class="profiles-member-text">
              <span class="profiles-member-name">
                <strong>{{ member.username }}</strong>
                <span v-if="repeatedMemberNames.has(member.username)" class="profiles-tag is-warning">同名</span>
              </span>
              <span class="profiles-id">BB 号 {{ member.account }}</span>
            </span>
            <span v-if="member.role === 'owner'" class="profiles-tag is-primary">群主</span>
          </li>
        </ul>
        <p v-if="memberBusy" role="status">正在读取群成员…</p>
        <p v-else-if="memberError" class="profiles-error" role="alert">{{ memberError }}</p>
        <p v-else-if="!members.length">暂无群成员</p>
        <button v-if="memberError || memberCursor" type="button" class="profiles-key" :disabled="memberBusy" @click="loadMembers">
          {{ memberError ? '重试' : '加载更多成员' }}
        </button>
      </section>

      <section v-if="!dissolved" class="profiles-board profiles-danger">
        <div>
          <small>DANGER / 危险操作</small>
          <h3>{{ group ? '移除这个群' : '删除这个用户' }}</h3>
          <p>{{ group ? '解散会撤销群访问并永久清除群消息。' : '注销会删除私聊并可能改变群主归属。' }}</p>
        </div>
        <button type="button" class="profiles-key is-danger" :disabled="saving || picking || !!receipt" @click="askRemoval">
          查看影响并确认
        </button>
      </section>
    </div>
  </dialog>

  <dialog ref="confirmation" class="profiles-confirm" aria-labelledby="profile-confirm-title"
    @cancel.prevent="cancelConfirmation" @click.self="cancelConfirmation" @keydown.tab="keepDialogFocus">
    <header>
      <small>{{ mode === 'danger' ? '第二次确认 / DANGER' : '未保存 / UNSAVED' }}</small>
      <h2 id="profile-confirm-title">
        {{ mode === 'danger' ? `${actionLabel}${group ? '群' : '用户'}「${name}」？` : '放弃未保存的修改？' }}
      </h2>
      <p>{{ mode === 'danger' ? '请核对目标的号码和操作影响。' : `「${name}」的修改还没有保存。` }}</p>
    </header>
    <div v-if="mode === 'danger'" class="profiles-confirm-body">
      <div class="profiles-target">
        <ProfileAvatar :avatar="record" :name="name" />
        <div><strong>{{ name }}</strong><span class="profiles-id">{{ numberLabel }} {{ number }}</span></div>
        <span v-if="sameNames.length > 1" class="profiles-tag is-warning">同名 {{ sameNames.length }}</span>
      </div>
      <section class="profiles-impact" aria-label="操作影响">
        <small>操作影响 / IMPACT</small>
        <ul v-if="group">
          <li>解散后，成员失去群访问权限，待处理的入群申请失效。</li>
          <li>群消息永久清除，无引用媒体回收。管理后台保留标为「已解散」的资料行。</li>
        </ul>
        <ul v-else>
          <li>注销该账号并删除它与其他用户之间的私聊会话和内容。仍存在的群保留该账号的历史发言。</li>
          <li>该账号担任群主的群，由最早加入且仍在群的有效成员接任。群内成员会收到接任结果通知。</li>
          <li>如果群主是唯一剩余成员，该群会按现有流程解散，群消息永久清除，不发送转让通知。</li>
        </ul>
      </section>
      <p v-if="removeError" class="profiles-error" role="alert">{{ removeError }}</p>
    </div>
    <footer v-if="mode === 'danger'">
      <button type="button" class="profiles-key" autofocus :disabled="removing" @click="cancelConfirmation">取消</button>
      <button type="button" class="profiles-key is-danger" :disabled="removing" @click="remove">
        {{ removing ? '正在提交…' : `确认${actionLabel}` }}
      </button>
    </footer>
    <footer v-else>
      <button type="button" class="profiles-key" autofocus @click="cancelConfirmation">继续编辑</button>
      <button type="button" class="profiles-key is-danger" @click="discard">放弃修改</button>
    </footer>
  </dialog>
</template>
