'use strict';

/**
 * 鉴权与全局数据同步（对齐 Web 端 boot/refreshData 的最小版本）。
 * 小程序凭据是 Bearer 令牌（/api/mp/session 换取），不再是 Cookie。
 */

const api = require('./api');
const { app, ALL_KINDS } = require('../app');

const PASSWORD_MIN = 10;

/**
 * 检查空间状态：是否已初始化、是否需要初始化口令。
 */
async function fetchStatus() {
  return api.get('/api/status', null, { noAuth: true });
}

/**
 * 已有令牌时校验会话是否有效（/api/me），返回 me 对象或 null。
 */
async function fetchMe() {
  if (!api.hasToken()) return null;
  try {
    const me = await api.get('/api/me');
    app.globalData.me = me;
    return me;
  } catch (e) {
    return null;
  }
}

/**
 * 登录 / 初始化 / 接受邀请，统一返回 me。
 * @param {'login'|'setup'|'join'} mode
 * @param {object} form { username, password, name?, token? }
 */
async function submitAuth(mode, form) {
  let path;
  let payload;
  if (mode === 'login') {
    path = '/api/mp/session';
    payload = { username: form.username, password: form.password };
  } else if (mode === 'setup') {
    path = '/api/setup';
    payload = {
      username: form.username, password: form.password,
      name: form.name || '亲爱的', token: form.token || ''
    };
  } else {
    path = '/api/join';
    payload = {
      username: form.username, password: form.password,
      name: form.name || '亲爱的', token: form.token || ''
    };
  }
  const res = await api.post(path, payload, { noAuth: true });
  if (mode === 'login') {
    if (!res || !res.token) throw new Error('登录失败：服务端未返回令牌');
    api.setToken(res.token);
  } else {
    // setup/join 下发的是 Cookie（小程序存不住），再走一次令牌换领
    const login = await api.post('/api/mp/session', {
      username: form.username, password: form.password
    }, { noAuth: true });
    if (!login || !login.token) throw new Error('登录失败：服务端未返回令牌');
    api.setToken(login.token);
  }
  const me = await api.get('/api/me');
  app.globalData.me = me;
  return me;
}

/**
 * 拉取首屏数据：me + 非聊天记录(1000) + 相册照片 + 通知。
 * 聊天记录由聊天页单独拉最近 200 条。
 */
async function refreshAll() {
  const [me, others, chats, photos, notices] = await Promise.all([
    api.get('/api/me'),
    api.get('/api/records', { kind: ALL_KINDS.join(','), exclude: 'chat', limit: 1000 }),
    api.get('/api/records', { kind: 'chat', limit: 200 }),
    api.get('/api/photos'),
    api.get('/api/notices')
  ]);
  app.globalData.me = me;
  const byId = new Map();
  (others || []).forEach(r => byId.set(r.id, r));
  (chats || []).forEach(r => byId.set(r.id, r));
  app.globalData.records = Array.from(byId.values());
  app.globalData.photos = photos || [];
  app.globalData.notices = notices || [];
  return me;
}

/**
 * 仅刷新 /api/me（未读数等）。
 */
async function refreshMe() {
  const me = await api.get('/api/me');
  app.globalData.me = me;
  return me;
}

/**
 * 登出：注销令牌并清本地状态。
 */
async function logout() {
  try {
    if (api.hasToken()) await api.post('/api/mp/logout', {});
  } catch (e) { /* 忽略网络错误，本地照常退出 */ }
  api.clearAuth();
}

/**
 * 页面守卫：没有令牌就跳登录页。返回 true 表示已登录。
 */
function ensureLogin() {
  if (!api.hasBase()) {
    wx.reLaunch({ url: '/pages/auth/auth' });
    return false;
  }
  if (!api.hasToken()) {
    wx.reLaunch({ url: '/pages/auth/auth' });
    return false;
  }
  return true;
}

module.exports = {
  PASSWORD_MIN, fetchStatus, fetchMe, submitAuth, refreshAll, refreshMe, logout, ensureLogin
};
