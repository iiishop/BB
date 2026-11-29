import { AdminApiError, createAdminApi } from '../api/client';
import type { AdminAvatar, AdminGroup, AdminUser } from '../api/types';
import { useAdminState } from '../stores/context';

export type Profile = AdminUser | AdminGroup;
export type ProfileKind = 'users' | 'groups';

export function profileNumber(record: Profile) {
  return 'account' in record ? record.account : record.group_number;
}

export function profileName(record: Profile) {
  return 'account' in record ? record.username : record.name;
}

export function avatarSource(avatar: AdminAvatar) {
  return `${avatar.avatar_url}?v=${encodeURIComponent(avatar.avatar_version)}`;
}

const dateFormat = new Intl.DateTimeFormat('sv-SE', {
  year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit',
});

export function profileDate(value: string | null, empty = '从未发言') {
  return value ? dateFormat.format(new Date(value)) : empty;
}

export function useProfilesApi() {
  const state = useAdminState();
  const session = state.session.value;
  const api = createAdminApi(() => state.session.value?.csrf_token ?? null);

  function errorMessage(cause: unknown, fallback: string) {
    if (!(cause instanceof AdminApiError)) return fallback;
    if (cause.isUnauthenticated) state.expireSession(session);
    return cause.message;
  }

  return { api, errorMessage };
}
