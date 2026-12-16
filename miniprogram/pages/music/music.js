'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const { app } = require('../../app');

function audioContext(owner) {
  if (!owner._audio) {
    owner._audio = wx.createInnerAudioContext();
    owner._audio.onEnded(() => owner.setData({ playingId: '', tryingIdx: -1 }));
    owner._audio.onStop(() => owner.setData({ playingId: '', tryingIdx: -1 }));
    owner._audio.onError(() => {
      owner.setData({ playingId: '', tryingIdx: -1 });
      wx.showToast({ title: '播放失败', icon: 'none' });
    });
  }
  return owner._audio;
}

Page({
  data: {
    q: '',
    lastQuery: '',
    results: [],
    provider: '',
    searching: false,
    searchError: '',
    tryingIdx: -1,
    library: [],
    loadingLibrary: false,
    playingId: ''
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    await this.loadLibrary();
  },

  onHide() { this.stopAudio(); },
  onUnload() { this.stopAudio(); },

  async loadLibrary() {
    this.setData({ loadingLibrary: true });
    try {
      const records = await api.get('/api/records', { kind: 'music', limit: 200 });
      const library = (records || []).map(r => {
        const b = r.body || {};
        return {
          id: r.id,
          title: b.title || (b.song && b.song.title) || '未命名歌曲',
          artist: b.artist || (b.song && b.song.artist) || '',
          media: r.media || []
        };
      });
      this.setData({ library });
    } catch (e) {
      wx.showToast({ title: e.message || '加载音乐库失败', icon: 'none' });
    } finally {
      this.setData({ loadingLibrary: false });
    }
  },

  onSearchInput(e) { this.setData({ q: e.detail.value }); },

  async search() {
    const q = (this.data.q || '').trim();
    if (!q || this.data.searching) return;
    this.setData({ searching: true, searchError: '', lastQuery: q });
    try {
      const res = await api.get('/api/music/search', { q, limit: 15 });
      this.setData({
        results: (res && res.items) || [],
        provider: (res && res.provider) || ''
      });
    } catch (e) {
      this.setData({ results: [], searchError: e.message || '搜索失败' });
    } finally {
      this.setData({ searching: false });
    }
  },

  stopAudio() {
    if (this._audio) {
      try { this._audio.stop(); } catch (e) { /* 忽略 */ }
    }
    if (this.data.playingId || this.data.tryingIdx >= 0) {
      this.setData({ playingId: '', tryingIdx: -1 });
    }
  },

  // 试听：服务端同源转发 /api/music/stream?u=&id=&provider=，需要带 Authorization → 先下载
  async trySong(e) {
    const idx = Number(e.currentTarget.dataset.idx);
    if (this.data.tryingIdx === idx) {
      this.stopAudio();
      return;
    }
    const song = this.data.results[idx];
    if (!song) return;
    const params = [];
    if (song.src) params.push('u=' + encodeURIComponent(song.src));
    if (song.song_id || song.id) params.push('id=' + encodeURIComponent(song.song_id || song.id));
    if (song.provider) params.push('provider=' + encodeURIComponent(song.provider));
    if (!params.length) {
      wx.showToast({ title: '这首歌缺少试听地址', icon: 'none' });
      return;
    }
    try {
      this.setData({ tryingIdx: idx });
      const local = await media.localPath('/api/music/stream?' + params.join('&'));
      const audio = audioContext(this);
      audio.stop();
      audio.src = local;
      audio.play();
    } catch (err) {
      this.setData({ tryingIdx: -1 });
      wx.showToast({ title: err.message || '试听失败', icon: 'none' });
    }
  },

  // 收藏到音乐库（服务端会下载到 media/music 并加进 playlist）
  async importSong(e) {
    const idx = Number(e.currentTarget.dataset.idx);
    const song = this.data.results[idx];
    if (!song) return;
    wx.showLoading({ title: '收藏中…', mask: true });
    try {
      await api.post('/api/music/import', {
        title: song.title || '',
        artist: song.artist || '',
        album: song.album || '',
        provider: song.provider || '',
        song_id: song.song_id || song.id || '',
        src: song.src || '',
        art: song.art || song.cover || '',
        dur: song.dur || song.duration || 0,
        add_to_playlist: true
      });
      wx.hideLoading();
      wx.showToast({ title: '已收藏到音乐库', icon: 'none' });
      await this.loadLibrary();
    } catch (err) {
      wx.hideLoading();
      wx.showToast({ title: err.message || '收藏失败', icon: 'none' });
    }
  },

  // 播放音乐库里的歌：优先用歌曲记录携带的本地媒体，没有则用在线地址
  async playLibrary(e) {
    const id = e.currentTarget.dataset.id;
    if (this.data.playingId === id) {
      this.stopAudio();
      return;
    }
    const item = this.data.library.find(x => x.id === id);
    if (!item) return;
    const audioFile = (item.media || []).find(m => m.mime && m.mime.indexOf('audio/') === 0);
    if (!audioFile) {
      wx.showToast({ title: '这首没有可播放的音频文件', icon: 'none' });
      return;
    }
    try {
      this.setData({ playingId: id, tryingIdx: -1 });
      const local = await media.localPath(media.previewPath(audioFile.id));
      const audio = audioContext(this);
      audio.stop();
      audio.src = local;
      audio.play();
    } catch (err) {
      this.setData({ playingId: '' });
      wx.showToast({ title: err.message || '播放失败', icon: 'none' });
    }
  }
});
