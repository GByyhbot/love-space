<script setup lang="ts">
import { computed } from 'vue'
import Dock from './Dock.vue'
import TopBar from './TopBar.vue'
import { describe } from './routes'
import type { ShellState } from './model'

const props = defineProps<{state: ShellState}>()
const view = computed(() => describe(props.state))
</script>

<template>
  <div class="shell-edge-top" aria-hidden="true"></div>
  <div class="shell-edge-bottom" aria-hidden="true"></div>
  <div class="composer-scrim" id="composer-scrim" data-action="quick-drawer-close" aria-hidden="true" :class="{open:state.drawer}"></div>
  <div class="shell" :class="{'chat-full':state.page==='messages','figure-full':state.page==='figure','cal-full':state.page==='together' && state.tab==='calendar'}">
    <Dock :user="state.user" :active="view.active" :drawer="state.drawer" :set-drawer="state.setDrawer"/>
    <main class="main">
      <TopBar :state="state" :back="view.back" :title="view.title"/>
      <div v-if="!state.online" class="offline-banner">网络暂时断开，正在等待重连。未发送的文字会为你保留。</div>
      <!-- 独立挂载点，更新导航时不重建页面、输入框或播放器。 -->
      <div id="page"></div>
      <p class="footer-note">♡ 有你在，平凡的日子也闪闪发光。</p>
    </main>
  </div>
</template>
