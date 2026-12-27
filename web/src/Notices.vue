<script setup lang="ts">
import { computed } from 'vue'
import Icon from './Icon.vue'
import type { Notice } from './model'

const props = defineProps<{
  notices: Notice[]
  eventLabel: (event: string) => string
  dateLabel: (created: number) => string
}>()
const summary = computed(() => {
  const groups = new Map<string, { items: Notice[]; unread: number }>()
  let read = 0
  for (const item of props.notices) {
    if (item.event === 'chat') continue
    const type = item.event || 'system'
    let group = groups.get(type)
    if (!group) {
      group = {items: [], unread: 0}
      groups.set(type, group)
    }
    group.items.push(item)
    if (item.seen) read++
    else group.unread++
  }
  return {groups, read}
})
</script>

<template>
  <div class="page-heading">
    <div><h1>小小的提醒</h1><p>每一份回应，都值得被看见。</p></div>
    <button type="button" class="button primary" data-action="read-notices"><Icon name="check"/>全部已读</button>
  </div>
  <div v-if="summary.read" class="inline-actions" style="justify-content:flex-end;margin:-8px 0 16px">
    <button type="button" class="button small secondary" data-action="delete-read-notices">
      <Icon name="trash"/>删除已读提醒（{{ summary.read }}）
    </button>
  </div>
  <details v-for="[type,group] in summary.groups" :key="type" class="card notice-group" open>
    <summary class="section-heading" style="cursor:pointer;margin:0">
      <h2><Icon name="bell"/> {{ eventLabel(type) }}
        <span v-if="group.unread" class="status-pill pending">{{ group.unread }} 未读</span>
        <span v-else class="meta">{{ group.items.length }}</span>
      </h2>
    </summary>
    <div style="margin-top:8px">
      <div v-for="item in group.items" :key="item.id" class="notice" :class="{unread: !item.seen}">
        <span class="stat-icon"><Icon name="bell"/></span>
        <div><p>{{ item.title }}</p><small class="meta">{{ dateLabel(item.created) }}</small></div>
        <div class="inline-actions" style="margin-left:auto">
          <button v-if="!item.seen" type="button" class="link-btn" data-action="notice-read-one" :data-id="item.id">已读</button>
          <button v-if="item.record_id" type="button" class="link-btn" data-action="notice-detail" :data-id="item.record_id" :data-nid="item.id">查看 <Icon name="arrow"/></button>
        </div>
      </div>
    </div>
  </details>
  <div v-if="!summary.groups.size" class="card">
    <div class="empty"><div class="empty-icon">♡</div><h3>还没有新的提醒</h3><p>收到留言、互动和纪念日提醒时，会出现在这里。聊天消息请在私聊中查看。</p></div>
  </div>
</template>
