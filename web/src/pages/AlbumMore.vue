<script setup lang="ts">
import { onMounted, onUnmounted, ref } from 'vue'
const props = defineProps<{ load: (reset: boolean) => Promise<void> }>()
const trigger = ref<HTMLElement>()
const busy = ref(false)
let observer: IntersectionObserver | undefined
async function more() {
  if (busy.value) return
  busy.value = true
  observer?.disconnect()
  try {
    await props.load(false)
  } finally {
    busy.value = false
  }
}
onMounted(() => {
  if (!trigger.value || !window.IntersectionObserver) return
  observer = new IntersectionObserver(
    ([item]) => {
      if (item.isIntersecting) void more()
    },
    { rootMargin: '320px 0px' },
  )
  observer.observe(trigger.value)
})
onUnmounted(() => observer?.disconnect())
</script>

<template>
  <button ref="trigger" type="button" class="album-more" data-album-more :disabled="busy" @click="more">
    {{ busy ? '正在加载照片…' : '加载更多照片' }}
  </button>
</template>
