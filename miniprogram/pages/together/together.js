'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const fmt = require('../../utils/format');
const { app, MOOD_EMOJIS } = require('../../app');

Page({
  data: {
    tab: 'anniversary',
    moodEmojis: MOOD_EMOJIS,
    anniversaries: [],
    wishes: [],
    moods: [],
    habits: [],
    questions: [],
    // 心情表单
    selectedEmoji: '',
    moodNote: '',
    // 新建表单
    creating: false,
    createTitle: '添加纪念日',
    form: { title: '', date: '', annual: true, content: '', target: '' },
    saving: false,
    avatars: {}
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    try { await auth.refreshAll(); } catch (e) { /* 用缓存兜底 */ }
    // 注意：render 里有 wx:for 循环变量 item，这里直接用 this.setData 即可，不会与函数作用域冲突
    await this.render();
  },

  async onPullDownRefresh() {
    try { await auth.refreshAll(); await this.render(); } finally { wx.stopPullDownRefresh(); }
  },

  switchTab(e) {
    this.setData({ tab: e.currentTarget.dataset.tab });
  },

  async render() {
    const records = app.globalData.records || [];
    const myId = app.myId();
    const today = fmt.today();
    const users = (app.globalData.me && app.globalData.me.users) || [];
    const avatars = Object.assign({}, this.data.avatars || {});
    await Promise.all(users.map(async u => {
      if (u.avatar && !avatars[u.id]) {
        try { avatars[u.id] = await media.localPath(media.previewPath(u.avatar)); } catch (e) { /* 忽略 */ }
      }
    }));

    const anniversaries = records
      .filter(r => r.kind === 'anniversary' && r.body && r.body.date)
      .map(r => {
        const body = r.body;
        const next = fmt.nextAnniversary(body.date);
        let annualText = '每年公历日期';
        if (body.annual === false) annualText = '一次性纪念日';
        else if (body.annual === 'lunar') annualText = '每年农历日期';
        return {
          id: r.id,
          title: body.title || '纪念日',
          date: body.date,
          annualText,
          next: next || { days: 0, date: body.date }
        };
      })
      .sort((a, b) => a.next.days - b.next.days);

    const wishes = records
      .filter(r => r.kind === 'wish' && !r.deleted)
      .sort((a, b) => (b.created || 0) - (a.created || 0))
      .map(r => ({
        id: r.id,
        title: (r.body && r.body.title) || '愿望',
        content: (r.body && r.body.content) || '',
        target: (r.body && r.body.target) || '',
        done: !!(r.body && r.body.done)
      }));

    const moods = records
      .filter(r => r.kind === 'mood' && r.body)
      .sort((a, b) => (b.created || 0) - (a.created || 0))
      .slice(0, 20)
      .map(r => ({
        id: r.id,
        emoji: r.body.emoji || '☀',
        note: r.body.content || '',
        date: r.body.date || fmt.toDateStr(r.created),
        authorName: app.person(r.author).name,
        avatar: avatars[r.author] || ''
      }));

    const habits = records
      .filter(r => r.kind === 'habit' && !r.deleted)
      .map(r => {
        const checks = r.checks || [];
        const todayChecks = checks.filter(c => c.day === today);
        return {
          id: r.id,
          title: (r.body && r.body.title) || '打卡目标',
          checkCount: checks.length,
          todayCount: todayChecks.length,
          mineToday: todayChecks.some(c => c.author === myId)
        };
      });

    const questions = records
      .filter(r => r.kind === 'question' && !r.deleted)
      .sort((a, b) => (b.created || 0) - (a.created || 0))
      .map(r => {
        const answers = (r.answers || []).map(a => ({
          author: a.author,
          authorName: app.person(a.author).name,
          content: a.content
        }));
        const mineAnswered = answers.some(a => a.author === myId);
        return {
          id: r.id,
          title: (r.body && r.body.title) || '问题',
          answers,
          answered: (r.answer_count || answers.length) >= 2,
          mineAnswered,
          draft: (this._answerDrafts && this._answerDrafts[r.id]) || ''
        };
      });

    this.setData({ anniversaries, wishes, moods, habits, questions, avatars });
  },

  // ---------- 心情 ----------
  pickMood(e) { this.setData({ selectedEmoji: e.currentTarget.dataset.emoji }); },
  onMoodInput(e) { this.setData({ moodNote: e.detail.value }); },

  async saveMood() {
    const emoji = this.data.selectedEmoji;
    if (!emoji || this.data.saving) return;
    this.setData({ saving: true });
    try {
      const clientId = 'mpm' + Date.now() + Math.random().toString(36).slice(2, 8);
      const body = { emoji, content: (this.data.moodNote || '').trim(), date: fmt.today() };
      const created = await api.post('/api/records', { kind: 'mood', body, client_id: clientId });
      app.globalData.records.push(created);
      this.setData({ selectedEmoji: '', moodNote: '', saving: false });
      await this.render();
      wx.showToast({ title: '今天的心情已记录', icon: 'none' });
    } catch (e) {
      this.setData({ saving: false });
      wx.showToast({ title: e.message || '保存失败', icon: 'none' });
    }
  },

  // ---------- 愿望 ----------
  async toggleWishDone(e) {
    const id = e.currentTarget.dataset.id;
    const rec = (app.globalData.records || []).find(r => r.id === id);
    if (!rec) return;
    try {
      const nextBody = Object.assign({}, rec.body, { done: !rec.body.done });
      const updated = await api.put('/api/records/' + encodeURIComponent(id), { kind: 'wish', body: nextBody });
      Object.assign(rec, updated);
      await this.render();
    } catch (err) {
      wx.showToast({ title: err.message || '操作失败', icon: 'none' });
    }
  },

  // ---------- 打卡 ----------
  async checkHabit(e) {
    const id = e.currentTarget.dataset.id;
    try {
      await api.post('/api/records/' + encodeURIComponent(id) + '/check');
      // 重新拉取保证 checks 列表准确
      const fresh = await api.get('/api/records', { kind: 'habit' });
      if (Array.isArray(fresh)) {
        const map = new Map((app.globalData.records || []).map(r => [r.id, r]));
        fresh.forEach(r => map.set(r.id, r));
        app.globalData.records = Array.from(map.values());
      }
      await this.render();
    } catch (err) {
      wx.showToast({ title: err.message || '打卡失败', icon: 'none' });
    }
  },

  // ---------- 问答 ----------
  onAnswerInput(e) {
    const id = e.currentTarget.dataset.id;
    this._answerDrafts = this._answerDrafts || {};
    this._answerDrafts[id] = e.detail.value;
    const questions = this.data.questions.map(q => q.id === id ? Object.assign({}, q, { draft: e.detail.value }) : q);
    this.setData({ questions });
  },

  async answerQuestion(e) {
    const id = e.currentTarget.dataset.id;
    const q = this.data.questions.find(x => x.id === id);
    const content = (q && q.draft || '').trim();
    if (!content) return;
    try {
      await api.post('/api/records/' + encodeURIComponent(id) + '/answer', { content });
      if (this._answerDrafts) delete this._answerDrafts[id];
      await auth.refreshAll();
      await this.render();
    } catch (err) {
      wx.showToast({ title: err.message || '回答失败', icon: 'none' });
    }
  },

  // ---------- 新建 ----------
  openCreate() {
    const tab = this.data.tab;
    const titles = { anniversary: '添加纪念日', wish: '许一个愿望', habit: '新的打卡', question: '新的问题' };
    if (!titles[tab]) {
      wx.showToast({ title: '心情直接在页面上记就好', icon: 'none' });
      return;
    }
    this.setData({
      creating: true,
      createTitle: titles[tab],
      form: { title: '', date: fmt.today(), annual: true, content: '', target: '' }
    });
  },

  closeCreate() { this.setData({ creating: false }); },
  noop() {},

  onFormTitle(e) {
    // wx:for 外层用 item 作循环变量，这里只用 e.detail.value，不受影响
    this.setData({ 'form.title': e.detail.value });
  },
  onFormDate(e) { this.setData({ 'form.date': e.detail.value }); },
  onFormAnnual(e) { this.setData({ 'form.annual': e.detail.value }); },
  onFormContent(e) { this.setData({ 'form.content': e.detail.value }); },
  onFormTarget(e) { this.setData({ 'form.target': e.detail.value }); },

  async submitCreate() {
    if (this.data.saving) return;
    const tab = this.data.tab;
    const form = this.data.form;
    const title = (form.title || '').trim();
    if (!title) {
      wx.showToast({ title: '请填写名称', icon: 'none' });
      return;
    }
    let body;
    if (tab === 'anniversary') {
      body = { title, date: form.date || fmt.today(), annual: form.annual ? true : false };
    } else if (tab === 'wish') {
      body = { title, content: (form.content || '').trim() || title };
      if ((form.target || '').trim()) body.target = form.target.trim();
    } else if (tab === 'habit') {
      body = { title, content: (form.content || '').trim() };
    } else {
      body = { title, content: (form.content || '').trim() };
    }
    this.setData({ saving: true });
    try {
      const clientId = 'mp' + tab + Date.now() + Math.random().toString(36).slice(2, 8);
      const created = await api.post('/api/records', { kind: tab, body, client_id: clientId });
      app.globalData.records.push(created);
      this.setData({ saving: false, creating: false });
      await this.render();
      wx.showToast({ title: '已添加', icon: 'none' });
    } catch (e) {
      this.setData({ saving: false });
      wx.showToast({ title: e.message || '保存失败', icon: 'none' });
    }
  }
});
