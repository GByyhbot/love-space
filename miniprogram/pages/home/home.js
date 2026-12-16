'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const fmt = require('../../utils/format');
const { app } = require('../../app');

Page({
  data: {
    daysTogether: 0,
    since: '',
    users: [],
    personAvatars: {},
    coverUrl: '',
    nextAnniv: null,
    todayMoods: [],
    recentPosts: [],
    version: ''
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    try {
      // 首页每次都刷新一遍，保证从聊天/时光回来时长假天数、心情、动态都是新的
      await auth.refreshAll();
      await this.render();
    } catch (e) {
      wx.showToast({ title: e.message || '加载失败', icon: 'none' });
    }
  },

  async onPullDownRefresh() {
    try {
      await auth.refreshAll();
      await this.render();
    } catch (e) {
      wx.showToast({ title: e.message || '刷新失败', icon: 'none' });
    } finally {
      wx.stopPullDownRefresh();
    }
  },

  async render() {
    const me = app.globalData.me || {};
    const space = me.space || {};
    const users = me.users || [];
    const records = app.globalData.records || [];
    const myId = (me.user && me.user.id) || '';
    const today = fmt.today();

    // 头像预取
    const personAvatars = {};
    await Promise.all(users.map(async u => {
      if (u.avatar) {
        try { personAvatars[u.id] = await media.localPath(media.previewPath(u.avatar)); } catch (e) { /* 忽略 */ }
      }
    }));

    // 封面
    let coverUrl = '';
    if (space.cover) {
      try { coverUrl = await media.localPath(media.previewPath(space.cover, 'cover')); } catch (e) { /* 忽略 */ }
    }

    // 今日心情
    const todayMoods = records
      .filter(r => r.kind === 'mood' && r.body && r.body.date === today)
      .map(r => ({
        id: r.id,
        emoji: r.body.emoji || '☀',
        name: app.person(r.author).name
      }))
      .slice(0, 4);

    // 下个纪念日：取最近的 anniversary
    let nextAnniv = null;
    records.filter(r => r.kind === 'anniversary' && r.body && r.body.date).forEach(r => {
      const n = fmt.nextAnniversary(r.body.date);
      if (!n) return;
      if (!nextAnniv || n.days < nextAnniv.days) {
        nextAnniv = Object.assign({ id: r.id, name: r.body.title || '' }, n);
      }
    });

    // 最新时光：非 album_only 的 post
    const posts = records
      .filter(r => r.kind === 'post' && !(r.body && r.body.album_only) && !r.deleted)
      .sort((a, b) => (b.created || 0) - (a.created || 0))
      .slice(0, 3);

    const recentPosts = [];
    for (const p of posts) {
      const images = [];
      const mediaList = (p.media || []).slice(0, 9);
      for (const m of mediaList) {
        if (m.mime && m.mime.indexOf('image/') === 0) {
          try { images.push(await media.localPath(media.previewPath(m.id))); } catch (e) { /* 忽略 */ }
        }
      }
      recentPosts.push({
        id: p.id,
        authorName: app.person(p.author).name,
        avatar: personAvatars[p.author] || '',
        timeText: fmt.relTime(p.created),
        content: fmt.truncate((p.body && (p.body.title ? p.body.title + ' · ' : '') + (p.body.content || '')) || '', 80),
        images
      });
    }

    this.setData({
      daysTogether: fmt.daysTogether(space.since),
      since: space.since || '',
      users,
      personAvatars,
      coverUrl,
      nextAnniv,
      todayMoods,
      recentPosts,
      version: (app.globalData.me && app.globalData.version) || ''
    });
  },

  goMood() {
    wx.switchTab({ url: '/pages/together/together' });
  },

  goTimeline() {
    wx.switchTab({ url: '/pages/timeline/timeline' });
  },

  openPost() {
    // 时光是 tab 页，不能带参 navigateTo；这里直接切到时光页（列表按时间倒序，最新在最上面）
    wx.switchTab({ url: '/pages/timeline/timeline' });
  }
});
