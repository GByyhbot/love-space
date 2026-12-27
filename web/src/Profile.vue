<script setup lang="ts">
import Avatar from './Avatar.vue'
import type { User } from './model'
defineProps<{user: User; paired: boolean}>()
</script>

<template>
  <div class="page-heading"><div><h1>账号资料</h1><p>管理头像、昵称、密码与登录状态。</p></div></div>
  <section class="card">
    <div class="card-header">
      <Avatar :user="user"/>
      <div><strong>{{ user.name }}</strong><small>@{{ user.username }} · {{ user.admin ? '空间管理员' : '空间成员' }}</small></div>
    </div>
    <div class="inline-actions">
      <button type="button" class="button primary small" data-action="profile">编辑头像、昵称与密码</button>
      <button v-if="!paired" type="button" class="button soft small" data-action="invite">邀请另一半入住</button>
      <button type="button" class="button danger small" data-action="logout">退出登录</button>
    </div>
  </section>
</template>
