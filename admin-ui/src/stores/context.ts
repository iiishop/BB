import type { InjectionKey } from 'vue';
import { inject } from 'vue';
import type { AdminState } from './admin-state';
import type { FederationState } from './federation-state';

export const ADMIN_STATE: InjectionKey<AdminState> = Symbol('bb-admin-state');
export const FEDERATION_STATE: InjectionKey<FederationState> = Symbol('bb-federation-state');

export function useAdminState(): AdminState {
  const state = inject(ADMIN_STATE);
  if (!state) throw new Error('admin state is not provided');
  return state;
}

export function useFederationState(): FederationState {
  const state = inject(FEDERATION_STATE);
  if (!state) throw new Error('federation state is not provided');
  return state;
}
