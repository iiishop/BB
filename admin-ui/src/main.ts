import { createApp, watch } from 'vue';
import App from './App.vue';
import './style.css';
import { createAdminApi } from './api/client';
import { createAdminState } from './stores/admin-state';
import { createFederationState } from './stores/federation-state';
import { ADMIN_STATE, FEDERATION_STATE } from './stores/context';
import { createAdminRouter } from './router';

// The session, CSRF token and task state live in memory only. A refresh asks
// GET /admin/api/session; nothing is persisted to localStorage/sessionStorage.
const state = createAdminState();
const router = createAdminRouter(state);
const federationApi = createAdminApi(() => state.session.value?.csrf_token ?? null);
const federationState = createFederationState(federationApi, {
  onUnauthorized: () => {
    state.reset();
    void router.push({ name: 'login', query: { expired: '1' } });
  },
});

watch(state.authenticated, (ok) => {
  if (!ok) {
    federationState.reset();
  }
});

createApp(App)
  .provide(ADMIN_STATE, state)
  .provide(FEDERATION_STATE, federationState)
  .use(router)
  .mount('#app');
