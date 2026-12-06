<script setup lang="ts">
import { computed } from 'vue';
import { useRoute } from 'vue-router';
import AppSidebar from './components/AppSidebar.vue';
import { useAdminState } from './stores/context';

const { authenticated, restoring, session } = useAdminState();
const route = useRoute();

// Forced password change is a closed gate: no sidebar or other navigation.
const authRoute = computed(() => route.name === 'login' || route.name === 'change-password');
const bare = computed(() => !authenticated.value || authRoute.value);
const section = computed(() => {
  if (route.name === 'home') return { area: '管理概览 / Overview', label: 'Home' };
  if (route.name === 'config') return { area: '管理设置 / Settings', label: '配置' };
  return null;
});
</script>

<template>
  <div v-if="restoring" class="auth-frame" role="status" aria-live="polite">
    <div class="auth-card">
      <div class="auth-card__brand">
        <span class="brand__mark" aria-hidden="true">BB</span>
        <span class="brand__name">管理入口</span>
      </div>
      <p class="auth-lede">正在恢复本机管理会话…</p>
    </div>
  </div>
  <div v-else-if="bare" class="auth-frame">
    <RouterView v-if="authRoute" />
  </div>
  <div v-else class="shell" :class="{
    'shell--federation': route.name === 'federation',
    'shell--profiles': route.name === 'profiles' || route.name === 'chat-audit',
  }">
    <AppSidebar />
    <main class="main">
      <header v-if="section" class="workspace-top">
        <div class="workspace-top__section">
          <span class="eyebrow">{{ section.area }}</span>
          <strong>{{ section.label }}</strong>
        </div>
        <div class="workspace-top__identity">
          <span class="chip">仅本机</span>
          <strong>{{ session?.username }}</strong>
        </div>
      </header>
      <RouterView />
    </main>
  </div>
</template>
