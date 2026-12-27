<script setup lang="ts">
import { inject } from 'vue'
defineProps<{name: string}>()
const paths = inject<Record<string,string>>('paths')!
</script>

<template>
  <svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path :d="paths[name] || paths.heart" /></svg>
</template>
