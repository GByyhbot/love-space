'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const { app } = require('../../app');

Page({
  data: {
    name: '',
    avatarId: '',
    avatarUrl: '',
    oldPassword: '',
    newPassword: '',
    saving: false,
    error: ''
  },

  async onLoad() {
    if (!auth.ensureLogin()) return;
    if (!app.globalData.me) {
      try { await auth.refreshMe(); } catch (e) { /* 忽略 */ }
    }
    const user = (app.globalData.me && app.globalData.me.user) || {};
    let avatarUrl = '';
    if (user.avatar) {
      try { avatarUrl = await media.localPath(media.previewPath(user.avatar)); } catch (e) { /* 忽略 */ }
    }
    this.setData({
      name: user.name || '',
      avatarId: user.avatar || '',
      avatarUrl
    });
  },

  onNameInput(e) { this.setData({ name: e.detail.value, error: '' }); },
  onOldPasswordInput(e) { this.setData({ oldPassword: e.detail.value, error: '' }); },
  onNewPasswordInput(e) { this.setData({ newPassword: e.detail.value, error: '' }); },

  chooseAvatar() {
    wx.chooseMedia({
      count: 1,
      mediaType: ['image'],
      sourceType: ['album', 'camera'],
      success: async res => {
        const file = (res.tempFiles || [])[0];
        if (!file) return;
        wx.showLoading({ title: '上传中…', mask: true });
        try {
          const up = await api.uploadMedia(file.tempFilePath);
          wx.hideLoading();
          this.setData({ avatarId: up.id, avatarUrl: file.tempFilePath });
        } catch (e) {
          wx.hideLoading();
          wx.showToast({ title: e.message || '上传失败', icon: 'none' });
        }
      }
    });
  },

  async save() {
    if (this.data.saving) return;
    const name = (this.data.name || '').trim();
    if (!name) {
      this.setData({ error: '请填写昵称' });
      return;
    }
    const oldPassword = this.data.oldPassword || '';
    const newPassword = this.data.newPassword || '';
    if (newPassword && newPassword.length < auth.PASSWORD_MIN) {
      this.setData({ error: '新密码至少 ' + auth.PASSWORD_MIN + ' 个字符' });
      return;
    }
    if (newPassword && !oldPassword) {
      this.setData({ error: '修改密码需要填写原密码' });
      return;
    }
    this.setData({ saving: true, error: '' });
    try {
      const payload = { name, avatar: this.data.avatarId || '' };
      if (newPassword) {
        payload.old_password = oldPassword;
        payload.new_password = newPassword;
      }
      const res = await api.put('/api/profile', payload);
      if (res && res.login_required) {
        // 改密后服务端清空了所有会话（含当前令牌）→ 回登录页
        api.clearAuth();
        wx.showToast({ title: '密码已修改，请重新登录', icon: 'none' });
        setTimeout(() => wx.reLaunch({ url: '/pages/auth/auth' }), 600);
        return;
      }
      await auth.refreshMe();
      this.setData({ saving: false, oldPassword: '', newPassword: '' });
      wx.showToast({ title: '资料已保存', icon: 'none' });
      setTimeout(() => wx.navigateBack(), 500);
    } catch (e) {
      this.setData({ saving: false, error: e.message || '保存失败' });
    }
  }
});
