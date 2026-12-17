'use strict';

/**
 * 全局业务状态与常量。
 * 页面通过 app.globalData 读取，修改后调用页面自身的 setData。
 */

// 服务端「除聊天外」的记录 kind 全集（与 Web 端 kindLabel 对齐）。
// 注意：diary/draft/surprise 是私密类，列表接口不传 kind 时默认不带它们。
const ALL_KINDS = [
  'post', 'diary', 'draft', 'surprise', 'anniversary', 'wish', 'personal_wish', 'mood',
  'note', 'question', 'habit', 'chat', 'album', 'quest', 'ledger', 'period', 'music'
];

const KIND_LABEL = {
  post: '时光动态', diary: '私密日记', draft: '草稿', surprise: '定时惊喜',
  anniversary: '纪念日', wish: '共同愿望', personal_wish: '个人心愿', mood: '每日心情',
  note: '留言板', question: '情侣问答', habit: '共同打卡', chat: '聊天',
  album: '相册', quest: '恋爱清单', ledger: '共同账本', period: '生理期', music: '音乐'
};

const KIND_EMOJI = {
  post: '📝', diary: '📔', draft: '📄', surprise: '🎁', anniversary: '📅', wish: '✨',
  personal_wish: '💝', mood: '🌤', note: '💌', question: '💭', habit: '🌱', quest: '💫',
  ledger: '💰', period: '🌸', music: '🎵', album: '📷', chat: '💬'
};

// 心情 emoji 候选（与 Web 端一致的常见一套；服务端只存 emoji 字符串）
const MOOD_EMOJIS = ['😊', '🥰', '😌', '😂', '🥺', '😐', '😔', '😭', '😡', '🤗', '😴', '🤔'];

const TAB_PAGES = ['/pages/home/home', '/pages/timeline/timeline', '/pages/chat/chat', '/pages/together/together', '/pages/mine/mine'];

const app = {
  globalData: {
    baseUrl: '',
    token: '',
    me: null,        // { user, users, space, unread, chat_unread }
    records: [],     // 记录缓存（不含 chat；chat 单独在 chat 页维护）
    photos: [],
    notices: [],
    version: '',
    build: '',
    cloudEnv: '',
    cloudError: ''
  },

  // 启动时恢复本地保存的后端地址与令牌；未登录时进登录页（首页是 tab 页，
  // 未登录也能打开，不能在 onLaunch 里 reLaunch——会打断 tab 初始化流程）。
  onLaunch() {
    const savedBase = wx.getStorageSync('love_base');
    const savedToken = wx.getStorageSync('love_token');
    this.globalData.baseUrl = (savedBase || '').replace(/\/+$/, '');
    this.globalData.token = savedToken || '';
    this.initCloud();
  },

  // 微信云开发初始化（环境已绑定小程序 wx402ef7868535edcd）。
  // 云函数里用 cloud.getWXContext().OPENID 识别用户，天然免登录；
  // 这里只做一次 init，具体云能力由各页面按需调用。
  initCloud() {
    const env = 'crucial-roundworm-d5dhd6997d3064';
    if (!wx.cloud) {
      // 基础库过低时没有 wx.cloud，不阻塞主流程
      return;
    }
    try {
      wx.cloud.init({ env, traceUser: true });
      this.globalData.cloudEnv = env;
    } catch (e) {
      this.globalData.cloudError = e && e.message ? e.message : String(e);
    }
  },

  // 页面内安全的登录守卫：需要登录但没有令牌/地址时回登录页，返回 false
  ensureLogin() {
    if (!this.globalData.baseUrl || !this.globalData.token) {
      wx.reLaunch({ url: '/pages/auth/auth' });
      return false;
    }
    return true;
  },

  setBase(url) {
    this.globalData.baseUrl = (url || '').replace(/\/+$/, '');
    wx.setStorageSync('love_base', this.globalData.baseUrl);
  },

  setToken(token) {
    this.globalData.token = token || '';
    if (token) wx.setStorageSync('love_token', token);
    else wx.removeStorageSync('love_token');
  },

  clearAuth() {
    this.globalData.token = '';
    this.globalData.me = null;
    this.globalData.records = [];
    this.globalData.photos = [];
    this.globalData.notices = [];
    wx.removeStorageSync('love_token');
  },

  // 当前用户 id：有 me 返回 user.id，否则空串
  myId() {
    return (this.globalData.me && this.globalData.me.user && this.globalData.me.user.id) || '';
  },

  // 按 id 找成员（两个人都在 me.users 里）
  person(id) {
    const users = (this.globalData.me && this.globalData.me.users) || [];
    return users.find(u => u.id === id) || { id, name: 'TA', avatar: '' };
  }
};

module.exports = { app, ALL_KINDS, KIND_LABEL, KIND_EMOJI, MOOD_EMOJIS, TAB_PAGES };
