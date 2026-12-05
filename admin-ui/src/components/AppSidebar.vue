<script setup lang="ts">
import { useRouter } from 'vue-router';
import { useAdminState } from '../stores/context';

const state = useAdminState();
const { session, busy } = state;
const router = useRouter();

async function signOut() {
  await state.logout();
  await router.push({ name: 'login' });
}
</script>

<template>
  <aside class="sidebar">
    <div class="brand">
      <span class="brand__mark" aria-hidden="true">BB</span>
      <span class="brand__text">
        <span class="brand__name">BB 管理</span>
        <span class="brand__meta">Local only</span>
      </span>
    </div>

    <nav class="nav" aria-label="主导航">
      <RouterLink class="nav__link" :to="{ name: 'home' }">
        <span class="nav__dot" aria-hidden="true"></span>
        Home
      </RouterLink>
      <RouterLink class="nav__link" :to="{ name: 'config' }">
        <span class="nav__dot" aria-hidden="true"></span>
        配置
      </RouterLink>
      <RouterLink class="nav__link" :to="{ name: 'profiles' }">
        <span class="nav__dot" aria-hidden="true"></span>
        用户与群组
      </RouterLink>
      <RouterLink class="nav__link" :to="{ name: 'chat-audit' }">
        <span class="nav__dot" aria-hidden="true"></span>
        聊天审计
      </RouterLink>
      <RouterLink class="nav__link" :to="{ name: 'federation' }">
        <span class="nav__dot" aria-hidden="true"></span>
        跨服互联
      </RouterLink>
    </nav>

    <div class="sidebar__footer">
      <div class="sidebar__identity">
        <span>本机管理员</span>
        <strong>{{ session?.username ?? 'admin' }}</strong>
      </div>
      <button type="button" class="btn btn--quiet" :disabled="busy === 'logout'" @click="signOut">
        {{ busy === 'logout' ? '正在退出…' : '退出登录' }}
      </button>
    </div>
  </aside>
</template>
