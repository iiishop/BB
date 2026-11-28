<script setup lang="ts">
import { onMounted, onUnmounted, ref } from 'vue';
import type { HomeMetrics } from '../api/types';
import { useAdminState } from '../stores/context';

const { session, loadHomeMetrics } = useAdminState();
const metrics = ref<HomeMetrics | null>(null);
const loading = ref(false);
const failed = ref(false);
const controller = new AbortController();

const bytes = new Intl.NumberFormat('zh-CN');
const rate = new Intl.NumberFormat('zh-CN', { maximumSignificantDigits: 5 });
const sampleTime = new Intl.DateTimeFormat('zh-CN', {
  dateStyle: 'short',
  timeStyle: 'medium',
  hourCycle: 'h23',
  timeZone: 'UTC',
});

async function refreshMetrics() {
  if (loading.value) return;
  loading.value = true;
  failed.value = false;
  try {
    const sample = await loadHomeMetrics(controller.signal);
    if (!controller.signal.aborted) metrics.value = sample;
  } catch {
    metrics.value = null;
    failed.value = true;
  } finally {
    loading.value = false;
  }
}

onMounted(refreshMetrics);
onUnmounted(() => controller.abort());
</script>

<template>
  <div class="page">
    <header class="page-header">
      <span class="eyebrow">BB 本机管理</span>
      <h1 class="page-title">欢迎，{{ session?.username ?? 'admin' }}</h1>
      <p class="page-lede">
        这是 BB 的本机管理后台。左侧可在 Home 与配置之间切换；公网域名、探测与 Tunnel 编排都在配置中完成。
      </p>
    </header>

    <section class="hero">
      <h2 class="hero__title">在本机，把 BB 安全地接到公网。</h2>
      <p class="hero__lede">
        公网只公开业务 API；管理页与管理接口始终只保留在本机监听。所有有副作用的操作都需要先探测、再确认这一份具体计划。
      </p>
      <RouterLink class="btn" :to="{ name: 'config' }">前往配置</RouterLink>
      <p class="hero__note">
        <span class="nav__dot" aria-hidden="true"></span>
        本机管理入口 · 不通过 Tunnel 暴露
      </p>
    </section>

    <section class="stack" aria-labelledby="host-load-heading">
      <header class="card__header">
        <h2 id="host-load-heading" class="card__title">网络与存储负载</h2>
        <button
          type="button"
          class="btn btn--secondary"
          :aria-disabled="loading"
          @click="refreshMetrics"
        >
          刷新负载
        </button>
      </header>

      <p role="status" :class="loading ? 'home-tile__text' : 'visually-hidden'">
        {{ loading ? '正在读取本机负载…' : metrics ? '本机负载已更新。' : '' }}
      </p>
      <p v-if="failed" class="banner banner--danger" role="alert">
        读取本机负载失败，请刷新重试。
      </p>

      <div class="home-grid">
        <section class="home-tile" aria-labelledby="host-network-heading">
          <h3 id="host-network-heading" class="home-tile__title">本机网络</h3>
          <p class="home-tile__text">本机可见网卡流量汇总，包含回环、虚拟接口和其他进程的流量。</p>
          <template v-if="metrics">
            <dl
              v-if="metrics.network.status === 'available' &&
                metrics.network.receive_bytes_per_second !== null &&
                metrics.network.send_bytes_per_second !== null &&
                metrics.network.window_seconds !== null"
              class="kv"
            >
              <dt>接收速率</dt>
              <dd>{{ rate.format(metrics.network.receive_bytes_per_second) }} B/s</dd>
              <dt>发送速率</dt>
              <dd>{{ rate.format(metrics.network.send_bytes_per_second) }} B/s</dd>
              <dt>采样间隔</dt>
              <dd>{{ rate.format(metrics.network.window_seconds) }} 秒</dd>
            </dl>
            <p v-else class="home-tile__text">
              {{
                metrics.network.status === 'warming_up'
                  ? '正在建立网络采样基线，请稍后刷新。'
                  : '网络采样不可用。'
              }}
            </p>
            <p class="home-tile__text">
              采样时间
              <time :datetime="metrics.network.sampled_at">
                {{ sampleTime.format(new Date(metrics.network.sampled_at)) }} UTC
              </time>
            </p>
          </template>
        </section>

        <section class="home-tile" aria-labelledby="data-volume-heading">
          <h3 id="data-volume-heading" class="home-tile__title">服务数据卷</h3>
          <p class="home-tile__text">业务数据库所在的整个数据卷。</p>
          <template v-if="metrics">
            <dl
              v-if="metrics.storage.status === 'available' &&
                metrics.storage.used_bytes !== null &&
                metrics.storage.available_bytes !== null"
              class="kv"
            >
              <dt>已用空间</dt>
              <dd>{{ bytes.format(metrics.storage.used_bytes) }} B</dd>
              <dt>可用空间</dt>
              <dd>{{ bytes.format(metrics.storage.available_bytes) }} B</dd>
            </dl>
            <p v-else class="home-tile__text">存储采样不可用。</p>
            <p class="home-tile__text">
              采样时间
              <time :datetime="metrics.storage.sampled_at">
                {{ sampleTime.format(new Date(metrics.storage.sampled_at)) }} UTC
              </time>
            </p>
          </template>
        </section>
      </div>
    </section>
  </div>
</template>
