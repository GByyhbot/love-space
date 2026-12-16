'use strict';

/**
 * 时间 / 文本形式化工具。服务端时间戳是秒（float），日期字段是 YYYY-MM-DD。
 */

function pad2(n) {
  return n < 10 ? '0' + n : '' + n;
}

/** 秒级时间戳 → 本地日期 YYYY-MM-DD */
function toDateStr(ts) {
  if (!ts) return '';
  const d = new Date(Number(ts) * 1000);
  if (isNaN(d.getTime())) return '';
  return d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
}

/** 今天 YYYY-MM-DD */
function today() {
  const d = new Date();
  return d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate());
}

/** 相对时间：刚刚 / x 分钟前 / x 小时前 / x 天前 / 日期 */
function relTime(ts) {
  if (!ts) return '';
  const sec = Number(ts);
  if (!isFinite(sec)) return '';
  const diff = Date.now() / 1000 - sec;
  if (diff < 60) return '刚刚';
  if (diff < 3600) return Math.floor(diff / 60) + ' 分钟前';
  if (diff < 86400) return Math.floor(diff / 3600) + ' 小时前';
  if (diff < 86400 * 7) return Math.floor(diff / 86400) + ' 天前';
  return toDateStr(sec);
}

/** 完整时间 YYYY-MM-DD HH:mm */
function fullTime(ts) {
  if (!ts) return '';
  const d = new Date(Number(ts) * 1000);
  if (isNaN(d.getTime())) return '';
  return toDateStr(ts) + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
}

/** 恋爱天数：since 日期到今天的含首尾天数 */
function daysTogether(since) {
  if (!since) return 0;
  const start = new Date(since + 'T00:00:00');
  if (isNaN(start.getTime())) return 0;
  const now = new Date(today() + 'T00:00:00');
  return Math.max(0, Math.round((now - start) / 86400000) + 1);
}

/** 下一个纪念日：明天、纪念日当天或过去若干天（跨年算下次） */
function nextAnniversary(dateStr) {
  if (!dateStr) return null;
  const parts = dateStr.split('-');
  if (parts.length < 3) return null;
  const now = new Date(today() + 'T00:00:00');
  let y = now.getFullYear();
  let target = new Date(y, Number(parts[1]) - 1, Number(parts[2]));
  if (target < now) target = new Date(y + 1, Number(parts[1]) - 1, Number(parts[2]));
  const days = Math.round((target - now) / 86400000);
  return { days, date: target.getFullYear() + '-' + pad2(target.getMonth() + 1) + '-' + pad2(target.getDate()), label: dateStr };
}

/** 数字保留两位小数 */
function fixed2(n) {
  const v = Number(n);
  return isFinite(v) ? v.toFixed(2) : '0.00';
}

/** 截断文本 */
function truncate(text, max) {
  const s = String(text || '');
  if (s.length <= max) return s;
  return s.slice(0, max) + '…';
}

module.exports = { pad2, toDateStr, today, relTime, fullTime, daysTogether, nextAnniversary, fixed2, truncate };
