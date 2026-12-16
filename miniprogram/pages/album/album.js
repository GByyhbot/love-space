'use strict';

const api = require('../../utils/api');
const auth = require('../../utils/auth');
const media = require('../../utils/media');
const { app } = require('../../app');

const PAGE_SIZE = 60;

Page({
  data: {
    items: [],
    total: 0,
    loading: false,
    cursor: ''
  },

  async onShow() {
    if (!auth.ensureLogin()) return;
    if (this.data.items.length) return; // 已加载过就不重复拉
    await this.load(true);
  },

  async onPullDownRefresh() {
    try { await this.load(true); } finally { wx.stopPullDownRefresh(); }
  },

  onReachBottom() {
    if (!this.data.loading && this.data.cursor) this.load(false);
  },

  async load(reset) {
    if (this.data.loading) return;
    this.setData({ loading: true });
    try {
      const params = { limit: PAGE_SIZE, sort: 'upload' };
      // 分页：limit>0 即返回 {items, next_cursor, has_more, total}，游标原样带回去
      if (!reset && this.data.cursor) params.cursor = this.data.cursor;
      const res = await api.get('/api/photos', params);
      let list;
      let nextCursor = '';
      if (Array.isArray(res)) {
        list = reset ? res : res.slice(0, PAGE_SIZE);
        this.setData({ total: res.length });
      } else {
        list = res.items || [];
        nextCursor = res.next_cursor || '';
        this.setData({ total: res.total || list.length });
      }
      const mapped = [];
      for (const p of list) {
        let url = '';
        try { url = await media.localPath(media.previewPath(p.id)); } catch (e) { /* 忽略 */ }
        mapped.push({ id: p.id, url });
      }
      const items = reset ? mapped : this.data.items.concat(mapped);
      this.setData({
        items,
        cursor: nextCursor,
        total: Array.isArray(res) ? items.length : (this.data.total || items.length)
      });
    } catch (e) {
      wx.showToast({ title: e.message || '加载失败', icon: 'none' });
    } finally {
      this.setData({ loading: false });
    }
  },

  openPhoto(e) {
    const index = e.currentTarget.dataset.index;
    const urls = this.data.items.map(x => x.url).filter(Boolean);
    const cur = this.data.items[index] && this.data.items[index].url;
    if (!cur) return;
    wx.previewImage({ current: cur, urls });
  }
});
