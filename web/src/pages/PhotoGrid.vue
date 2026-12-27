<script setup lang="ts">
interface Photo {
  id: string
  name: string
  caption?: string
  date?: string
}
defineProps<{ items: Photo[]; compact: boolean }>()
</script>

<template>
  <div class="photo-grid" :class="{ 'cols-4': compact }">
    <button
      v-for="item in items"
      :key="item.id"
      type="button"
      class="photo-item"
      data-action="photo"
      :data-id="item.id"
    >
      <img
        class="blur-up"
        loading="lazy"
        decoding="async"
        :data-src="'/media/' + encodeURIComponent(item.id) + '?preview=true'"
        :alt="item.caption || item.name"
      />
      <span>{{ item.date || '属于我们的瞬间' }}</span>
    </button>
  </div>
</template>
