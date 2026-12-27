<script setup lang="ts">
import { ref } from 'vue'

defineProps<{ src: string }>()
const player = ref<HTMLVideoElement>()
const failed = ref(false)

function retry() {
  failed.value = false
  player.value?.load()
}
</script>

<template>
  <video
    id="watch-video"
    ref="player"
    :src="src"
    controls
    playsinline
    preload="metadata"
    @error="failed = true"
    @loadedmetadata="failed = false"
  />
  <div v-if="failed" class="watch-empty watch-error" role="alert">
    <p>视频暂时无法播放，请重试或更换片源。</p>
    <div class="inline-actions">
      <button type="button" class="button primary small" @click="retry">重试</button>
      <button type="button" class="button soft small" data-action="watch-nav" data-id="browse">换片源</button>
    </div>
  </div>
</template>
