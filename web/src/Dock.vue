<script setup lang="ts">
import type { User } from './model'
import { actions } from './model'
import { tabs } from './routes'
import Avatar from './Avatar.vue'
import Icon from './Icon.vue'

const props = defineProps<{ user: User; active: string; drawer: boolean; setDrawer: (open: boolean) => void }>()
let start: number | undefined
function begin(e: TouchEvent) {
  start = e.touches.length === 1 && matchMedia('(max-width:640px)').matches
    ? e.touches[0].clientY : undefined
}
function end(e: TouchEvent) {
  if (start === undefined) return
  const distance = e.changedTouches[0].clientY - start
  start = undefined
  if (Math.abs(distance) >= 44) props.setDrawer(distance < 0)
}
</script>

<template>
  <aside class="sidebar" :class="{'drawer-open':drawer}" @touchstart.passive="begin"
    @touchend.passive="end" @touchcancel="start = undefined">
    <div class="brand"><img src="/static/icon.svg" alt=""><div><strong>恋爱空间</strong><small>LOVE, EVERY DAY</small></div></div>
    <div class="composer-drawer" id="composer-drawer" aria-label="记录此刻" :inert="!drawer">
      <div class="composer-grid">
        <button v-for="[id,label,tone,icon] in actions" :key="id" type="button" class="composer-tile" data-action="quick-pick" :data-id="id">
          <span class="composer-tile-badge" :class="'tone-'+tone"><Icon :name="icon"/></span><span>{{ label }}</span>
        </button>
      </div>
    </div>
    <button type="button" class="dock-handle-row" data-action="quick-drawer-toggle" aria-label="展开或收起记录此刻"
      aria-controls="composer-drawer" :aria-expanded="drawer"><span class="dock-handle-bar"></span></button>
    <nav class="nav" aria-label="主要导航">
      <span class="nav-pill" aria-hidden="true"><i></i></span>
      <button v-for="[id,icon,label] in tabs" :key="id" type="button" :data-nav="id"
        :class="{active:active===id}" :aria-current="active===id ? 'page' : undefined">
        <Icon :name="icon"/><span>{{ label }}</span>
      </button>
      <button type="button" class="nav-compose-desktop" data-action="quick-drawer" aria-label="记录此刻"><Icon name="plus"/><span>记录此刻</span></button>
    </nav>
    <div class="sidebar-bottom">
      <div class="little-note"><span>❀</span><br>把喜欢，写进每一天。<br>little things, lasting love</div>
      <button type="button" class="profile-btn" data-nav="profile">
        <Avatar :user="user"/><div><strong>{{ user.name }}</strong><small>账号资料 <Icon name="arrow"/></small></div>
      </button>
    </div>
  </aside>
</template>
