<script setup lang="ts">
import Icon from '../Icon.vue'
defineProps<{ tab: string; compose: boolean }>()
const tabs = [
  ['today', 'location', '今日'],
  ['track', 'calendar', '轨迹'],
  ['phone', 'phone', '手机'],
  ['settings', 'gear', '设置'],
] as const
</script>

<template>
  <nav class="peer-bottom-dock" aria-label="报备中心导航">
    <template v-for="([id, icon, label], i) in tabs" :key="id">
      <button
        v-if="compose && i === 2"
        type="button"
        class="peer-compose"
        data-action="peer-poke-open"
        aria-label="互动与报备"
      >
        <Icon name="plus" />
      </button>
      <button
        type="button"
        :class="{ active: id === tab }"
        :aria-current="id === tab ? 'page' : undefined"
        data-action="peer-tab"
        :data-id="id"
      >
        <Icon :name="icon" /><span>{{ label }}</span>
      </button>
    </template>
  </nav>
</template>
