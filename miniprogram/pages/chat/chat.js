'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const fmt = require('../../utils/format');
const { app } = require('../../app');

const PAGE_SIZE = 100;
const POLL_INTERVAL = 4000;

Page({
  data: {
    messages: [],
    loaded: false,
    hasMore: true,
    loadingOlder: false,
    text: '',
    sending: false,
    scrollInto: '',
    playingId: '',
    // 语音
    recording: false,
    recordingState: '', // preparing | recording | uploading
    recordSeconds: 0
  },

  onShow() {
    if (!auth.ensureLogin()) return;
    this.refresh(true).then(() => this.markChatRead());
    this.startPolling();
    this.startAudio();
  },

  onHide() {
    this.stopPolling();
    this.stopAudio();
  },

  onUnload() {
    this.stopPolling();
    this.stopAudio();
    this.cleanupRecorder();
  },

  async onPullDownRefresh() {
    try { await this.refresh(true); } finally { wx.stopPullDownRefresh(); }
  },

  // ---------- 拉取 ----------
  async refresh(reset) {
    try {
      const fetched = await api.get('/api/records', { kind: 'chat', limit: PAGE_SIZE });
      const list = fetched || [];
      // 接口是倒序（新→旧）；统一按时间升序展示
      const asc = list.slice().reverse();
      const hasMore = asc.length >= PAGE_SIZE;
      const mapped = await this.mapMessages(asc);
      this.setData({ messages: mapped, loaded: true, hasMore });
      this.scrollToBottom();
    } catch (e) {
      // 401 会由 api 层跳登录，这里只提示其它错误
      if (this.data.loaded) wx.showToast({ title: e.message || '加载失败', icon: 'none' });
    }
  },

  async loadOlder() {
    if (this.data.loadingOlder || !this.data.hasMore) return;
    const oldest = this.data.messages[0];
    if (!oldest) return;
    this.setData({ loadingOlder: true });
    try {
      const fetched = await api.get('/api/records', {
        kind: 'chat', limit: PAGE_SIZE, before: oldest.created, before_id: oldest.id
      });
      const list = (fetched || []).slice().reverse();
      const mapped = await this.mapMessages(list);
      const seen = new Set(this.data.messages.map(m => m.id));
      const older = mapped.filter(m => !seen.has(m.id));
      this.setData({
        messages: older.concat(this.data.messages),
        hasMore: list.length >= PAGE_SIZE
      });
    } catch (e) {
      wx.showToast({ title: e.message || '加载失败', icon: 'none' });
    } finally {
      this.setData({ loadingOlder: false });
    }
  },

  async mapMessages(list) {
    const myId = app.myId();
    const users = (app.globalData.me && app.globalData.me.users) || [];
    const avatars = {};
    await Promise.all(users.map(async u => {
      if (u.avatar) {
        try { avatars[u.id] = await media.localPath(media.previewPath(u.avatar)); } catch (e) { /* 忽略 */ }
      }
    }));
    const out = [];
    for (const r of list) {
      const body = r.body || {};
      const mediaList = r.media || [];
      const images = [];
      let audioUrl = '';
      let duration = 0;
      for (const m of mediaList) {
        if (m.mime && m.mime.indexOf('image/') === 0) {
          try { images.push(await media.localPath(media.previewPath(m.id))); } catch (e) { /* 忽略 */ }
        } else if (m.mime && m.mime.indexOf('audio/') === 0) {
          try { audioUrl = await media.localPath(media.previewPath(m.id)); } catch (e) { /* 忽略 */ }
          duration = body.duration || body.audio_duration || 0;
        }
      }
      out.push({
        id: r.id,
        mine: r.author === myId,
        authorName: app.person(r.author).name,
        avatar: avatars[r.author] || '',
        content: body.content || '',
        imageUrl: images[0] || '',
        audioUrl,
        duration,
        created: r.created,
        timeText: fmt.relTime(r.created)
      });
    }
    return out;
  },

  scrollToBottom() {
    this.setData({ scrollInto: '' });
    setTimeout(() => this.setData({ scrollInto: 'chat-bottom' }), 60);
  },

  // 轮询：聊天页停留期间每 4 秒轻量检查一次未读，有变化才整页重拉
  startPolling() {
    this.stopPolling();
    this.timer = setInterval(async () => {
      if (this.data.recording) return;
      try {
        const me = await api.get('/api/me');
        const prev = (app.globalData.me && app.globalData.me.chat_unread) || 0;
        const chatUnread = (me && me.chat_unread) || 0;
        app.globalData.me = me;
        if (chatUnread !== prev || chatUnread > 0) {
          await this.refresh(true);
          this.markChatRead();
        }
      } catch (e) { /* 轮询失败静默 */ }
    }, POLL_INTERVAL);
  },

  stopPolling() {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  },

  async markChatRead() {
    try {
      // /api/notices/read 的事件类型是 query 参数（?event=chat），不是 JSON body
      await api.post('/api/notices/read?event=chat', {});
    } catch (e) { /* 忽略 */ }
  },

  // ---------- 发送文字 ----------
  onTextInput(e) { this.setData({ text: e.detail.value }); },

  async send() {
    const content = (this.data.text || '').trim();
    if (!content || this.data.sending) return;
    await this.sendChat({ content });
  },

  async sendChat(body) {
    this.setData({ sending: true });
    try {
      const clientId = 'mpc' + Date.now() + Math.random().toString(36).slice(2, 8);
      const payload = Object.assign({ content: '', media: [] }, body, { date: fmt.today() });
      const created = await api.post('/api/records', { kind: 'chat', body: payload, client_id: clientId });
      const [mapped] = await this.mapMessages([created]);
      this.setData({ messages: this.data.messages.concat([mapped]), text: '', sending: false });
      this.scrollToBottom();
    } catch (e) {
      this.setData({ sending: false });
      wx.showToast({ title: e.message || '发送失败', icon: 'none' });
    }
  },

  // ---------- 发送图片 ----------
  chooseImage() {
    wx.chooseMedia({
      count: 1,
      mediaType: ['image'],
      sourceType: ['album', 'camera'],
      success: async res => {
        const file = (res.tempFiles || [])[0];
        if (!file) return;
        this.setData({ sending: true });
        try {
          const up = await api.uploadMedia(file.tempFilePath);
          await this.sendChat({ media: [up.id] });
        } catch (e) {
          this.setData({ sending: false });
          wx.showToast({ title: e.message || '上传失败', icon: 'none' });
        }
      }
    });
  },

  // ---------- 图片预览 ----------
  previewImage(e) {
    const src = e.currentTarget.dataset.src;
    const urls = this.data.messages.map(m => m.imageUrl).filter(Boolean);
    if (!src) return;
    wx.previewImage({ current: src, urls });
  },

  // ---------- 语音录制 ----------
  toggleVoice() {
    if (this.data.recording) return;
    wx.authorize({
      scope: 'scope.record',
      success: () => this.startRecord(),
      fail: () => {
        wx.showModal({
          title: '需要麦克风权限',
          content: '开启后才能在聊天里发送语音，是否去设置？',
          success: r => { if (r.confirm) wx.openSetting(); }
        });
      }
    });
  },

  cleanupRecorder() {
    if (this._recTimer) { clearInterval(this._recTimer); this._recTimer = null; }
    if (this._recorder) {
      try { this._recorder.stop(); } catch (e) { /* 忽略 */ }
      this._recorder = null;
    }
  },

  // 录制器只创建一次（getRecorderManager 是单例；反复注册 onStop 会叠回调）
  ensureRecorder() {
    if (this._recorder) return this._recorder;
    const recorder = wx.getRecorderManager();
    recorder.onStart(() => {
      this.setData({ recording: true, recordingState: 'recording', recordSeconds: 0 });
      this._recTimer = setInterval(() => {
        const next = this.data.recordSeconds + 1;
        if (next >= 60) { this.stopRecord(); return; }
        this.setData({ recordSeconds: next });
      }, 1000);
    });
    recorder.onStop(res => {
      if (this._recTimer) { clearInterval(this._recTimer); this._recTimer = null; }
      this._recorder = null;
      const cancelled = this._recordCancelled;
      this._recordCancelled = false;
      if (cancelled) {
        this.setData({ recording: false, recordingState: '', recordSeconds: 0 });
        return;
      }
      this.uploadVoice(res.tempFilePath, res.duration || (this.data.recordSeconds * 1000));
    });
    recorder.onError(() => {
      if (this._recTimer) { clearInterval(this._recTimer); this._recTimer = null; }
      this._recorder = null;
      this.setData({ recording: false, recordingState: '', recordSeconds: 0 });
      wx.showToast({ title: '录音失败，请重试', icon: 'none' });
    });
    this._recorder = recorder;
    return recorder;
  },

  startRecord() {
    const recorder = this.ensureRecorder();
    this._recordCancelled = false;
    try {
      recorder.start({ duration: 60000, format: 'mp3', sampleRate: 16000, numberOfChannels: 1, encodeBitRate: 48000 });
    } catch (e) {
      this._recorder = null;
      wx.showToast({ title: '当前环境不支持录音，可用「时光」上传语音文件', icon: 'none' });
    }
  },

  stopRecord() {
    if (this._recorder) {
      try { this._recorder.stop(); } catch (e) { /* 忽略 */ }
    }
  },

  cancelRecord() {
    this._recordCancelled = true;
    this.stopRecord();
  },

  async uploadVoice(filePath, durationMs) {
    this.setData({ recordingState: 'uploading' });
    try {
      const up = await api.uploadMedia(filePath);
      const seconds = Math.max(1, Math.round((durationMs || 0) / 1000));
      await this.sendChat({ media: [up.id], content: '', duration: seconds });
      this.setData({ recording: false, recordingState: '', recordSeconds: 0 });
    } catch (e) {
      this.setData({ recording: false, recordingState: '', recordSeconds: 0 });
      wx.showToast({ title: e.message || '语音发送失败', icon: 'none' });
    }
  },

  // ---------- 语音播放 ----------
  startAudio() {
    if (!this._audio) {
      this._audio = wx.createInnerAudioContext();
      this._audio.onEnded(() => this.setData({ playingId: '' }));
      this._audio.onStop(() => this.setData({ playingId: '' }));
      this._audio.onError(() => {
        this.setData({ playingId: '' });
        wx.showToast({ title: '语音播放失败', icon: 'none' });
      });
    }
  },

  stopAudio() {
    if (this._audio) {
      try { this._audio.stop(); } catch (e) { /* 忽略 */ }
    }
    if (this.data.playingId) this.setData({ playingId: '' });
  },

  playVoice(e) {
    const src = e.currentTarget.dataset.src;
    const id = e.currentTarget.dataset.id;
    if (!src) return;
    if (this.data.playingId === id) {
      this.stopAudio();
      return;
    }
    this.startAudio();
    this._audio.stop();
    this._audio.src = src;
    this._audio.play();
    this.setData({ playingId: id });
  }
});
