'use strict';

/**
 * 统一网络层：wx.request 封装。
 * - 自动带 Authorization: Bearer <token>（小程序会话令牌，走 /api/mp/session 换取）
 * - 自动带 X-Love-Space: 1（写接口防护，服务端 Bearer 路径虽已放行，带上更稳）
 * - 401 统一清会话并跳登录页
 * - 网络错误/非 2xx 抛 Error(detail 原文)
 */

const BASE_KEY = 'love_base';
const TOKEN_KEY = 'love_token';

function getBase() {
  const app = getApp();
  if (app && app.globalData && app.globalData.baseUrl) return app.globalData.baseUrl;
  return wx.getStorageSync(BASE_KEY) || '';
}

function getToken() {
  const app = getApp();
  if (app && app.globalData && app.globalData.token) return app.globalData.token;
  return wx.getStorageSync(TOKEN_KEY) || '';
}

function setBase(url) {
  const clean = String(url || '').replace(/\/+$/, '');
  const app = getApp();
  if (app && app.globalData) app.globalData.baseUrl = clean;
  wx.setStorageSync(BASE_KEY, clean);
}

function setToken(token) {
  const app = getApp();
  const t = token || '';
  if (app && app.globalData) app.globalData.token = t;
  if (t) wx.setStorageSync(TOKEN_KEY, t);
  else wx.removeStorageSync(TOKEN_KEY);
}

function clearAuth() {
  setToken('');
  const app = getApp();
  if (app && app.globalData) {
    app.globalData.me = null;
    app.globalData.records = [];
    app.globalData.photos = [];
    app.globalData.notices = [];
  }
}

// 拼接完整地址（相对路径 → baseUrl + path）
function url(path) {
  if (/^https?:\/\//.test(path)) return path;
  const base = getBase();
  return base + (path.charAt(0) === '/' ? path : '/' + path);
}

// 查询串：对象 → a=1&b=2（跳过 undefined/null/空串）
function qs(params) {
  if (!params) return '';
  const parts = [];
  Object.keys(params).forEach(k => {
    const v = params[k];
    if (v === undefined || v === null || v === '') return;
    parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
  });
  return parts.length ? '?' + parts.join('&') : '';
}

/**
 * 请求核心。
 * @param {object} opts { path, method, data, header, timeout, noAuth, raw }
 *  - data: GET 时作为 query 拼接；其它方法作为 JSON body
 *  - raw: true 时 resolve 原始状态码与响应体（图片下载等）
 */
function request(opts) {
  const method = (opts.method || 'GET').toUpperCase();
  const headers = Object.assign({ 'content-type': 'application/json' }, opts.header || {});
  const token = opts.noAuth ? '' : getToken();
  if (token) headers['Authorization'] = 'Bearer ' + token;
  headers['X-Love-Space'] = '1';

  let fullUrl = url(opts.path);
  let body = opts.data;
  if (method === 'GET' && opts.data) {
    const s = qs(opts.data);
    if (s) {
      // 已有查询串时用 & 连接
      fullUrl += (fullUrl.indexOf('?') >= 0 ? '&' : '?') + s.slice(1);
    }
    body = undefined;
  } else if (opts.query) {
    // query 选项：非 GET 也把参数拼进查询串（服务端以 query 参数接收的 POST/DELETE）
    const s = qs(opts.query);
    if (s) fullUrl += (fullUrl.indexOf('?') >= 0 ? '&' : '?') + s.slice(1);
  }

  return new Promise((resolve, reject) => {
    wx.request({
      url: fullUrl,
      method,
      data: body,
      header: headers,
      timeout: opts.timeout || 20000,
      success(res) {
        if (opts.raw) {
          resolve({ statusCode: res.statusCode, data: res.data, header: res.header });
          return;
        }
        const sc = res.statusCode;
        let data = res.data;
        if (typeof data === 'string') {
          try { data = JSON.parse(data); } catch (e) { /* 保持原文 */ }
        }
        if (sc >= 200 && sc < 300) {
          resolve(data);
          return;
        }
        if (sc === 401) {
          // 会话失效：清本地凭据，跳登录页（登录页本身不触发）
          clearAuth();
          const pages = getCurrentPages();
          const cur = pages.length ? pages[pages.length - 1].route : '';
          if (cur !== 'pages/auth/auth') {
            wx.reLaunch({ url: '/pages/auth/auth' });
          }
          reject(new Error((data && data.detail) || '登录已过期，请重新登录'));
          return;
        }
        const detail = (data && data.detail) || ('请求失败（' + sc + '）');
        reject(new Error(typeof detail === 'string' ? detail : JSON.stringify(detail)));
      },
      fail(err) {
        reject(new Error('网络连接失败：' + ((err && err.errMsg) || '未知错误')));
      }
    });
  });
}

function get(path, data, extra) {
  return request(Object.assign({ path, data }, extra || {}));
}

function post(path, data, extra) {
  return request(Object.assign({ path, method: 'POST', data }, extra || {}));
}

function put(path, data, extra) {
  return request(Object.assign({ path, method: 'PUT', data }, extra || {}));
}

function del(path, data, extra) {
  return request(Object.assign({ path, method: 'DELETE', data }, extra || {}));
}

/**
 * 上传文件（multipart/form-data，字段名 file，对齐服务端 /api/media）。
 * @returns Promise<{id, mime, name, status}>
 */
function uploadMedia(filePath, onProgress) {
  return new Promise((resolve, reject) => {
    const token = getToken();
    const base = getBase();
    wx.uploadFile({
      url: base + '/api/media',
      filePath,
      name: 'file',
      header: {
        'Authorization': token ? 'Bearer ' + token : '',
        'X-Love-Space': '1'
      },
      success(res) {
        let data = res.data;
        if (typeof data === 'string') {
          try { data = JSON.parse(data); } catch (e) { /* keep */ }
        }
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolve(data);
        } else if (res.statusCode === 401) {
          clearAuth();
          wx.reLaunch({ url: '/pages/auth/auth' });
          reject(new Error('登录已过期，请重新登录'));
        } else {
          reject(new Error((data && data.detail) || ('上传失败（' + res.statusCode + '）')));
        }
      },
      fail(err) {
        reject(new Error('上传失败：' + ((err && err.errMsg) || '网络错误')));
      }
    });
  });
}

/**
 * 下载文件（图片/视频/音频）到本地临时路径。
 * wx.request 带 Authorization 头，落盘用 FileSystemManager。
 */
function downloadMedia(path, onProgress) {
  return new Promise((resolve, reject) => {
    const token = getToken();
    wx.downloadFile({
      url: url(path),
      header: {
        'Authorization': token ? 'Bearer ' + token : '',
        'X-Love-Space': '1'
      },
      success(res) {
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolve(res.tempFilePath);
        } else {
          reject(new Error('下载失败（' + res.statusCode + '）'));
        }
      },
      fail(err) {
        reject(new Error('下载失败：' + ((err && err.errMsg) || '网络错误')));
      }
    });
  });
}

function baseUrl() {
  return getBase();
}

function hasToken() {
  return !!getToken();
}

function hasBase() {
  return !!getBase();
}

module.exports = {
  getBase, setBase, getToken, setToken, clearAuth, url, qs, request,
  get, post, put, del, uploadMedia, downloadMedia, baseUrl, hasToken, hasBase
};
