<script setup lang="ts">
import { ref, watch } from 'vue';
import type { AdminAvatar } from '../api/types';
import { avatarSource } from '../lib/admin-profiles';

const props = defineProps<{ avatar?: AdminAvatar; name: string }>();
const failed = ref(false);
watch(() => props.avatar?.avatar_version, () => { failed.value = false; });
</script>

<template>
  <span class="profiles-avatar" aria-hidden="true">
    <img v-if="avatar && !failed" :key="avatarSource(avatar)" :src="avatarSource(avatar)"
      alt="" @error="failed = true" />
    <span v-else>{{ Array.from(name.trim())[0] ?? '?' }}</span>
  </span>
</template>
