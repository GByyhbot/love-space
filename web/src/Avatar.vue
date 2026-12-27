<script setup lang="ts">
import type { User } from './model'
defineProps<{user: User}>()
</script>

<template>
  <span class="avatar">
    <img v-if="user.avatar" :src="'/media/' + user.avatar + '?preview=true'" :alt="user.name + '的头像'">
    <template v-else>{{ user.name.slice(0,1) }}</template>
  </span>
</template>
