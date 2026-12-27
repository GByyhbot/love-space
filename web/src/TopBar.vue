<script setup lang="ts">
import { ref, onMounted, onUnmounted } from 'vue'
import type { ShellState } from './model'
import Avatar from './Avatar.vue'
import Icon from './Icon.vue'

defineProps<{ state: ShellState; back: boolean; title: string }>()
const scrolled = ref(window.scrollY > 28)
function sync() { scrolled.value = window.scrollY > 28 }
onMounted(() => window.addEventListener('scroll', sync, {passive:true}))
onUnmounted(() => window.removeEventListener('scroll', sync))
</script>

<template>
  <header class="topbar" :class="{'has-back':back}">
    <div class="topbar-left">
      <button v-if="back" type="button" class="nav-back topbar-back" data-action="tools-back" aria-label="返回"><Icon name="back"/></button>
      <span class="topbar-title-pill" aria-live="polite" :class="{visible:scrolled}">{{ title }}</span>
      <span class="desktop-date">{{ state.date }} · 今天也要好好相爱</span>
    </div>
    <div class="topbar-right">
      <span class="pill"><Icon name="lock"/> 双人私密空间</span>
      <div class="topbar-right-capsule">
        <button type="button" class="icon-btn" id="dark-toggle" data-action="toggle-dark" aria-label="切换深浅色"><Icon :name="state.dark ? 'sun' : 'moon'"/></button>
        <button type="button" class="icon-btn" data-action="open-search" aria-label="搜索"><Icon name="search"/></button>
        <button type="button" class="icon-btn" data-nav="notices" aria-label="通知">
          <Icon name="bell"/><span v-if="state.unread" class="badge">{{ state.unread > 99 ? '99+' : state.unread }}</span>
        </button>
        <button type="button" class="icon-btn" data-nav="messages" aria-label="私聊">
          <Icon name="chat"/><span v-if="state.chatUnread && state.page !== 'messages'" class="badge">{{ state.chatUnread > 99 ? '99+' : state.chatUnread }}</span>
        </button>
        <button type="button" class="icon-btn" data-nav="settings" aria-label="设置"><Icon name="gear"/></button>
        <details class="more-menu account-menu">
          <summary class="mobile-profile" aria-label="打开账号菜单" title="账号菜单"><Avatar :user="state.user"/></summary>
          <div class="menu-pop account-popover">
            <div class="account-menu-heading"><strong>{{ state.user.name }}</strong><small>我的账号</small></div>
            <button type="button" data-nav="profile"><Icon name="edit"/> 账号资料</button>
            <button type="button" data-nav="personal"><Icon name="lock"/> 个人小角落</button>
            <button type="button" data-nav="settings"><Icon name="gear"/> 设置</button>
            <button type="button" data-action="logout" class="danger account-logout"><Icon name="arrow"/> 退出登录</button>
          </div>
        </details>
      </div>
    </div>
  </header>
</template>
