'use strict';

/**
 * 媒体地址工具：小程序 <image>/<video>/<audio> 不能带 Authorization 头，
 * 所以需要登录的 /media/* 一律走 downloadMedia 落到本地临时文件再显示。
 * 这里做一层缓存：同一 mid 的临时路径复用，避免列表反复下载。
 */

const api = require('./api');

const cache = new Map(); // key → { path, at }
const pending = new Map(); // key → Promise
const TTL = 30 * 60 * 1000;

function cacheKey(path) {
  return path;
}

function peek(path) {
  const hit = cache.get(path);
  if (hit && Date.now() - hit.at < TTL) return hit.path;
  return '';
}

/**
 * 取本地临时路径（带缓存去重）。
 * @param {string} path 形如 /media/<mid>?preview=true
 */
function localPath(path) {
  const key = cacheKey(path);
  const hit = peek(key);
  if (hit) return Promise.resolve(hit);
  if (pending.has(key)) return pending.get(key);
  const p = api.downloadMedia(path).then(local => {
    cache.set(key, { path: local, at: Date.now() });
    pending.delete(key);
    return local;
  }).catch(err => {
    pending.delete(key);
    throw err;
  });
  pending.set(key, p);
  return p;
}

function previewPath(mid, role) {
  if (!mid) return '';
  return '/media/' + encodeURIComponent(mid) + '?preview=true' + (role ? '&role=' + encodeURIComponent(role) : '');
}

function originalPath(mid, download) {
  if (!mid) return '';
  return '/media/' + encodeURIComponent(mid) + (download ? '?download=true' : '');
}

function posterPath(mid) {
  if (!mid) return '';
  return '/media/' + encodeURIComponent(mid) + '?poster=true';
}

/**
 * 批量预取一组媒体路径（并行）。
 */
function prefetch(paths) {
  return Promise.all((paths || []).map(p => localPath(p).catch(() => '')));
}

module.exports = { localPath, previewPath, originalPath, posterPath, prefetch };
