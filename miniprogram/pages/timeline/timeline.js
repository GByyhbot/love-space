'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const fmt = require('../../utils/format');
const { app } = require('../../app');

const PAGE_SIZE = 20;

Page({
  data: {
    items: [],
    users: [],
    avatars: {},
    q: '',
    author: '',
    loading: false,
    hasMore: true,
    cursor: null,
    // 发布
    composing: false,
    draftContent: '',
    draftImages: [],   // [{mid, url, path}]
    uploading: false,
    publishing: false,
    // 评论
    commentTarget: '',
    comments: [],
    commentText: ''
  },

  onLoad(options) {
    this.pendingId = options && options.id ? options.id : '';
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    if (!app.globalData.me) {
      try { await auth.refreshAll(); } catch (e) { /* 忽略，下面会兜底 */ }
    }
    const me = app.globalData.me || {};
    await this.prepareAvatars(me.users || []);
    this.setData({ users: me.users || [] });
    if (this.pendingId) {
      // 首页点进来：定位到指定动态（简单做法：全量刷新后滚动，由 template 不支持直接滚）
      this.pendingId = '';
    }
    await this.load(true);
  },

  async onPullDownRefresh() {
    try { await this.load(true); } finally { wx.stopPullDownRefresh(); }
  },

  onReachBottom() {
    if (!this.data.loading && this.data.hasMore) this.load(false);
  },

  async prepareAvatars(users) {
    const avatars = Object.assign({}, this.data.avatars || {});
    await Promise.all(users.map(async u => {
      if (!u.avatar || avatars[u.id]) return;
      try { avatars[u.id] = await media.localPath(media.previewPath(u.avatar)); } catch (e) { /* 忽略 */ }
    }));
    this.setData({ avatars });
  },

  buildQueryFor(reset, cursor) {
    const { q, author } = this.data;
    const params = { kind: 'post', limit: PAGE_SIZE + 1 };
    if (q) params.q = q;
    if (author) params.author = author;
    if (!reset && cursor) {
      params.before = cursor.created;
      params.before_id = cursor.id;
    }
    return params;
  },

  async load(reset) {
    if (this.data.loading) return;
    const myId = app.myId();
    // 注意：this.data.cursor 是「上一页最后一条」，此时 items 里还没有它；
    // 拿到新页后再把下一页游标换成「本页最后一条」，首次进入不会漏第一条。
    const cursor = reset ? null : this.data.cursor;
    const params = this.buildQueryFor(reset, cursor);
    this.setData({ loading: true });
    try {
      const fetched = await api.get('/api/records', params);
      const list = fetched || [];
      const page = list.slice(0, PAGE_SIZE);
      const hasMore = list.length > PAGE_SIZE;
      const mapped = await this.mapRecords(page);

      let items;
      if (reset) {
        items = mapped;
      } else {
        const seen = new Set(this.data.items.map(x => x.id));
        items = this.data.items.concat(mapped.filter(x => !seen.has(x.id)));
      }
      const last = page.length ? page[page.length - 1] : null;
      this.setData({
        items,
        hasMore,
        cursor: last ? { created: last.created, id: last.id } : null
      });
    } catch (e) {
      wx.showToast({ title: e.message || '加载失败', icon: 'none' });
    } finally {
      this.setData({ loading: false });
    }
  },

  async mapRecords(records) {
    const myId = app.myId();
    const avatars = this.data.avatars || {};
    const out = [];
    for (const r of records) {
      const body = r.body || {};
      const images = [];
      for (const m of (r.media || [])) {
        if (m.mime && m.mime.indexOf('image/') === 0) {
          try { images.push(await media.localPath(media.previewPath(m.id))); } catch (e) { /* 忽略 */ }
        }
      }
      out.push({
        id: r.id,
        authorName: app.person(r.author).name,
        avatar: avatars[r.author] || '',
        timeText: fmt.relTime(r.created),
        title: body.title || '',
        content: body.content || '',
        images,
        liked: (r.likes || []).indexOf(myId) >= 0,
        likeCount: (r.likes || []).length,
        commentCount: (r.comments || []).length
      });
    }
    return out;
  },

  // 搜索与作者筛选
  onSearchInput(e) { this.setData({ q: e.detail.value }); },
  onSearch() { this.load(true); },
  toggleAuthor(e) {
    const id = e.currentTarget.dataset.id;
    this.setData({ author: this.data.author === id ? '' : id });
    this.load(true);
  },

  // 发布
  openComposer() {
    this.setData({ composing: true, draftContent: '', draftImages: [] });
  },
  closeComposer() {
    if (this.data.uploading) return;
    this.setData({ composing: false });
  },
  onDraftInput(e) { this.setData({ draftContent: e.detail.value }); },

  chooseImages() {
    wx.chooseMedia({
      count: 9,
      mediaType: ['image'],
      sourceType: ['album', 'camera'],
      success: async res => {
        this.setData({ uploading: true });
        try {
          const files = res.tempFiles || [];
          const list = (this.data.draftImages || []).slice();
          for (const f of files) {
            const up = await api.uploadMedia(f.tempFilePath);
            list.push({ mid: up.id, url: f.tempFilePath, path: f.tempFilePath });
            this.setData({ draftImages: list.slice() });
          }
        } catch (e) {
          wx.showToast({ title: e.message || '上传失败', icon: 'none' });
        } finally {
          this.setData({ uploading: false });
        }
      }
    });
  },

  removeDraftImage(e) {
    const mid = e.currentTarget.dataset.mid;
    this.setData({ draftImages: this.data.draftImages.filter(x => x.mid !== mid) });
  },

  async publish() {
    if (this.data.uploading) return;
    const content = (this.data.draftContent || '').trim();
    const mids = (this.data.draftImages || []).map(x => x.mid);
    if (!content && !mids.length) return;
    // 注意：发布期间 uploading=true 会让按钮 disabled；这里用独立状态，避免上传图片时
    // 和图片上传进度混在一起（图片上传完 uploading 会回到 false）
    if (this.data.publishing) return;
    this.setData({ publishing: true });
    try {
      const clientId = 'mp' + Date.now() + Math.random().toString(36).slice(2, 8);
      const body = { content, media: mids, date: fmt.today() };
      const created = await api.post('/api/records', { kind: 'post', body, client_id: clientId });
      this.setData({ composing: false, draftContent: '', draftImages: [], publishing: false });
      // 更新缓存并重载列表
      app.globalData.records.push(created);
      await this.load(true);
      wx.showToast({ title: '这一刻，已经好好收藏', icon: 'none' });
    } catch (e) {
      this.setData({ publishing: false });
      wx.showToast({ title: e.message || '发布失败', icon: 'none' });
    }
  },

  // 点赞
  async toggleLike(e) {
    const id = e.currentTarget.dataset.id;
    try {
      await api.post('/api/records/' + encodeURIComponent(id) + '/like');
      const items = this.data.items.map(it => {
        if (it.id !== id) return it;
        const liked = !it.liked;
        return Object.assign({}, it, {
          liked,
          likeCount: Math.max(0, (it.likeCount || 0) + (liked ? 1 : -1))
        });
      });
      this.setData({ items });
    } catch (err) {
      wx.showToast({ title: err.message || '操作失败', icon: 'none' });
    }
  },

  // 图片预览
  previewImage(e) {
    const id = e.currentTarget.dataset.id;
    const item = this.data.items.find(x => x.id === id);
    if (!item || !item.images.length) return;
    wx.previewImage({ current: e.currentTarget.dataset.src, urls: item.images });
  },

  // 评论
  openComments(e) {
    const id = e.currentTarget.dataset.id;
    const item = this.data.items.find(x => x.id === id);
    if (!item) return;
    this.setData({ commentTarget: id, commentText: '' });
    this.loadComments(id);
  },

  closeComments() {
    this.setData({ commentTarget: '', comments: [], commentText: '' });
  },

  noop() {},

  async loadComments(rid) {
    try {
      const r = await api.get('/api/records/' + encodeURIComponent(rid));
      const myId = app.myId();
      this.setData({
        comments: (r.comments || []).map(c => ({
          id: c.id,
          authorName: app.person(c.author).name,
          content: c.content,
          mine: c.author === myId
        }))
      });
    } catch (e) {
      wx.showToast({ title: e.message || '加载评论失败', icon: 'none' });
    }
  },

  onCommentInput(e) { this.setData({ commentText: e.detail.value }); },

  async sendComment() {
    const rid = this.data.commentTarget;
    const content = (this.data.commentText || '').trim();
    if (!rid || !content) return;
    try {
      await api.post('/api/records/' + encodeURIComponent(rid) + '/comments', { content });
      this.setData({ commentText: '' });
      await this.loadComments(rid);
      const items = this.data.items.map(it => it.id === rid
        ? Object.assign({}, it, { commentCount: (it.commentCount || 0) + 1 }) : it);
      this.setData({ items });
    } catch (e) {
      wx.showToast({ title: e.message || '评论失败', icon: 'none' });
    }
  },

  async deleteComment(e) {
    const cid = e.currentTarget.dataset.cid;
    try {
      await api.del('/api/comments/' + encodeURIComponent(cid));
      await this.loadComments(this.data.commentTarget);
    } catch (err) {
      wx.showToast({ title: err.message || '删除失败', icon: 'none' });
    }
  }
});
