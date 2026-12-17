'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const fmt = require('../../utils/format');
const { app } = require('../../app');

Page({
  data: {
    myName: '',
    myUsername: '',
    myAvatar: '',
    photoCount: 0,
    notices: [],
    canInvite: false,
    version: '',
    baseUrl: ''
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    try {
      if (!app.globalData.me) await auth.refreshAll();
      else await auth.refreshMe();
    } catch (e) { /* 用缓存 */ }
    await this.render();
  },

  async render() {
    const me = app.globalData.me || {};
    const user = me.user || {};
    let myAvatar = '';
    if (user.avatar) {
      try { myAvatar = await media.localPath(media.previewPath(user.avatar)); } catch (e) { /* 忽略 */ }
    }
    const notices = (app.globalData.notices || []).slice(0, 8).map(n => ({
      id: n.id,
      title: n.title || '',
      seen: !!n.seen,
      timeText: fmt.relTime(n.created)
    }));
    const users = me.users || [];
    this.setData({
      myName: user.name || '我',
      myUsername: user.username || '',
      myAvatar,
      photoCount: (app.globalData.photos || []).length,
      notices,
      canInvite: users.length < 2,
      version: app.globalData.version || '',
      baseUrl: api.getBase()
    });
  },

  goProfile() { wx.navigateTo({ url: '/pages/profile/profile' }); },
  goAlbum() { wx.navigateTo({ url: '/pages/album/album' }); },
  goMusic() { wx.navigateTo({ url: '/pages/music/music' }); },
  goTogether() { wx.switchTab({ url: '/pages/together/together' }); },

  async markAllRead() {
    try {
      await api.post('/api/notices/read', {});
      await auth.refreshMe();
      await this.render();
    } catch (e) {
      wx.showToast({ title: e.message || '操作失败', icon: 'none' });
    }
  },

  async goInvite() {
    try {
      const res = await api.post('/api/invite', {});
      if (!res || !res.token) throw new Error('未生成邀请码');
      const base = api.getBase();
      const link = base + '/?invite=' + encodeURIComponent(res.token);
      wx.setClipboardData({
        data: '来我们的恋爱空间吧：' + link + '\n邀请码：' + res.token,
        success: () => wx.showToast({ title: '邀请链接已复制，发给 TA 吧', icon: 'none' })
      });
    } catch (e) {
      wx.showToast({ title: e.message || '邀请失败', icon: 'none' });
    }
  },

  showAbout() {
    wx.showModal({
      title: '恋爱空间',
      content: '一个只属于两个人的私密恋爱空间：发动态、存照片、聊天、听歌、记纪念日，数据完全自己掌握。\n版本 ' + (this.data.version || 'dev'),
      showCancel: false
    });
  },

  showServer() {
    wx.showModal({
      title: '当前服务器',
      content: api.getBase(),
      showCancel: false
    });
  },

  changeServer() {
    wx.showModal({
      title: '切换服务器',
      content: '切换服务器会退出当前登录，确定继续吗？',
      success: r => {
        if (!r.confirm) return;
        api.clearAuth();
        wx.reLaunch({ url: '/pages/auth/auth' });
      }
    });
  },

  // 云开发联调入口：调用云函数 hello，验证 小程序 → 云函数 链路（wx.cloud.init 已在 app.js onLaunch 完成）
  callCloudHello() {
    if (!wx.cloud) {
      wx.showModal({ title: '云开发未初始化', content: '当前基础库不支持 wx.cloud', showCancel: false });
      return;
    }
    wx.showLoading({ title: '调用云函数…' });
    wx.cloud.callFunction({
      name: 'hello',
      data: { name: '主人' }
    }).then(res => {
      wx.hideLoading();
      const r = (res && res.result) || {};
      wx.showModal({
        title: r.ok ? '云函数调用成功' : '云函数返回异常',
        content: 'openid: ' + (r.openid || '(空)') + '\nenv: ' + (r.env || '(空)') + '\nmessage: ' + (r.message || '') + '\nrequestId: ' + ((res && res.requestId) || ''),
        showCancel: false
      });
    }).catch(err => {
      wx.hideLoading();
      wx.showModal({
        title: '云函数调用失败',
        content: (err && err.errMsg) || (err && err.message) || JSON.stringify(err),
        showCancel: false
      });
    });
  },

  logout() {
    wx.showModal({
      title: '退出登录',
      content: '退出后需要重新输入账号密码。',
      success: async r => {
        if (!r.confirm) return;
        await auth.logout();
        wx.reLaunch({ url: '/pages/auth/auth' });
      }
    });
  }
});
