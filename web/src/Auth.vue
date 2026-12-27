<script setup lang="ts">
import { ref } from 'vue'
import type { AuthProps } from './model'
import Icon from './Icon.vue'
const props = defineProps<AuthProps>()
const pending = ref(false)
const error = ref('')
const copy = {
  setup: ['开启我们的小世界','先创建你的账号，再邀请另一半入住。','创建恋爱空间'],
  join: ['赴一场两个人的约定','你的另一半正在这个小世界里等你。','接受邀请，成为我们'],
  login: ['好久不见，亲爱的','登录，继续书写属于你们的故事。','回到我们的小世界']
}
async function send(event: Event) {
  if (pending.value) return
  pending.value = true
  error.value = ''
  try {
    await props.submit(Object.fromEntries(new FormData(event.currentTarget as HTMLFormElement)))
  } catch (e) {
    error.value = e instanceof Error ? e.message : '提交失败，请稍后重试'
  } finally {
    pending.value = false
  }
}
</script>
<template>
  <main class="auth-page">
    <section class="auth-card">
      <div class="auth-art">
        <div class="brand"><img src="/static/icon.svg" alt=""><div><strong>恋爱空间</strong><small>LOVE, EVERY DAY</small></div></div>
        <h1>把平凡的小日子，<br>收藏成我们的故事。</h1>
        <img class="garden" src="/static/garden.svg" alt="两只小兔子在温暖的小屋前相伴">
        <p>一屋 · 两人 · 三餐 · 四季<br>这里，装着我们所有的小美好。</p>
      </div>
      <form id="auth-form" class="auth-form" @submit.prevent="send">
        <h2>{{ copy[mode][0] }}</h2>
        <p>{{ copy[mode][1] }}</p>
        <label v-if="mode!=='login'">你的昵称<input name="name" required maxlength="30" placeholder="希望 TA 怎么称呼你"></label>
        <label>登录账号<input name="username" required minlength="3" maxlength="40" pattern="[a-zA-Z0-9_.@\-]+" autocomplete="username" placeholder="英文、数字，至少 3 位"></label>
        <label>密码<input name="password" type="password" required minlength="10" maxlength="128" :autocomplete="mode==='login'?'current-password':'new-password'" placeholder="至少 10 个字符"></label>
        <label v-if="mode==='setup' && needsToken">初始化口令<input name="token" type="password" required placeholder="部署时设置的 SETUP_TOKEN"></label>
        <div class="form-error" role="alert">{{ error }}</div>
        <button class="button primary" type="submit" :disabled="pending">{{ copy[mode][2] }} <Icon name="arrow"/></button>
        <div class="auth-foot"><Icon name="lock"/> 私密记录 · 只属于彼此</div>
      </form>
    </section>
  </main>
</template>
