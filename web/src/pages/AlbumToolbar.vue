<script setup lang="ts">
defineProps<{
  view: string
  cols: number
  unlocked: boolean
  albums: { id: string; body: { title: string; lock_mode?: string } }[]
  selected: string
  total: number
}>()
const tabs = [
  ['album', '相册'],
  ['date', '时间'],
  ['map', '地图'],
]
</script>

<template>
  <div class="album-viewbar">
    <div class="tabs album-views" role="group" aria-label="浏览方式">
      <button
        v-for="[id, label] in tabs"
        :key="id"
        :data-action="id === 'map' ? 'album-map' : 'album-view'"
        :data-view="id"
        :class="{ active: view === id }"
        :aria-pressed="view === id"
      >
        {{ label }}
      </button>
    </div>
    <button v-if="view !== 'map'" class="chip-btn" data-action="album-density">
      {{ cols === 4 ? 4 : 3 }} 列
    </button>
    <button class="chip-btn" data-action="album-dup-check">查重</button>
    <button v-if="view === 'date'" class="chip-btn" data-action="album-month-jump">选择月份</button>
    <button v-if="unlocked" class="chip-btn" data-action="album-lock-clear">立即上锁</button>
  </div>
  <div v-if="view === 'album'" class="tabs" role="group" aria-label="选择相册">
    <button data-action="album-filter" data-id="" :class="{ active: !selected }">
      全部照片 · {{ total }}
    </button>
    <button
      v-for="a in albums"
      :key="a.id"
      data-action="album-filter"
      :data-id="a.id"
      :class="{ active: a.id === selected }"
    >
      {{ a.body.lock_mode === 'personal' ? '🔒 ' : a.body.lock_mode === 'shared' ? '🔐 ' : ''
      }}{{ a.body.title }}
    </button>
    <button data-action="new-album">＋ 新建相册</button>
  </div>
</template>
