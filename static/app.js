'use strict';

// SW 脚本地址带上本文件自己的 ?v=：Cloudflare 会把无参数的 /static/sw.js 缓存 4 小时，
// 不带版本时浏览器拿到的还是旧 worker，修复要等缓存过期才落地（2026-11-01 踩过——
// 旧 worker 把子页面导航写进了 '/' 缓存键，主站弱网回退时整页变成了图库）。
const SW_SRC = (document.currentScript && document.currentScript.src) || '';
const SW_VER = (SW_SRC.match(/[?&]v=(\d+)/) || [])[1] || '';

if ('serviceWorker' in navigator) {
 window.addEventListener('load', () => navigator.serviceWorker.register('/static/sw.js' + (SW_VER ? `?v=${SW_VER}` : ''),{scope:'/'}).then(async rootReg=>{
  const regs=await navigator.serviceWorker.getRegistrations();
  await Promise.all(regs.filter(reg=>reg!==rootReg&&reg.scope===new URL('/static/',location.origin).href).map(reg=>reg.unregister()));
 }).catch(() => {}));
}

const $ = (q, root = document) => root.querySelector(q);
const $$ = (q, root = document) => [...root.querySelectorAll(q)];
const esc = value => String(value ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const paths = {
 home:'M3 10 12 3l9 7M5 9v11h5v-6h4v6h5V9', heart:'M20.8 4.6a5.5 5.5 0 0 0-7.8 0L12 5.7l-1.1-1.1a5.5 5.5 0 0 0-7.8 7.8L12 21l8.8-8.6a5.5 5.5 0 0 0 0-7.8Z',
 photo:'M4 3h16a1 1 0 0 1 1 1v16a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1ZM3 16l6-6 6 6 3-3 3 3M16 7h.01',
 chat:'M21 11.5a8.5 8.5 0 0 1-8.5 8.5 10 10 0 0 1-4-.9L3 21l1.9-5.5a10 10 0 0 1-.9-4A8.5 8.5 0 0 1 12.5 3H13a8.5 8.5 0 0 1 8 8v.5Z',
 book:'M4 3h6a3 3 0 0 1 3 3v15a4 4 0 0 0-4-2H3V3h1Zm9 3a3 3 0 0 1 3-3h5v16h-4a4 4 0 0 0-4 2',
 plus:'M12 5v14M5 12h14', arrow:'m9 5 7 7-7 7', back:'m15 5-7 7 7 7', calendar:'M5 5h14a2 2 0 0 1 2 2v13H3V7a2 2 0 0 1 2-2ZM7 3v4M17 3v4M3 11h18M8 15h2M14 15h2',
 bell:'M18 8a6 6 0 0 0-12 0c0 7-3 7-3 9h18c0-2-3-2-3-9M10 21h4', lock:'M6 10V7a6 6 0 0 1 12 0v3M4 10h16v12H4V10Zm8 5v3',
 close:'m6 6 12 12M6 18 18 6', edit:'m16 3 5 5-12 12-6 1 1-6L16 3Zm-2 2 5 5', trash:'M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15M10 10v7M14 10v7',
 mic:'M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0V5ZM5 10v2a7 7 0 0 0 14 0v-2M12 19v3M8 22h8', send:'m22 2-7 20-4-9-9-4 20-7ZM11 13 22 2',
 star:'m12 3 3 6 7 1-5 5 1 7-6-3-6 3 1-7-5-5 7-1 3-6', gear:'M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8ZM9 3h6l1 3 3 1 2 5-2 5-3 1-1 3H9l-1-3-3-1-2-5 2-5 3-1 1-3', download:'M12 3v12m-5-5 5 5 5-5M4 16v5h16v-5', clock:'M12 8v5l3 2M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0Z', check:'m5 12 4 4L19 6',
 moon:'M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8Z', sun:'M12 4V2M12 22v-2M4 12H2M22 12h-2M5 5 4 4M20 20l-1-1M19 5l1-1M4 20l1-1M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8Z', info:'M12 22a10 10 0 1 0 0-20 10 10 0 0 0 0 20Zm0-6v-4m0-4h.01',
 play:'m8 5 12 7-12 7V5Z', pause:'M8 5h3v14H8V5Zm5 0h3v14h-3V5Z', music:'M9 18V6l10-2v12M9 18a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm10-2a3 3 0 1 1-6 0 3 3 0 0 1 6 0Z', image:'M4 4h16v16H4V4Zm2 12 4-4 3 3 2-2 3 3',
 chat:'M21 11.5a8.4 8.4 0 0 1-.9 3.8 8.5 8.5 0 0 1-7.6 4.7 8.4 8.4 0 0 1-3.8-.9L3 21l1.9-5.7a8.4 8.4 0 0 1-.9-3.8 8.5 8.5 0 0 1 4.7-7.6 8.4 8.4 0 0 1 3.8-.9h.5a8.48 8.48 0 0 1 8 8v.5Z',
 search:'M21 21l-4.35-4.35M10 18a8 8 0 1 1 0-16 8 8 0 0 1 0 16Z',
 grid:'M4 4h6v6H4V4Zm10 0h6v6h-6V4ZM4 14h6v6H4v-6Zm10 0h6v6h-6v-6Z',
 smile:'M12 21a9 9 0 1 0 0-18 9 9 0 0 0 0 18ZM9 10h.01M15 10h.01M8.5 15a4.6 4.6 0 0 0 7 0',
 camera:'M3 7h4l2-3h6l2 3h4v13H3V7Zm9 3a4 4 0 1 0 0 8 4 4 0 0 0 0-8Z',
 phone:'M6 3h3l2 5-2 2a12 12 0 0 0 5 5l2-2 5 2v3a2 2 0 0 1-2 2A17 17 0 0 1 4 5a2 2 0 0 1 2-2Z',
 location:'M12 21s7-6.2 7-11a7 7 0 1 0-14 0c0 4.8 7 11 7 11Zm0-8a3 3 0 1 0 0-6 3 3 0 0 0 0 6Z',
 gift:'M4 4h16v16H4V4Zm0 0 8 7 8-7M12 11v9',
 transfer:'M4 8h13l-3-3M20 16H7l3 3',
 film:'M3 5h18v14H3V5Zm7 3.2v7.6L16 12l-6-3.8Z',
 game:'M7 9h10a4 4 0 0 1 4 4v2a3 3 0 0 1-5 2l-1-1H9l-1 1a3 3 0 0 1-5-2v-2a4 4 0 0 1 4-4Zm0 3v3M5.5 12.5h3M16 12h.01M18 14h.01'
};
const icon = name => `<svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="${paths[name] || paths.heart}"/></svg>`;
const state = {page:'home', tab:'', me:null, records:[], photos:[], notices:[], channels:[], deliveries:[], webpush:null, nativePush:null, dashboard:null, weekly:null, weekOffset:0, periodDay:'', timelinePosts:[],timelineCursor:null,timelineHasMore:false,timelineSkeleton:false,timelineAutoLoaded:false,vtNext:false,stream:null, online:navigator.onLine, linkRoutes:null, linkProbing:false,
 /* 2.9.2/2.9.7 相册：按需请求的当前页照片与游标（按时间视图固定 taken 口径）*/
 albumPhotos:null, albumNextCursor:null, albumHasMore:false,
 albumTotal:0, albumLoading:false, mapPhotosBackup:null,
 unlockedAlbumScopes:{shared:false,personal:false}, albumLockStatus:null, albumCols:3,
 peerData:null, watchState:null};
let modalCleanup = null, focusReturn = null, refreshing = false;

function clearUserLocalData(userId) {
 if (!userId) return;
 const prefixes = [`composer:${userId}:`, `pending-chat:${userId}`, `chat-text:${userId}`, `stickers:${userId}`];
 for (const key of Object.keys(localStorage)) if (prefixes.some(prefix => key.startsWith(prefix))) localStorage.removeItem(key);
}
async function clearPrivateSession(userId) {
 if(songAudio){songAudio.pause();songReset();songAudio.removeAttribute('src');songAudio.load();}
 libraryPlayer.order=[];libraryPlayer.lyrics=false;libraryPlayer.mode=0;
 clearUserLocalData(userId);
 state.stream?.close(); state.stream=null;
 clearTimeout(state.sseTimer); clearTimeout(state.ntfyTimer);
 clearInterval(keepAliveTimer); keepAliveTimer=null;
 try { ntfyWs?.close(); } catch {}
 try {
  if (navigator.serviceWorker) {
   const reg=await navigator.serviceWorker.ready;
   (navigator.serviceWorker.controller||reg.active)?.postMessage({type:'CLEAR_PRIVATE_CACHE'});
  }
 } catch {}
 try {
  if (window.Capacitor?.isNativePlatform?.()) {
   const push=nativePushBridge();if(push?.clearTopic)await push.clearTopic();
   const bg=Capacitor.Plugins?.BackgroundMode;
   if (bg?.disable) await bg.disable();
  }
 } catch {}
 state.records=[]; state.photos=[]; state.notices=[]; state.channels=[]; state.deliveries=[];
 state.unlockedAlbumScopes={shared:false,personal:false};
 state.albumLockStatus=null;
 state.peerData=null;
 state.watchState=null;
 scrollByRoute.clear();
 if(typeof closeQuickDrawer==='function')closeQuickDrawer();
}

async function api(path, options = {}) {
 const timeoutMs = options.timeoutMs ?? 30000;
 const { timeoutMs: _unusedTimeout, ...fetchOpts } = options;
 const ownsController = !fetchOpts.signal && typeof AbortController !== 'undefined';
 const controller = ownsController ? new AbortController() : null;
 const timer = controller ? setTimeout(() => controller.abort(), timeoutMs) : null;
 try {
  const result = await fetch('/api' + path, {
   ...fetchOpts,
   signal: fetchOpts.signal || (controller ? controller.signal : undefined),
   headers: { 'Content-Type': 'application/json', 'X-Love-Space': '1', ...(fetchOpts.headers || {}) },
  });
  if (!result.ok) {
   let data; try {data = await result.json();} catch {data = {};}
   if (result.status === 401 && state.me) {const userId=state.me.user.id;state.me=null;await clearPrivateSession(userId);await boot();}
   throw new Error(typeof data.detail === 'string' ? data.detail : '请检查输入，稍后再试');
  }
  return result.json();
 } catch (e) {
  if (ownsController && e && e.name === 'AbortError') {
   throw new Error('请求超时，请检查网络后重试');
  }
  throw e;
 } finally {
  if (timer) clearTimeout(timer);
 }
}
const post = (path, data={}) => api(path,{method:'POST',body:JSON.stringify(data)});
const put = (path, data={}) => api(path,{method:'PUT',body:JSON.stringify(data)});
const del = path => api(path,{method:'DELETE'});
function toast(text) { const el=$('#toast'); el.textContent=text; el.classList.add('show'); clearTimeout(toast.timer); toast.timer=setTimeout(()=>el.classList.remove('show'),3500); }
const person = id => state.me?.users.find(u=>u.id===id) || {name:'亲爱的',id};
const avatar = (id, extra='') => {const u=person(id);return `<span class="avatar ${extra}">${u.avatar?`<img src="/media/${esc(u.avatar)}?preview=true" alt="${esc(u.name)}的头像">`:esc(u.name.slice(0,1))}</span>`;};
const dateLabel = timestamp => new Date(timestamp*1000).toLocaleString('zh-CN',{timeZone:state.me?.space.timezone || 'Asia/Shanghai',month:'long',day:'numeric',hour:'2-digit',minute:'2-digit'});
const today = () => new Intl.DateTimeFormat('sv-SE',{timeZone:state.me?.space.timezone || 'Asia/Shanghai',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
const daysBetween = (a,b) => Math.round((new Date(b+'T00:00:00Z')-new Date(a+'T00:00:00Z'))/86400000);
const kindLabel = {post:'时光动态',diary:'私密日记',draft:'草稿',surprise:'定时惊喜',anniversary:'纪念日',wish:'共同愿望',personal_wish:'个人心愿',mood:'每日心情',note:'留言板',question:'情侣问答',habit:'共同打卡',chat:'聊天',album:'相册',quest:'恋爱清单',ledger:'共同账本',period:'生理期',music:'音乐',trip:'双人旅记'};
/* 心情的六种表情：首页快捷记录和心情手记的完整表单共用同一份，选项别分叉 */
const MOOD_OPTIONS=[['☀️','☀️ 开心'],['🥰','🥰 想你'],['😌','😌 平静'],['✨','✨ 小确幸'],['☁️','☁️ 有点低落'],['🌧️','🌧️ 想要抱抱'],['🌱','🌱 充满期待'],['🌊','🌊 疲惫'],['😵','😵 压力大'],['🥱','🥱 无聊']];
const recordsOf = kind => state.records.filter(r=>r.kind===kind);
const uuid = () => crypto.randomUUID ? crypto.randomUUID() : ([1e7]+-1e3+-4e3+-8e3+-1e11).replace(/[018]/g,c=>(c^crypto.getRandomValues(new Uint8Array(1))[0]&15>>c/4).toString(16));

const DARK_KEY = 'love-dark-mode';
const FONT_KEY = 'love-font-scale';
/* 七套内置主题：`THEME_IDS` 是唯一白名单。renderShell 加 class、themeForm 出色卡、
   themeMeta 查名字都走这一份——别再在页面里散落写死 theme-rose/peach/lavender，
   以前就是那么漏的（新增主题时总有一处忘改，界面停在旧配色）。 */
const THEME_IDS = ['rose','peach','lemon','mint','sky','lavender','cocoa'];
const THEME_META = {
 rose:{name:'草莓牛奶',desc:'莓果粉，最经典的那一版',light:['#953753','#F7EBEF','#FAF8F9'],dark:['#DA8BA3','#4F2E38','#231B1D']},
 peach:{name:'蜜桃奶油',desc:'暖橘调，傍晚的光',light:['#975935','#F7EFEB','#FAF9F8'],dark:['#DCA789','#4F3A2E','#231E1B']},
 lemon:{name:'柠檬挞',desc:'一点酸甜的黄油色',light:['#936E2F','#F8F3EA','#FAF9F8'],dark:['#DFBE86','#4F432E','#23201B']},
 mint:{name:'薄荷气泡',desc:'清透的青绿',light:['#3A826D','#ECF6F3','#F8FAF9'],dark:['#91D4C0','#2E4F45','#1B2320']},
 sky:{name:'海盐汽水',desc:'安稳的雾蓝',light:['#396993','#EBF1F7','#F8F9FA'],dark:['#8CB5D9','#2E404F','#1B1F23']},
 lavender:{name:'香芋云朵',desc:'软软的薰衣草',light:['#644389','#F1ECF6','#F9F8FA'],dark:['#B094D1','#3D2E4F','#1E1B23']},
 cocoa:{name:'焦糖可可',desc:'低饱和的暖棕，安静耐看',light:['#7C5D50','#F4F0EE','#F9F9F8'],dark:['#C8AA9D','#4F382E','#231D1B']}
};
const CUSTOM_FALLBACK = '#9A6B5A';
/* 主题色卡上的三个色块：主色 / 柔和底 / 页面底。夜间取另一组——
   否则夜里打开选择器会看到七块惨白，跟实际效果完全对不上。 */
function themeMeta(id, customColor) {
 const dark = document.documentElement.classList.contains('dark');
 if (THEME_META[id]) {const m=THEME_META[id];return {id, name:m.name, desc:m.desc, swatch:dark?m.dark:m.light};}
 const c = /^#[0-9a-fA-F]{6}$/.test(customColor||'') ? customColor : CUSTOM_FALLBACK;
 return {id:'custom', name:'自定义', desc:'从你喜欢的颜色生成',
  swatch:[c, shade(c, dark?-0.72:0.9), dark?shade(c,-0.94):shade(c,0.96)]};
}
/* 字号：只改 html[data-fs]，CSS 那边换 --fs-scale 一个乘数，12 级刻度自动等比放大 */
function applyFontScale() {
 const pref = localStorage.getItem(FONT_KEY) || 'std';
 const root = document.documentElement;
 if (pref === 'large' || pref === 'xl') root.dataset.fs = pref; else delete root.dataset.fs;
}
/* 手机浏览器的地址栏 / APK 状态栏颜色跟着海岸手账顶部渐变走 */
function themeBgColor() {
 const top = getComputedStyle(document.documentElement).getPropertyValue('--canvas-top').trim();
 if (/^#[0-9a-fA-F]{6}$/.test(top)) return top;
 return document.documentElement.classList.contains('dark') ? '#30242f' : '#f7ded9';
}
function syncMetaThemeColor() {
 document.querySelector('meta[name="theme-color"]')?.setAttribute('content', themeBgColor());
}
// —— Android APK 状态栏适配 ——
// Capacitor 8：SystemBars 核心插件接管 edge-to-edge 与安全区（insetsHandling=css
// 会往页面注入 --safe-area-inset-* 变量），这里只负责把图标深浅告诉它。
// 浏览器/PWA 无 Capacitor，静默跳过。
const _SB=(window.Capacitor&&window.Capacitor.Plugins)?window.Capacitor.Plugins.SystemBars:null;
const _SBLegacy=(window.Capacitor&&window.Capacitor.Plugins)?window.Capacitor.Plugins.StatusBar:null;
/* 已下发的组合，避免切页/重渲染时反复调原生（renderShell 可能一分钟内跑几十次）。
   只在**确实成功**时才记，失败留着重试。 */
let _sbApplied='';
async function syncStatusBar(){
 const dark=document.documentElement.classList.contains('dark');
 /* 聊天页 + 照片壁纸：头部是黑色渐隐 scrim（深色），图标必须强制浅色才看得清——
    这是历史行为（原 syncStatusBarOverlay 的规则），不跟主题深浅走。
    其余页面跟随主题。 */
 const immersive=state.page==='messages'&&chatBgIsPhoto();
 const sig=immersive?'i':(dark?'d':'l');
 if(sig===_sbApplied)return;
 const style=immersive?'Dark':(dark?'Dark':'Light');
 let ok=false;
 try{ if(_SB){await _SB.setStyle({style});ok=true;} }catch{}
 /* 老包兜底：Capacitor 7 的 StatusBar 插件在 Android 15+ 只能切图标，
    底色本来就不归它管（edge-to-edge 下是透明的）。 */
 if(!ok&&_SBLegacy){ try{await _SBLegacy.setStyle({style});ok=true;}catch{} }
 if(ok)_sbApplied=sig;
}
/* APK 上让聊天页延伸到状态栏底下：其它页面内容不该被状态栏压住，所以只在
   「聊天页 + 照片壁纸」时才开 overlay，离开立刻恢复。浏览器/PWA 无此插件，自动跳过。 */
/* 2026-11-09：不再把内容铺到状态栏底下。
   改由系统让出状态栏 + 顶栏底栏不透明纯色（和微信/QQ 一致，见 style.css 末尾那段），
   状态栏颜色由 syncStatusBar() 跟着主题走。
   以前「聊天页 + 照片壁纸」会开 overlay 让壁纸延伸到状态栏后面，那套正是要靠
   --safe-top 手动补偿的来源，一并废掉。
   函数保留：renderShell 里有调用点，且从旧包（可能已开过 overlay）切回来时要负责关掉。 */
let _sbOverlay = false;
async function syncStatusBarOverlay(){
 if(!_SB || !_sbOverlay) return;
 _sbOverlay = false;
 await syncStatusBar();
}
function applyDarkMode() {
  const pref = localStorage.getItem(DARK_KEY) || 'auto';
  const dark = pref === 'on' || (pref === 'auto' && window.matchMedia('(prefers-color-scheme: dark)').matches);
  document.documentElement.classList.toggle('dark', dark);
  refreshCustomColor();
  syncMetaThemeColor();
  syncStatusBar();
}
window.matchMedia('(prefers-color-scheme: dark)').addEventListener?.('change', applyDarkMode);

function shade(hex, percent) {
  const n = parseInt(hex.slice(1), 16), f = percent < 0 ? 0 : 255, p = Math.abs(percent);
  const r = n >> 16, g = (n >> 8) & 255, b = n & 255;
  const mix = c => Math.round((f - c) * p) + c;
  return '#' + [mix(r), mix(g), mix(b)].map(v => v.toString(16).padStart(2, '0')).join('');
}
const luminance = hex => {const n=parseInt(hex.slice(1),16);return ((n>>16)*299+((n>>8)&255)*587+(n&255)*114)/1000/255;};
/* 十六进制 → "r,g,b"，写进 --primary-rgb 供 rgba(var(--primary-rgb), a) 用 */
const hexToRgb = hex => {const n=parseInt(hex.slice(1),16);return `${n>>16},${(n>>8)&255},${n&255}`;};
let currentCustom = null;
function refreshCustomColor(){ if(currentCustom) applyCustomColor(currentCustom.theme, currentCustom.color); }
function applyCustomColor(theme, color) {
  const root = document.documentElement;
  ['--primary', '--primary-dark', '--primary-rgb', '--soft', '--soft-strong', '--on-primary'].forEach(v => root.style.removeProperty(v));
  currentCustom = theme === 'custom' && /^#[0-9a-fA-F]{6}$/.test(color) ? {theme, color} : null;
  if (!currentCustom) return;
  const dark = root.classList.contains('dark');
  let primary = color;
  // 极浅或极深的自定义色派生出可读的按钮色，保证白字对比度
  const lum = luminance(color);
  if (lum > 0.82) primary = shade(color, -0.4);
  else if (lum < 0.14) primary = shade(color, 0.42);
  root.style.setProperty('--primary', primary);
  root.style.setProperty('--primary-rgb', hexToRgb(primary));
  root.style.setProperty('--primary-dark', shade(primary, -0.18));
  root.style.setProperty('--on-primary', luminance(primary) > 0.62 ? '#2b1520' : '#ffffff');
  if (dark) {
    // 夜间：柔和背景同步走深色，避免夜间出现浅色块
    root.style.setProperty('--soft', shade(primary, -0.74));
    root.style.setProperty('--soft-strong', shade(primary, -0.64));
  } else {
    root.style.setProperty('--soft', shade(primary, 0.9));
    root.style.setProperty('--soft-strong', shade(primary, 0.8));
  }
}
const button = (label,action,style='secondary',ico='',extra='') => `<button type="button" class="button ${style}" data-action="${action}" ${extra}>${ico?icon(ico):''}${label}</button>`;
/* 弹窗表单的通用收尾件：错误提示行 + 「取消 / 主按钮」一行。
   十几个弹窗（日记、经期、音乐、心愿、主题、搜片源…）都是同一个骨架，
   收敛成组件后调样式或改文案只需动这一处，不会再各写各的。 */
const formError = () => '<div class="form-error" role="alert"></div>';
const modalActions = (label='保存') => `<div class="form-actions">${button('取消','close-modal')}<button class="button primary" type="submit">${label}</button></div>`;
const empty = (title,description,action='',label='留下第一份回忆',compact=false) => `<div class="empty ${compact?'compact':''}"><div class="empty-icon">♡</div><h3>${esc(title)}</h3><p>${esc(description)}</p>${action?button(label,action,'soft','plus'):''}</div>`;
function heading(title,description,action='',label='写点什么',ico='plus',extra='') {return `<div class="page-heading"><div><h1>${esc(title)}</h1><p>${esc(description)}</p></div>${action?button(label,action,'primary',ico,extra):''}</div>`;}

async function boot() {
 try {
  applyDarkMode();
  const status = await api('/status');
  state.localVersion=status.version||'1.1.0';state.localBuild=status.build||'';state.appVersion={version:status.version||'1.1.0',build:status.build||''};state.apkLatest=String(status.apk_version||'').trim();state.apkUrl=status.apk_url||'';state.apkMirror=status.apk_mirror||'';state.apkUrlDirect=status.apk_url_direct||'';state.apkNotes=status.apk_notes||'';
  /* 原生 APK 版本（供关于页展示 + 应用内更新对比） */
  if(isNativeApp()){const nv=await detectAppVersion();if(nv!=='unknown')state.apkVersion=nv;}
  const invite = new URLSearchParams(location.search).get('invite');
  try {state.me = await api('/me');} catch {state.me=null;}
  if (!state.me) return renderAuth(status,invite);
  history.replaceState(null,'',location.pathname+location.hash);
  const parsedInit = parseHashRoute(location.hash);
  state.page = parsedInit.page;
  state.tab = parsedInit.tab;
  state.routeParam = parsedInit.param;
  if(state.page==='backups'&&!state.me.user.admin){
   state.page='settings';state.tab='';state.routeParam='';
   history.replaceState(null,'',location.pathname+'#settings');
  }
  await refreshData();
  await loadSpecial();
  /* 首屏进时光页：先画骨架屏再补数据。数据到达后 revealTimeline() 在骨架原地
     交叉换内容（骨架淡出 + 卡片错开浮现），不走整页重绘。 */
  let revealed=false;
  if(state.page==='timeline'&&state.timelinePosts.length===0){
   state.timelineSkeleton=true;renderShell();
   await loadTimeline(true);state.timelineSkeleton=false;
   if(state.page==='timeline'){revealTimeline();revealed=true;}
  }
  if(!revealed)renderShell();
  connectEvents(); connectNtfy(); syncNativePush(); startKeepAlive();
 } catch(e) {$('#app').innerHTML=empty('暂时无法连接空间',e.message,'reload','重新连接');}
}

function renderAuth(status, invite) {
 const mode = !status.initialized ? 'setup' : invite ? 'join' : 'login';
 $('#app').innerHTML=`<main class="auth-page"><section class="auth-card"><div class="auth-art"><div class="brand"><img src="/static/icon.svg" alt=""><div><strong>恋爱空间</strong><small>LOVE, EVERY DAY</small></div></div><h1>把平凡的小日子，<br>收藏成我们的故事。</h1><img class="garden" src="/static/garden.svg" alt="两只小兔子在温暖的小屋前相伴"><p>一屋 · 两人 · 三餐 · 四季<br>这里，装着我们所有的小美好。</p></div><form id="auth-form" class="auth-form"><h2>${mode==='setup'?'开启我们的小世界':mode==='join'?'赴一场两个人的约定':'好久不见，亲爱的'}</h2><p>${mode==='setup'?'先创建你的账号，再邀请另一半入住。':mode==='join'?'你的另一半正在这个小世界里等你。':'登录，继续书写属于你们的故事。'}</p>${mode!=='login'?'<label>你的昵称<input name="name" required maxlength="30" placeholder="希望 TA 怎么称呼你"></label>':''}<label>登录账号<input name="username" required minlength="3" maxlength="40" pattern="[a-zA-Z0-9_.@-]+" autocomplete="username" placeholder="英文、数字，至少 3 位"></label><label>密码<input name="password" type="password" required minlength="10" maxlength="128" autocomplete="${mode==='login'?'current-password':'new-password'}" placeholder="至少 10 个字符"></label>${mode==='setup'&&status.setup_token_required?'<label>初始化口令<input name="token" type="password" required placeholder="部署时设置的 SETUP_TOKEN"></label>':''}<div class="form-error" role="alert"></div><button class="button primary" type="submit">${mode==='login'?'回到我们的小世界':mode==='join'?'接受邀请，成为我们':'创建恋爱空间'} ${icon('arrow')}</button><div class="auth-foot">${icon('lock')} 私密记录 · 只属于彼此</div></form></section></main>`;
 $('#auth-form').onsubmit=async e=>{e.preventDefault();const form=e.currentTarget,b=$('button[type=submit]',form);b.disabled=true;try {const data=Object.fromEntries(new FormData(form));if(invite)data.token=invite;await post('/'+mode,data);await boot();}catch(err){$('.form-error',form).textContent=err.message;}finally{b.disabled=false;}};
}

async function allRecordPages(path, limit=1000) {
 const result=[];
 let cursor=null;
 while(true){
  const suffix=cursor?'&before='+cursor.created+'&before_id='+encodeURIComponent(cursor.id):'';
  const page=await api(path+'&limit='+limit+suffix);
  if(!Array.isArray(page))throw new Error('记录响应异常');
  result.push(...page);
  if(page.length<limit)return result;
  const last=page[page.length-1];
  if(!last.id||!(last.created>0)||(cursor&&(last.created>cursor.created||
     (last.created===cursor.created&&last.id>=cursor.id))))throw new Error('记录分页游标异常，请刷新重试');
  cursor=last;
 }
}

async function refreshData() {
 /* 首屏分两窗拉，别让聊天把别的记录挤掉：
    chat 是唯一会无限增长的类型（实测占 88%），却和纪念日/清单/账本抢同一个 limit 窗口，
    窗口一满，最早的纪念日就先消失。现在 chat 单独留最近 200 条（聊天页本来就只显示这么多），
    其他类型走独立的 1000 条窗口——它们都是人工添加，增长很慢。 */
 const [me,others,chats,photos,notices]=await Promise.all([
   api('/me'),
   allRecordPages('/records?kind='+Object.keys(kindLabel).join(',')+'&exclude=chat'),
   api('/records?kind=chat&limit=200'),
   api('/photos'),
   api('/notices'),
 ]);
 state.me=me;
 const byId=new Map(others.map(r=>[r.id,r]));
 for(const chat of chats)byId.set(chat.id,chat);
 state.records=[...byId.values()];
 state.photos=photos; state.notices=notices;
 syncNativePush();
}
async function loadTimeline(reset=false) {
 if(state.timelineLoading)return;
 state.timelineLoading=true;
 try {
  const f=state.filters||{},params=new URLSearchParams({kind:'post',limit:'61'});
  if(f.q)params.set('q',f.q);if(f.author)params.set('author',f.author);if(f.date)params.set('date',f.date);if(f.media)params.set('media_type',f.media);
  if(!reset&&state.timelineCursor){params.set('before',String(state.timelineCursor.created));params.set('before_id',state.timelineCursor.id);}
  const fetched=await api('/records?'+params.toString()),hasMore=fetched.length>60,page=fetched.slice(0,60);
  if(reset)state.timelinePosts=page;else state.timelinePosts.push(...page.filter(r=>!state.timelinePosts.some(x=>x.id===r.id)));
  const last=page.at(-1);state.timelineCursor=last?{created:last.created,id:last.id}:null;state.timelineHasMore=hasMore;
  const byId=new Map(state.records.filter(r=>r.kind!=='post').map(r=>[r.id,r]));for(const record of state.timelinePosts)byId.set(record.id,record);state.records=[...byId.values()];
 } finally {state.timelineLoading=false;}
}
/* ── App 3.9.2 路由解析与滚动位置记忆 ────────────────────────────── */
const KNOWN_PAGES = new Set(['home','timeline','albums','messages','together','personal','settings','notices','channels','backups','imports','importdetail','dashboard','weekly','figure','linkcheck','on-this-day','yearbook','memories','watch','profile']);
const NAV_ORDER = ['home','timeline','albums','together','personal'];
const TAB_TITLES = {home:'首页',timeline:'时光',albums:'相册',together:'我们',personal:'角落',messages:'私聊',settings:'设置',notices:'通知',channels:'通知渠道',backups:'备份与存储',imports:'聊天导入',importdetail:'记录详情',dashboard:'数据看板',weekly:'回忆周报',figure:'摆拍参考',linkcheck:'链路检测','on-this-day':'历史上的今天',yearbook:'年度回忆',memories:'我们的回忆',watch:'一起看',profile:'账号资料'};
const scrollByRoute = new Map();
let quickDrawerOpen = false;
function routeKey(page=state.page, tab=state.tab, param=state.routeParam||''){
 return [page||'home', tab||'', param||''].filter(Boolean).join('/');
}
function formatHashRoute(page, tab='', param=''){
 if(page==='home'&&!tab&&!param)return '#home';
 if(page==='together'&&tab==='peer-report'){
  if(!param||param==='today')return '#together/peer-report';
  return '#together/peer-report/'+param;
 }
 if(page==='together'&&tab==='trips'&&param)return '#together/trips/'+encodeURIComponent(param);
 if(page==='albums'&&tab==='map')return '#albums/map'+(param?'?trips=1':'');
 if(page==='settings'&&tab==='peer-share'&&param)return '#settings/peer-share/'+param;
 return '#'+[page,tab,param].filter(Boolean).join('/');
}
function parseHashRoute(rawHash){
 const clean=String(rawHash||'').replace(/^#/,'').trim();
 if(!clean)return {page:'home',tab:'',param:''};
 const [pathPart,queryPart='']=clean.split('?');
 const qs=new URLSearchParams(queryPart);
 const segs=pathPart.split('/').filter(Boolean);
 const p0=segs[0]||'home', p1=segs[1]||'', p2=segs[2]||'';
 if(p0==='album'&&p1==='map')return {page:'albums',tab:'map',param:qs.get('trips')==='1'?'trips':''};
 if(p0==='albums'&&p1==='map')return {page:'albums',tab:'map',param:qs.get('trips')==='1'?'trips':''};
 if(p0==='together'&&p1==='dashboard')return {page:'dashboard',tab:'',param:''};
 if(p0==='together'&&p1==='weekly')return {page:'weekly',tab:'',param:''};
 if(p0==='together'&&p1==='peer-report')return {page:'together',tab:'peer-report',param:p2||'today'};
 if(p0==='together'&&p1==='trips')return {page:'together',tab:'trips',param:p2?decodeURIComponent(p2):''};
 if(p0==='settings'&&p1==='peer-share')return {page:'together',tab:'peer-report',param:p2||'settings'};
 if(p0==='watch')return {page:'watch',tab:p1||'room',param:p2||''};
 if(p0==='memories')return {page:'memories',tab:p1||'list',param:p2||''};
 if(p0==='period')return {page:'together',tab:p1==='analysis'?'period-analysis':'period',param:''};
 if(p0==='personal'&&p1==='wish-form')return {page:'personal',tab:'personal-wish',param:'new'};
 if(p0==='personal'&&p1==='wish-unlock')return {page:'personal',tab:'personal-wish',param:p2||''};
 if(!KNOWN_PAGES.has(p0))return {page:'home',tab:'',param:''};
 return {page:p0,tab:p1,param:p2};
}
function quickDrawerActions(){
 return [
  ['post',' 发动态 ','tone-rose','edit'],
  ['photo',' 传照片 ','tone-sky','photo'],
  ['mood',' 记心情 ','tone-amber','smile'],
  ['diary',' 写日记 ','tone-indigo','book'],
  ['surprise',' 留惊喜 ','tone-purple','gift'],
  ['ledger',' 记一笔 ','tone-emerald','transfer'],
 ];
}
function composerGridHtml(){
 return `<div class="composer-grid">${quickDrawerActions().map(([actId,lbl,tone,ico])=>`<button type="button" class="composer-tile" data-action="quick-pick" data-id="${actId}"><span class="composer-tile-badge ${tone}">${icon(ico)}</span><span>${lbl.trim()}</span></button>`).join('')}</div>`;
}
function setQuickDrawer(open){
 quickDrawerOpen=!!open;
 const sb=$('.sidebar'),scrim=$('#composer-scrim');
 if(sb)sb.classList.toggle('drawer-open',quickDrawerOpen);
 if(scrim)scrim.classList.toggle('open',quickDrawerOpen);
}
function openQuickDrawer(){
 if(matchMedia('(min-width:641px)').matches){
  openModal('记录此刻',`<div class="quick-compose-modal">${composerGridHtml()}</div>`);
  return;
 }
 setQuickDrawer(true);
}
function closeQuickDrawer(){setQuickDrawer(false);}
function onQuickDrawerPick(kind){
 closeQuickDrawer();
 if($('.quick-compose-modal'))closeModal();
 if(kind==='post')return composer('post');
 if(kind==='photo')return composer('post',null,{album:state.album||''});
 if(kind==='mood')return quickMoodForm();
 if(kind==='diary')return composer('diary');
 if(kind==='surprise')return composer('surprise');
 if(kind==='ledger')return navigate('together','ledger');
}
function isToolsSub(){
 if(state.page==='figure'||['dashboard','weekly','settings','channels','backups','linkcheck','on-this-day','yearbook','memories','watch','profile'].includes(state.page))return true;
 if(state.page==='together'&&!!state.tab)return true;
 if(state.page==='albums'&&state.tab==='map')return true;
 if(state.page==='settings'&&!!state.tab)return true;
 return false;
}
function currentTitleText(){
 if(state.page==='together'&&state.tab==='peer-report')return '报备中心';
 if(state.page==='together'&&state.tab==='trips')return state.routeParam?'旅记详情':'双人旅记';
 if(state.page==='together'&&state.tab==='period')return '生理期';
 if(state.page==='together'&&state.tab==='period-analysis')return '周期分析';
 if(state.page==='together'&&state.tab==='ledger')return '共同账本';
 if(state.page==='together'&&state.tab==='music')return '音乐';
 if(state.page==='albums'&&state.tab==='map')return '照片地图';
 if(state.page==='watch'&&state.tab==='browse')return '选片源';
 if(state.page==='watch'&&state.tab==='plugins')return '来源管理';
 if(state.page==='memories'&&state.tab==='stories')return '回忆故事';
 if(state.page==='memories'&&state.tab==='annual')return '年度回忆';
 return TAB_TITLES[state.page]||'恋爱空间';
}
function syncTopbarTitle(){
 const pill=$('.topbar-title-pill');
 if(!pill)return;
 pill.textContent=currentTitleText();
 const scrolled=(window.scrollY||0)>28;
 pill.classList.toggle('visible',scrolled);
}
function wireDockGestures(sidebar){
 if(!sidebar||sidebar.dataset.dockGestures)return;
 sidebar.dataset.dockGestures='1';
 let sy=0,dy=0,tracking=false;
 sidebar.addEventListener('touchstart',e=>{
  if(!matchMedia('(max-width:640px)').matches)return;
  if(e.touches.length!==1)return;
  tracking=true;sy=e.touches[0].clientY;dy=0;
 },{passive:true});
 sidebar.addEventListener('touchmove',e=>{
  if(!tracking)return;
  dy=e.touches[0].clientY-sy;
 },{passive:true});
 sidebar.addEventListener('touchend',()=>{
  if(!tracking)return;tracking=false;
  if(!quickDrawerOpen&&dy<=-44)setQuickDrawer(true);
  else if(quickDrawerOpen&&dy>=44)setQuickDrawer(false);
 },{passive:true});
}
function syncShellChrome(){
 const shell=$('#app .shell');
 if(!shell)return;
 const isDark=document.documentElement.classList.contains('dark');
 const navActive=NAV_ORDER.includes(state.page)?state.page:(['settings','channels','backups','notices','imports','importdetail','linkcheck','dashboard','weekly','figure','watch','memories'].includes(state.page)?'together':(state.page==='on-this-day'||state.page==='yearbook'?'home':(state.page==='profile'?'personal':'home')));
 shell.classList.toggle('chat-full',state.page==='messages');
 shell.classList.toggle('figure-full',state.page==='figure');
 const toolsSub=isToolsSub();
 shell.classList.toggle('cal-full',state.page==='together'&&state.tab==='calendar');
 $$('.nav button[data-nav]',shell).forEach(b=>{
  const on=b.dataset.nav===navActive;
  b.classList.toggle('active',on);
  if(on)b.setAttribute('aria-current','page');else b.removeAttribute('aria-current');
 });
 const topbar=$('.topbar',shell);
 if(topbar){
  topbar.classList.toggle('has-back',toolsSub);
  const backBtn=$('.topbar-back',topbar);
  if(toolsSub&&!backBtn){
   const b=document.createElement('button');
   b.type='button';b.className='nav-back topbar-back';b.dataset.action='tools-back';b.setAttribute('aria-label','返回');b.innerHTML=icon('back');
   const left=$('.topbar-left',topbar);if(left)left.prepend(b);else topbar.prepend(b);
  }else if(!toolsSub&&backBtn){backBtn.remove();}
  const dt=$('.desktop-date',topbar);
  if(dt)dt.textContent=new Date().toLocaleDateString('zh-CN',{timeZone:state.me.space.timezone,month:'long',day:'numeric',weekday:'long'})+' · 今天也要好好相爱';
  const dk=$('#dark-toggle',topbar);
  if(dk)dk.innerHTML=icon(isDark?'sun':'moon');
  const chatBtn=$('button[data-nav="messages"]',topbar);
  if(chatBtn){
   const cnt=state.me.chat_unread&&state.page!=='messages'?state.me.chat_unread:0;
   const oldB=$('.badge',chatBtn);
   if(cnt){const txt=cnt>99?'99+':String(cnt);if(oldB)oldB.textContent=txt;else chatBtn.insertAdjacentHTML('beforeend',`<span class="badge">${txt}</span>`);}
   else oldB?.remove();
  }
  const noticeBtn=$('button[data-nav="notices"]',topbar);
  if(noticeBtn){
   const cnt=state.me.unread||0;
   const oldB=$('.badge',noticeBtn);
   if(cnt){const txt=cnt>99?'99+':String(cnt);if(oldB)oldB.textContent=txt;else noticeBtn.insertAdjacentHTML('beforeend',`<span class="badge">${txt}</span>`);}
   else oldB?.remove();
  }
  const profBtn=$('.profile-btn',shell);
  if(profBtn){const strong=$('strong',profBtn);if(strong)strong.textContent=state.me.user.name;}
 }
 let off=$('.offline-banner',shell);
 const main=$('.main',shell);
 if(!state.online&&!off&&main){
  off=document.createElement('div');off.className='offline-banner';off.textContent='网络暂时断开，正在等待重连。未发送的文字会为你保留。';
  const pageEl=$('#page',main);main.insertBefore(off,pageEl);
 }else if(state.online&&off){off.remove();}
 syncTopbarTitle();
}
function renderShell() {
 if (state.page==='figure' && $('#app .figure-page')) return;
 const keepScroll=window.scrollY||0;
 const themeNow=THEME_IDS.includes(state.me.space.theme)?state.me.space.theme:(state.me.space.theme==='custom'?'custom':'rose'),root=document.documentElement;
 ['reduced-motion','theme-custom',...THEME_IDS.map(id=>'theme-'+id)].forEach(c=>root.classList.remove(c));
 root.classList.add('theme-'+themeNow);
 if(!state.me.space.motion)root.classList.add('reduced-motion');
 applyFontScale();
 document.body.className=state.page==='messages'?('chat-full'+(chatBgIsPhoto()?' chat-immersive':'')):(state.page==='together'&&state.tab==='calendar'?'cal-full':(state.page==='figure'?'figure-full':''));
 document.body.classList.toggle('peer-hub-active',state.page==='together'&&state.tab==='peer-report');
 if(parseFloat(document.documentElement.style.getPropertyValue('--kb-h'))>90)document.body.classList.add('kb-open');
 applyCustomColor(state.me.space.theme,state.me.space.custom_color);
 syncMetaThemeColor();

 // 复用已挂载主壳，避免切页/SSE 时整壳销毁重建
 let shell=$('#app .shell');
 if(!shell){
  const navs=[['home','home','首页'],['timeline','book','时光'],['albums','photo','相册'],['together','heart','我们'],['personal','lock','角落']];
  const navHtml=navs.map(([id,ico,label])=>`<button type="button" data-nav="${id}">${icon(ico)}<span>${label}</span></button>`).join('')+`<button type="button" class="nav-compose-desktop" data-action="quick-drawer" aria-label="记录此刻">${icon('plus')}<span>记录此刻</span></button>`;
  $('#app').innerHTML=`<div class="shell-edge-top" aria-hidden="true"></div><div class="shell-edge-bottom" aria-hidden="true"></div><div class="composer-scrim" id="composer-scrim" data-action="quick-drawer-close" aria-hidden="true"></div><div class="shell"><aside class="sidebar"><div class="brand"><img src="/static/icon.svg" alt=""><div><strong>恋爱空间</strong><small>LOVE, EVERY DAY</small></div></div><div class="composer-drawer" id="composer-drawer" aria-label="记录此刻">${composerGridHtml()}</div><button type="button" class="dock-handle-row" data-action="quick-drawer-toggle" aria-label="展开或收起记录此刻"><span class="dock-handle-bar" aria-hidden="true"></span></button><nav class="nav" aria-label="主要导航"><span class="nav-pill" aria-hidden="true"><i></i></span>${navHtml}</nav><div class="sidebar-bottom"><div class="little-note"><span>❀</span><br>把喜欢，写进每一天。<br>little things, lasting love</div><button type="button" class="profile-btn" data-nav="profile">${avatar(state.me.user.id)}<div><strong>${esc(state.me.user.name)}</strong><small>账号资料 ${icon('arrow')}</small></div></button></div></aside><main class="main"><header class="topbar"><div class="topbar-left"><span class="topbar-title-pill" aria-live="polite"></span><span class="desktop-date"></span></div><div class="topbar-right"><span class="pill">${icon('lock')} 双人私密空间</span><div class="topbar-right-capsule"><button type="button" class="icon-btn" id="dark-toggle" data-action="toggle-dark" aria-label="切换深浅色">${icon('moon')}</button><button type="button" class="icon-btn" data-action="open-search" aria-label="搜索">${icon('search')}</button><button type="button" class="icon-btn" data-nav="notices" aria-label="通知">${icon('bell')}</button><button type="button" class="icon-btn" data-nav="messages" aria-label="私聊">${icon('chat')}</button><button type="button" class="icon-btn" data-nav="settings" aria-label="设置">${icon('gear')}</button><details class="more-menu account-menu"><summary class="mobile-profile" aria-label="打开账号菜单" title="账号菜单">${avatar(state.me.user.id)}</summary><div class="menu-pop account-popover"><div class="account-menu-heading"><strong>${esc(state.me.user.name)}</strong><small>我的账号</small></div><button type="button" data-nav="profile">${icon('edit')} 账号资料</button><button type="button" data-nav="personal">${icon('lock')} 个人小角落</button><button type="button" data-nav="settings">${icon('gear')} 设置</button><button type="button" data-action="logout" class="danger account-logout">${icon('arrow')} 退出登录</button></div></details></div></div></header><div id="page"></div><p class="footer-note">♡ 有你在，平凡的日子也闪闪发光。</p></main></div>`;
  wireDockGestures($('#app .sidebar'));
  if(!window.__titleScrollBound){
   window.__titleScrollBound=true;
   window.addEventListener('scroll',()=>syncTopbarTitle(),{passive:true});
  }
 }
 syncShellChrome();
 renderPage();
 navPillSync(false);
 requestAnimationFrame(()=>navPillSync(false));
 if(keepScroll>0&&!state._restoreScrollPending)window.scrollTo({top:keepScroll});
 syncStatusBar();
}

function renderPage() {
 const pages={home:homePage,timeline:timelinePage,albums:albumsPage,messages:messagesPage,together:togetherPage,personal:personalPage,settings:settingsPage,notices:noticesPage,channels:channelsPage,backups:backupsPage,imports:importsPage,importdetail:importDetailPage,dashboard:dashboardPage,weekly:weeklyPage,figure:figurePage,linkcheck:linkCheckPage,'on-this-day':typeof onThisDayPage==='function'?onThisDayPage:homePage,yearbook:typeof yearbookPage==='function'?yearbookPage:homePage,memories:typeof memoriesPage==='function'?memoriesPage:homePage,watch:typeof watchPage==='function'?watchPage:homePage,profile:typeof profilePage==='function'?profilePage:settingsPage};
 $('#page').innerHTML=(pages[state.page] || homePage)();
 /* 重绘会把 #chat-fn 整个换掉：动画状态（rAF、--fn-h、body.fn-open）必须一起清，
    否则残留的 rAF 会继续往新节点写高度，body 上还会挂着 fn-open（⊕ 变成 ✕）。 */
 fnStop();fnReset();
 /* 消息区高度监听统一在这里挂/换：不在聊天页时它自己 disconnect 掉，不留野观察者 */
 watchChatLog();
 if(state.page==='timeline')paintTimelineExtras();
 if(state.page==='albums'){
  setupBlurUp();setupAlbumScroll();
  if((state.albumView==='map'||state.tab==='map')&&window.PhotoMap&&!isAlbumLocked(state.album||'')){
   PhotoMap.open(state.album||'',state.routeParam==='trips'||!!state.mapShowTrips);
  }
 }
 if(state.page==='together'&&state.tab==='peer-report'&&typeof bindPeerPage==='function')bindPeerPage();
 if(state.page==='together'&&state.tab==='trips'&&typeof bindTripPage==='function')bindTripPage();
 if(state.page==='watch'&&typeof bindWatchPage==='function')bindWatchPage();
 if(state.page==='messages') {
  const ta=$('#chat-text');
  ta.value=localStorage.getItem('chat-text:'+state.me.user.id)||'';
  syncCompose();scrollChat();
  /* 🔴 这里**不再**给 ta 绑 focus：全局 focusin 委托（下方）已经覆盖同一件事，
     两路同帧各触发一次 fnHandoff() 是纯粹的重复（面板会被连推两次）。
     委托的另一个好处是输入栏重绘后不用重新绑——节点是新的，直绑的监听器随之丢失。
     也**不要**在这里补 setTimeout(...ta.scrollIntoView)：那句与真实键盘时长无关
     （写死 300ms），而且 scrollIntoView 作用在页面滚动容器上，会把整个聊天面板滚一下。
     键盘避让已经由 --kb-h / 视口收缩负责，它只会多出一个位移源。 */
  $('#chat-file')?.addEventListener('change',e=>{const fs=[...e.target.files];e.target.value='';sendChatFiles(fs);});
  $('#chat-shot')?.addEventListener('change',e=>{const fs=[...e.target.files];e.target.value='';sendChatFiles(fs);});
  applyWallpaper();
  /* 刚发出的那条消息：挂在节点上弹一下（气泡 spring 放大），一发一收不重播 */
  const jid=state.justSent;state.justSent=null;
  if(jid){const row=document.getElementById('msg-'+jid);if(row)row.classList.add('just-sent');}
 }
 if(state.page==='importdetail') initImportLog();
 syncStatusBarOverlay();
  if(state.page==='on-this-day'){const di=$('#otd-date-input');if(di)di.onchange=async()=>{state.otdDate=(di.value||'').slice(5)||today().slice(5);await loadSpecial();renderPage();};}
  if(state.page==='home'){measureHero();loadOnThisDay();loadYearbook();if(typeof loadPeerHome==='function')loadPeerHome();}
  if(state.page==='together'&&state.tab==='calendar') loadCalendar();
  /* 自定义清单表单：questPage 渲染后单独绑定 submit（不走 data-action 代理） */
  if(state.page==='together'&&state.tab==='quest'){const qf=$('#quest-custom-form');if(qf&&!qf.dataset.bound){qf.dataset.bound='1';qf.onsubmit=async e=>{e.preventDefault();const input=$('#quest-custom-input');const title=input.value.trim();if(!title)return;try{await post('/records',{kind:'quest',body:{title,category:'自定义',done:false},client_id:uuid()});input.value='';await refresh();toast('已加入清单');}catch(err){toast(err.message);}};}}
}
/* state.me 还没到时不要渲染：boot() 是异步的，用户在首屏加载完之前点导航（或 hashchange 抢跑）
   会让 renderShell 读到 null.space 抛 TypeError，被 catch 成一条吓人的报错提示。
   直接返回即可——boot() 结束时会按 location.hash 渲染到正确的页面。 */
/* 本次会话里由 navigate() 往历史栈压过几条。用来判断"现在能不能后退"：
   直接从深链进来（#timeline）时 history 里没有上一页，这时候 history.back()
   会把整个 App 关掉，必须回落到 navigate。 */
let navDepth=0;
/* 页面级 View Transition：复用看图器的基建（startViewTransition 已有 vtOk 判能力），
   只包导航本身。旧页轻退、新页从下方 10px 淡进（CSS 挂 html.vt-page 生效）。
   SSE/refresh 的重绘不经过这里，不会被误快照；聊天页/摆拍页（iframe）不转场。 */
/* 底部导航水滴胶囊（sw 294）：双弹簧分别驱动左右边缘——移动方向的前沿
   用快弹簧（带 ≤8% 过冲）先到，后沿晚 60ms 用慢弹簧跟上，途中自然拉长；
   拉长时内层高度压扁到 75% 再回，像水滴被拉开；新选中的图标先缩到 0.72 再弹回。
   只在手机底部导航生效（桌面侧栏 display:none），SSE 重绘时瞬移不播动画。 */
function navPillSync(animate,oldRect){
 const nav=$('.nav'),pill=$('.nav-pill');
 if(!nav||!pill)return;
 const btn=nav.querySelector('.nav button.active');
 if(!btn||!btn.offsetWidth){pill.classList.remove('on');return;}
 pill.classList.add('on');
 const x=btn.offsetLeft,w=btn.offsetWidth,top=btn.offsetTop,h=btn.offsetHeight;
 const put=()=>{pill.style.width=w+'px';pill.style.height=h+'px';pill.style.top=top+'px';pill.style.transform=`translate3d(${x}px,0,0)`;};
 if(!animate||!oldRect){
  pill.style.transition='none';put();void pill.offsetWidth;pill.style.transition='';
  return;
 }
 const navR=nav.getBoundingClientRect();
 const oldX=oldRect.left-navR.left,oldW=oldRect.width;
 const dirRight=x>=oldX;
 pill.style.transition='none';pill.style.width=oldW+'px';pill.style.transform=`translate3d(${oldX}px,0,0)`;pill.style.top=top+'px';pill.style.height=h+'px';void pill.offsetWidth;
 /* 前沿快弹簧先到、后沿慢弹簧晚 60ms 跟上：向右时前沿是右缘（width 快），向左时是左缘（transform 快） */
 pill.style.transition=dirRight
  ?'width .36s var(--ease-spring),transform .46s cubic-bezier(.45,.05,.35,1) .06s'
  :'transform .36s var(--ease-spring),width .46s cubic-bezier(.45,.05,.35,1) .06s';
 put();
 const inner=pill.firstElementChild;
 if(inner){inner.style.animation='none';void inner.offsetWidth;inner.style.animation='pill-squash .42s var(--ease-out)';}
 const ic=btn.querySelector('.icon');
 if(ic){ic.style.animation='none';void ic.offsetWidth;ic.style.animation='nav-icon-pop .38s var(--ease-spring)';}
}
let shellTransitionId=0;
function renderShellVT(){
 const id=++shellTransitionId;
 const doc=document.documentElement;
 const clear=()=>doc.classList.remove('vt-page','vt-from-left','vt-from-right');
 clear();
 const ok=state.vtNext&&typeof document.startViewTransition==='function'
  &&!doc.classList.contains('reduced-motion')&&!matchMedia('(prefers-reduced-motion: reduce)').matches;
 state.vtNext=false;
 if(!ok){renderShell();window.scrollTo({top:0});navPillSync(false);return;}
 /* 水滴胶囊从旧位置流向新位置：先记下旧矩形，新 DOM 就位后沿方向播放 */
 const oldPill=(()=>{const pl=$('.nav-pill');if(!pl||!pl.classList.contains('on'))return null;
  const r=pl.getBoundingClientRect();return{left:r.left,width:r.width};})();
 doc.classList.add('vt-page');if(state.vtDir)doc.classList.add(state.vtDir);
 const vt=document.startViewTransition(()=>{
  if(id!==shellTransitionId)return;
  renderShell();
  window.scrollTo({top:0});
  requestAnimationFrame(()=>{if(id===shellTransitionId)navPillSync(true,oldPill);});
 });
 // 快速切页会取消尚未就绪的动画；只允许最新转场清理方向。
 vt.ready.catch(()=>{});
 const finish=()=>{if(id===shellTransitionId)clear();};
 vt.finished.then(finish,finish);
}
async function navigate(page,tab='',param='',opts={}) {
 if(!state.me)return;
 closeQuickDrawer();
 // 管理员权限前端守卫：非 admin 直达 #backups 重定向回 #settings，不发敏感请求
 if(page==='backups'&&!state.me.user.admin){
  page='settings';tab='';param='';
  toast('仅空间管理员可查看备份与存储');
 }
 const prevPage=state.page,prevTab=state.tab,prevParam=state.routeParam||'';
 const prevKey=routeKey(prevPage,prevTab,prevParam);
 if(prevPage!=='messages')scrollByRoute.set(prevKey,window.scrollY||0);
 if(page!=='messages')state.chatReturn={page,tab,param};
 if(page==='messages'&&state.me){
  state.me.chat_unread=0;
  post('/notices/read?event=chat').catch(()=>{});
  if(document.activeElement&&document.activeElement.blur)document.activeElement.blur();
 }
 state.page=page;state.tab=tab;state.routeParam=param||'';
 const nextKey=routeKey(page,tab,param);
 const restoreTarget=(opts.restoreScroll||(!opts.resetScroll&&NAV_ORDER.includes(page)&&!tab))?(scrollByRoute.get(nextKey)||0):0;
 state._restoreScrollPending=restoreTarget>0;
 state.vtNext=prevPage!==page&&prevPage!=='messages'&&page!=='messages'&&prevPage!=='figure'&&page!=='figure';
 const di=NAV_ORDER.indexOf(page),pi=NAV_ORDER.indexOf(prevPage);
 state.vtDir=(di>=0&&pi>=0&&di!==pi)?(di>pi?'vt-from-right':'vt-from-left'):'';
 const targetHash=formatHashRoute(page,tab,param);
 if(!opts.fromHash&&location.hash!==targetHash){location.hash=targetHash;navDepth++;}
 try{
  if(page==='timeline'&&state.timelinePosts.length===0){
   state.timelineSkeleton=true;renderShellVT();
   await loadTimeline(true);state.timelineSkeleton=false;
   if(state.page==='timeline'&&routeKey()===nextKey){revealTimeline();window.scrollTo({top:restoreTarget});state._restoreScrollPending=false;}
   return;
  }
  if(page==='timeline')await loadTimeline(true);
  await loadSpecial();
  renderShellVT();
  if(restoreTarget>0){requestAnimationFrame(()=>{window.scrollTo({top:restoreTarget});state._restoreScrollPending=false;});}
  else{state._restoreScrollPending=false;}
 }catch(e){state._restoreScrollPending=false;toast(e.message);}
}
/* 返回上一页：走浏览器后退，**不要**再 push 一条新的 hash。
   以前聊天里「返回」写的是 navigate('messages')，等于在历史里又压了一条 #messages，
   于是栈变成 [ #home, #messages, #messages ]——安卓实体返回键每按一次就在这两个界面
   之间来回跳，怎么都退不回首页。现在三处"返回"统一走这里。
   万一历史里确实没有上一页（深链直进），history.back() 什么也不会发生，
   220ms 后按 fallback 兜底；真没有上一页时 back() 还可能把整个 App 退掉，
   所以先用 navDepth/history.length 挡一层。 */
function goBack(fallback='home',tab='',param=''){
 const ok=navDepth>0&&history.length>1;
 if(!ok)return navigate(fallback,tab,param,{restoreScroll:true});
 const before=location.hash;
 history.back();navDepth--;
 setTimeout(()=>{if(location.hash===before)navigate(fallback,tab,param,{restoreScroll:true});},220);
}
/* 摆拍参考：整页一屏（body/shell 加 figure-full 修饰类），iframe 直接吃掉标题以下的
   全部空间——不再套 .card 的边框/圆角/内边距，下方不留白。 */
function figurePage() {
  return `<div class="figure-page">
    <div class="page-heading">
      <div><h1>情侣摆拍参考</h1><p>照着下面的姿势参考，拍一张属于你们的照片。</p></div>
      <a class="link-btn figure-open" href="/pose-gallery/poses" target="_blank" rel="noopener">新标签打开 ${icon('arrow')}</a>
    </div>
    <div class="figure-frame">
      <iframe class="figure-iframe" src="/pose-gallery/poses" title="情侣姿势参考" loading="lazy" referrerpolicy="no-referrer"></iframe>
    </div>
  </div>`;
}

async function loadSpecial(){
 if(state.page==='channels'){
  [state.channels,state.deliveries,state.webpush]=await Promise.all([api('/channels'),api('/deliveries'),api('/webpush')]);
  state.webpush.local=false;
  if(browserPushSupported()&&!isNativeApp()){try{state.webpush.local=Boolean(await (await navigator.serviceWorker.ready).pushManager.getSubscription());}catch{}}
  if(isNativeApp()){try{const push=nativePushBridge();state.nativePush=push?.status?await push.status():{available:false,error:'原生提醒插件不可用'};}catch{state.nativePush={available:false};}}
 }
 // 设置页只要一行摘要；非管理员 /api/storage 会 403，所以只在 admin 时才请求。
 // 备份页那一路已经拉完整数据，这里命中缓存就够了。
 if(state.page==='settings'&&state.me.user.admin){try{state.storage=await api('/storage');}catch{state.storage=null;}}
 // 非管理员直接改 hash 进备份页时直接拦截，零敏感请求
 if(state.page==='backups'&&state.me.user.admin){try{state.backups=await api('/backups');}catch{state.backups=[];}try{state.storage=await api('/storage');}catch{state.storage=null;}}
 if(state.page==='personal'&&state.tab==='trash')state.trash=await api('/records?trash=true&kind='+Object.keys(kindLabel).join(','));
 if(state.page==='imports'||state.page==='importdetail')state.imports=await api('/imports');
 if(state.page==='dashboard')state.dashboard=await api('/dashboard');
 if(state.page==='weekly')state.weekly=await api('/weekly?offset='+(state.weekOffset||0));
 if(state.page==='on-this-day'){try{state.otdData=await api('/on-this-day?date='+encodeURIComponent(state.otdDate||today().slice(5)));}catch{state.otdData=[];}}
 if(state.page==='yearbook'){try{state.yearbookData=await api('/yearbook');}catch{state.yearbookData=null;}}
 if(state.page==='memories'){
  const ep=state.tab==='stories'?'/memories/stories':state.tab==='annual'?'/memories/annual':'/memories';
  try{state.memoriesData=await api(ep);}catch{state.memoriesData={};}
 }
 if(state.page==='albums'){try{state.albumLockStatus=await api('/album-lock/status');}catch{}}
 if(state.page==='together'&&state.tab==='peer-report'&&typeof loadPeerTabData==='function')await loadPeerTabData(false);
 if(state.page==='watch'&&typeof loadWatchData==='function')await loadWatchData(false);
}
async function refresh(render=true){if(refreshing){state.pendingRefresh=true;return;}refreshing=true;try{await refreshData();if(state.page==='timeline')await loadTimeline(true);await loadSpecial();if(render)renderShell();}finally{refreshing=false;}/* 刷新期间若有新事件被排队，完成后立刻补一轮，事件不再丢失 */if(state.pendingRefresh){state.pendingRefresh=false;handleServerEvent();}}

function nextAnniversary() {
 return recordsOf('anniversary').map(r=>{let date=r.body.date;if(r.body.annual===true){const year=Number(today().slice(0,4));date=year+date.slice(4);if(date.endsWith('02-29')&&new Date(year,1,29).getMonth()!==1)date=year+'-02-28';if(date<today()){date=(year+1)+r.body.date.slice(4);if(date.endsWith('02-29')&&new Date(year+1,1,29).getMonth()!==1)date=(year+1)+'-02-28';}}return {...r,due:date,days:daysBetween(today(),date)};}).filter(r=>r.days>=0).sort((a,b)=>a.days-b.days)[0];
}
/* ———— 每日一句 / 相爱天数卡片 ———— */
const DAILY_QUOTES=[
 '喜欢是乍见之欢，爱是久处不厌。','日子很普通，但有你就不一样。','今天也想和你一起，把生活过成一件件小事。',
 '你是我所有计划里，唯一不变的那一项。','一起吃饭，一起发呆，一起把日子过完。','世界很大，我的坐标是你。',
 '想和你把「以后」两个字，慢慢过成具体的日子。','不必每天都惊喜，只要每天都有你。','我们不用很厉害，只要一直在一起。',
 '喜欢你这件事，我做得最久。','天气预报说明天有雨，我记得带伞，也记得带你。','你笑的时候，我觉得今天没白过。',
 '柴米油盐里，也藏着浪漫。','不用去很远的地方，回家就是最好的旅行。','你在的地方，就是我想去的地方。',
 '想和你一起变老，慢慢的那种。','今天的月亮很好，你也在，就更好了。','爱是记得，也是愿意。',
 '日子一天天过去，喜欢一天天变多。','我们把普通的日子，过成了纪念日。','你说话的时候，我在认真听。',
 '抱一下，今天就算圆满。','一天很短，但装得下想念。','明天也一起吃早饭吧。'];
const dailyQuote=()=>DAILY_QUOTES[dayNum(today())%DAILY_QUOTES.length];
function dailyQuoteBlock(){return `<section class="daily-quote">${icon('star')}<span>${esc(dailyQuote())}</span><small>今天的一句</small></section>`;}
function songsCard(){
 const songs=recordsOf('music').slice().sort((a,b)=>b.created-a.created).slice(0,3);
 return `<div class="card"><div class="section-heading"><h2>${icon('music')} 我们的歌</h2><button class="link-btn" data-action="tool-music">歌单 →</button></div>${songs.length?songs.map(r=>`<div class="song-line"><span class="song-dot">♪</span><div><strong>${esc(r.body.title||'未命名')}</strong><small class="meta">${esc(r.body.content||'')}</small></div></div>`).join(''):'<p class="meta">还没有歌，去放一首属于你们的第一首。</p>'}</div>`;
}
function loveCardImage(){
 const {space,user,users}=state.me,partner=users.find(u=>u.id!==user.id);
 const days=space.since?Math.max(0,daysBetween(space.since,today())+1):null;
 if(days===null)return toast('先在「空间设置」里填上相恋日期');
 const W=1080,H=1350,cv=document.createElement('canvas');cv.width=W;cv.height=H;
 const x=cv.getContext('2d'),F='"PingFang SC","Hiragino Sans GB","Microsoft YaHei",sans-serif';
 const g=x.createLinearGradient(0,0,W,H);g.addColorStop(0,'#f9dfe6');g.addColorStop(.55,'#fdf3f1');g.addColorStop(1,'#f2d9e7');
 x.fillStyle=g;x.fillRect(0,0,W,H);
 x.save();x.globalAlpha=.45;x.fillStyle='#ffffff';
 x.beginPath();x.arc(90,150,150,0,Math.PI*2);x.fill();
 x.beginPath();x.arc(W-60,H-170,200,0,Math.PI*2);x.fill();x.restore();
 x.textAlign='center';
 x.fillStyle='#a75b70';x.font=`600 40px ${F}`;x.fillText('我 们 相 恋',W/2,300);
 x.fillStyle='#c2557a';x.font=`800 300px ${F}`;x.fillText(String(days),W/2,640);
 x.fillStyle='#a75b70';x.font=`600 54px ${F}`;x.fillText('天',W/2,730);
 x.fillStyle='#8c4a5c';x.font=`600 46px ${F}`;x.fillText(partner?`${user.name} & ${partner.name}`:user.name,W/2,880);
 x.fillStyle='#a9808d';x.font=`400 30px ${F}`;x.fillText(`从 ${space.since} 走到今天`,W/2,940);
 x.fillStyle='#a9808d';x.font=`400 32px ${F}`;x.fillText(dailyQuote(),W/2,1120);
 x.fillStyle='#c0a3ac';x.font=`400 24px ${F}`;x.fillText('恋爱空间 · 我们的每一天',W/2,1250);
 cv.toBlob(blob=>{
  if(!blob)return toast('导出失败，换个浏览器试试');
  const a=document.createElement('a'),url=URL.createObjectURL(blob);
  a.href=url;a.download=`我们的第${days}天-${today()}.png`;a.click();
  setTimeout(()=>URL.revokeObjectURL(url),5000);toast('卡片已保存到下载');
 },'image/png');
}
/* ── 首页封面构图 ──────────────────────────────
   三个数就够描述「这张照片在 hero 卡里怎么摆」：x/y 是 object-position 的百分比，z 是放大倍数。
   不预先把图裁死再存，好处是原图一点不损失、随时可以反悔，换成大屏手机也不会糊。
   ⚠️ hero 和裁剪弹窗共用 coverStyle()，两边算法一旦分叉，预览就会和首页对不上。 */
function coverPos(raw){
 const src=(raw&&typeof raw==='object')?raw:{};
 const num=(v,d)=>{const n=Number(v);return isFinite(n)?n:d;};
 return {x:Math.min(100,Math.max(0,num(src.x,50))),
         y:Math.min(100,Math.max(0,num(src.y,50))),
         z:Math.min(3,Math.max(1,num(src.z,1)))};
}
function coverStyle(raw){
 const p=coverPos(raw);
 let css=`object-position:${p.x}% ${p.y}%`;
 /* z=1 时不写 transform：多一层变换在部分安卓 WebView 上会让照片发虚。
    缩放中心必须钉在正中（默认值）——如果跟着 x/y 走，改一次 x 会同时挪位置和挪缩放原点，
    位移按 (1-z) 倍额外放大，手指和画面就对不上了。 */
 if(p.z>1.001)css+=`;transform:scale(${p.z})`;
 return css;
}
function coverImg(mid,pos){
 /* role=cover 是给 Service Worker 看的暗号：带它的请求走 cache-first，
    服务端也只对这一个参数放行缓存头。换封面时 id 会变，缓存自然失效重拉一次。 */
 return `<img class="hero-art hero-cover" src="/media/${esc(mid)}?preview=true&role=cover" alt="我们的合照封面" style="${coverStyle(pos)}" draggable="false" decoding="async">`;
}
/* 首页那张 hero 卡的宽高比：裁剪弹窗要按同一个比例画预览框，否则「所见」对不上「所得」 */
function measureHero(){
 const h=$('.hero');
 if(h&&h.clientWidth>8&&h.clientHeight>8)state.heroRatio=h.clientWidth/h.clientHeight;
}
/* 封面构图弹窗：拖动平移 + 滑块/滚轮/双指缩放，所见即所得（预览框的宽高比取自首页那张 hero）。
   只改三个数，不动原图；「复位」永远能回到正中的样子。 */
function coverCropModal(mid){
 const space=state.me.space||{};
 const coverId=mid||space.cover;
 if(!coverId)return toast('先给空间选一张封面照片');
 const same=coverId===space.cover;
 let pos=coverPos(same?space.cover_pos:null);
 const hero=$('.hero');
 const hw=hero?hero.clientWidth:0,hh=hero?hero.clientHeight:0;
 /* 优先用 renderPage 里量好的比例：弹窗打开时 body 会被设成 overflow:hidden，
    滚动条一消失页面就变宽，现量出来的比例会比真实首页差几个百分点。 */
 const ratio=state.heroRatio||((hw>8&&hh>8)?(hw/hh):1.9);
 openModal('调整封面背景',`<div class="crop-wrap">
  <div class="crop-frame" id="crop-frame" style="padding-top:${(100/ratio).toFixed(2)}%">
   <img id="crop-img" src="/media/${esc(coverId)}?preview=true&role=cover" alt="封面预览" draggable="false">
   <i class="crop-shade" aria-hidden="true"></i>
   <i class="crop-grid" aria-hidden="true"></i>
  </div>
  <div class="crop-tools">
   <div class="crop-zoom-row"><span class="crop-zoom-end">缩小</span><input type="range" id="crop-zoom" min="100" max="300" step="1" value="${Math.round(pos.z*100)}" aria-label="缩放图片"><span class="crop-zoom-end">放大</span><b id="crop-zoom-val">${Math.round(pos.z*100)}%</b></div>
   <div class="crop-acts"><button type="button" class="button soft" id="crop-reset">复位</button><button type="button" class="button primary" id="crop-save">保存构图</button></div>
  </div>
  <p class="small-note">按住图片拖动来摆位置，放大后能挪得更细。只记住构图，原图不会被裁掉，随时能重新调。</p>
 </div>`);
 const frame=$('#crop-frame'),img=$('#crop-img'),zoom=$('#crop-zoom'),zoomVal=$('#crop-zoom-val');
 if(!frame||!img)return;
 let natW=0,natH=0;
 const readNat=()=>{natW=img.naturalWidth||0;natH=img.naturalHeight||0;};
 img.addEventListener('load',readNat);readNat();
 const apply=()=>{
  img.style.cssText=coverStyle(pos);
  if(zoom)zoom.value=String(Math.round(pos.z*100));
  if(zoomVal)zoomVal.textContent=Math.round(pos.z*100)+'%';
  frame.classList.toggle('zoomed',pos.z>1.001);
 };
 /* 拖动换算要算清「图片按 cover 铺满预览框后到底溢出多少像素」，否则手指和画面不同步。
     注意缩放是 CSS transform，位移到画面上会被放大约 z 倍，所以除数里必须带上 z。 */
 const box=()=>{
  const w=frame.clientWidth,h=frame.clientHeight;
  if(!w||!h||!natW||!natH)return null;
  const base=Math.max(w/natW,h/natH);
  return {ox:Math.max(0,natW*base-w),oy:Math.max(0,natH*base-h)};
 };
 const pan=(dx,dy)=>{
  const b=box();if(!b)return;
  if(b.ox>1)pos.x=Math.min(100,Math.max(0,pos.x-dx*100/(pos.z*b.ox)));
  if(b.oy>1)pos.y=Math.min(100,Math.max(0,pos.y-dy*100/(pos.z*b.oy)));
  apply();
 };
 const setZoom=z=>{pos.z=Math.min(3,Math.max(1,z));apply();};
 const pointers=new Map();
 let drag=null,pinch=null;
 frame.addEventListener('pointerdown',e=>{
  if(frame.setPointerCapture)try{frame.setPointerCapture(e.pointerId);}catch{}
  pointers.set(e.pointerId,{x:e.clientX,y:e.clientY});
  if(pointers.size===1){drag={id:e.pointerId,x:e.clientX,y:e.clientY};frame.classList.add('dragging');}
  else if(pointers.size===2){drag=null;const p=[...pointers.values()];pinch={d:Math.hypot(p[0].x-p[1].x,p[0].y-p[1].y)||1,z:pos.z};}
 });
 frame.addEventListener('pointermove',e=>{
  if(!pointers.has(e.pointerId))return;
  pointers.set(e.pointerId,{x:e.clientX,y:e.clientY});
  if(pinch&&pointers.size>=2){
   const p=[...pointers.values()],d=Math.hypot(p[0].x-p[1].x,p[0].y-p[1].y)||1;
   setZoom(pinch.z*d/pinch.d);return;
  }
  if(drag&&drag.id===e.pointerId){pan(e.clientX-drag.x,e.clientY-drag.y);drag.x=e.clientX;drag.y=e.clientY;}
 });
 const release=e=>{
  pointers.delete(e.pointerId);
  if(pointers.size<2)pinch=null;
  if(drag&&drag.id===e.pointerId)drag=null;
  if(!pointers.size)frame.classList.remove('dragging');
 };
 frame.addEventListener('pointerup',release);
 frame.addEventListener('pointercancel',release);
 frame.addEventListener('wheel',e=>{e.preventDefault();setZoom(pos.z*(e.deltaY<0?1.08:1/1.08));},{passive:false});
 if(zoom)zoom.oninput=()=>setZoom(Number(zoom.value)/100);
 $('#crop-reset').onclick=()=>{pos={x:50,y:50,z:1};apply();};
 $('#crop-save').onclick=async e=>{
  const b=e.currentTarget;b.disabled=true;b.textContent='保存中…';
  try{
   const s=state.me.space||{};
   /* 只传空间级必填字段 + 构图；聊天壁纸那几项留空后端会沿用原值 */
   await put('/space',{name:s.name,since:s.since||'',cover:coverId,theme:s.theme||'rose',
    custom_color:s.theme==='custom'?(s.custom_color||''):'',motion:s.motion!==false,
    timezone:s.timezone||'Asia/Shanghai',cover_pos:{x:pos.x,y:pos.y,z:pos.z}});
   closeModal();await refresh();toast('首页封面已按这个构图显示');
  }catch(err){b.disabled=false;b.textContent='保存构图';toast(err.message);}
 };
 apply();
}
/* 首页右上角那颗图片图标：点一下直接从相册里挑一张当背景（也能现拍现传）。
   原来它只弹构图弹窗，想换图得绕去空间设置里翻半天；图定下来之后顺手把构图弹窗打开
   （换图十有八九要摆一下位置），不想调直接关掉就行，图已经生效了。 */
function pickCover(){albumModal('换一张封面背景',mid=>applyCover(mid));}
async function applyCover(mid){
 const s=state.me.space||{};
 try{
  /* 只传空间级必填字段：聊天壁纸那几项留空，后端会沿用原值（见 PUT /api/space） */
  await put('/space',{name:s.name,since:s.since||'',cover:mid,theme:s.theme||'rose',
   custom_color:s.theme==='custom'?(s.custom_color||''):'',motion:s.motion!==false,
   timezone:s.timezone||'Asia/Shanghai',cover_pos:{x:50,y:50,z:1}});
  await refresh();
  coverCropModal(mid);
 }catch(err){toast(err.message||'封面照片没设置成功，再试一次');}
}
/* ── 相册选图（首页封面 / 聊天背景共用） ──
   数据来自 /api/media/images：最近上传、且我有权看的图。相册页只列记录引用过的照片，
   聊天里发过、当过头像、合成台出的图都不在里面，所以这里单独扫媒体表。 */
function albumTiles(list){
 return list.map(m=>`<button type="button" class="album-thumb" data-mid="${esc(m.id)}" aria-label="${esc(m.name||'照片')}"><img src="/media/${esc(m.id)}?preview=true" alt="" loading="lazy" decoding="async"></button>`).join('');
}
async function albumModal(title,onPick){
 let list=[];
 try{list=await api('/media/images?limit=200');}catch{}
 openModal(title,`<div class="album-pick-head"><span>${list.length?`共 ${list.length} 张照片`:'相册里还没有照片'}</span><button type="button" class="button soft" id="album-upload">从手机上传</button></div><div class="album-pick" id="album-pick">${list.length?albumTiles(list):'<p class="meta">先从手机上传一张，以后换封面就能直接从相册里挑了。</p>'}</div>`,{wide:true});
 $('#album-pick').onclick=e=>{const b=e.target.closest('[data-mid]');if(!b)return;closeModal();onPick(b.dataset.mid);};
 $('#album-upload').onclick=()=>{
  const inp=document.createElement('input');
  inp.type='file';inp.accept='image/jpeg,image/png,image/webp';inp.style.display='none';
  document.body.appendChild(inp);
  inp.addEventListener('change',async()=>{
   const f=inp.files&&inp.files[0];inp.remove();if(!f)return;
   toast('正在上传…');
   try{const m=await uploadFile(f);closeModal();onPick(m.id);}catch(err){toast(err.message);}
  });
  inp.click();
 };
}
/* 表单里的相册：不另开弹窗——表单本身就是弹窗，再叠一层会把填了一半的内容扔掉，
   所以在原地展开一片缩略图。 */
async function albumInline(box,onPick){
 if(!box)return;
 if(!box.hidden){box.hidden=true;return;}
 box.hidden=false;
 box.innerHTML='<p class="meta" style="grid-column:1/-1">正在读取相册…</p>';
 let list=[];
 try{list=await api('/media/images?limit=120');}catch{}
 if(!list.length){box.innerHTML='<p class="meta" style="grid-column:1/-1">相册里还没有照片，点上方的「用你们的照片」从手机传一张。</p>';return;}
 box.innerHTML=albumTiles(list);
 box.onclick=e=>{const b=e.target.closest('[data-mid]');if(!b)return;box.hidden=true;onPick(b.dataset.mid);};
}
function homePage() {
 const {space,user,users}=state.me,partner=users.find(u=>u.id!==user.id),days=space.since?Math.max(0,daysBetween(space.since,today())+1):null,anniversary=nextAnniversary(),posts=recordsOf('post').slice(0,3),wishes=recordsOf('wish');
 /* 今天的心情：每一行都是一颗按钮——自己的没记就去记，已记就点开改（改的仍是心情手记里那条），
    对方的点进去看心情手记。moodRows 同时用在手机上那两格和桌面右栏的心情卡。 */
 const moodRows=users.map(u=>{
  const m=recordsOf('mood').find(r=>r.author===u.id&&r.body.date===today());
  const mine=u.id===state.me.user.id;
  const act=m?(mine?`data-action="edit-record" data-id="${m.id}"`:'data-action="mood-history"'):(mine?'data-action="mood-quick"':'data-action="mood-history"');
  const bubble=m?`${esc(m.body.emoji)+' '+esc(m.body.content||'已记录')}`:(mine?'＋ 记一笔':'等一个好心情');
  const label=`${esc(u.name)}${m?'：'+esc(m.body.emoji||'')+' '+esc(m.body.content||'已记录'):(mine?'，今天还没记，点这里记一笔':'，还没记')}`;
  return `<button type="button" class="mood-row${m?'':' no-mood'}" ${act} aria-label="${label}">${avatar(u.id)}<span>${esc(u.name)}</span><span class="mood-bubble${m?'':' empty'}">${bubble}</span></button>`;
 }).join('');
 const moodCell=`<div class="today-cell"><span class="tiny">${icon('sun')} 今天的心情</span><div class="mood-inline">${moodRows}</div></div>`;
 /* 最近纪念日：整格可点，进纪念日页；一个都没有时保留原来的「添加纪念日」按钮 */
 const annCell=anniversary
  ?`<button type="button" class="today-cell today-cell-link" data-action="tool-anniversary" aria-label="最近纪念日：${esc(anniversary.body.title)}，${anniversary.days} 天后"><span class="tiny">${icon('calendar')} 最近纪念日<span class="tiny-go">${icon('arrow')}</span></span><div class="countdown-mini"><strong>${anniversary.days}</strong><span>天后 · ${esc(anniversary.body.title)}</span></div><p class="meta">${anniversary.due} · 别忘了给彼此一个拥抱</p></button>`
  :`<div class="today-cell"><span class="tiny">${icon('calendar')} 最近纪念日</span><div class="countdown-mini"><strong>♡</strong><span>留一个日子，给仪式感</span></div>${button('添加纪念日','new-anniversary','small secondary')}</div>`;
 const todayCard=`<section class="today-card" aria-label="今天的陪伴">${moodCell}${annCell}</section>`;
 /* 共同打卡：提到首页最显眼的位置。今天谁打卡了一目了然，点一下就打卡，
    不用再翻「在一起」页；两张卡都齐了就安静地收成一行「圆满」。 */
 const habits=recordsOf('habit');
 const habitCard=habits.length?`<section class="habit-card" aria-label="共同打卡">${habits.map(r=>{
  const done=new Set((r.checks||[]).filter(c=>c.day===today()).map(c=>c.author)),mine=done.has(state.me.user.id),all=done.size>=2;
  return `<div class="habit-row${all?' all-done':''}"><div class="habit-info"><b>${esc(r.body.title)}</b><span class="tiny">今天 ${done.size}/2 人${all?' · 圆满完成':''}</span></div>${all?'<span class="habit-done" aria-label="已完成">✓</span>':button(mine?'今天已打卡':'打卡','check','small soft','check',`data-id="${r.id}"`)}</div>`;
 }).join('')}<p class="meta">晚上八点前还没打卡的话，会互相提个醒。</p></section>`:'';
 /* 主视觉：照片 + 两个人的名字 + 相恋天数。
    去掉了原来那一对 44px 头像——侧栏、顶栏、每条记录里到处都是头像，
    这里再用两个圆把画面的左上角占掉，既挡住照片又抢戏；名字之间那颗小心形
    已经把「两个人」说清楚了。 */
 const heroNames=partner?`${esc(user.name)}<span class="hero-amp" aria-hidden="true">♥</span>${esc(partner.name)}`:'等你，把另一半邀请进来';
 const heroCopy=`<section class="hero">${space.cover?coverImg(space.cover,space.cover_pos):'<img class="hero-art hero-coast" src="/static/coast.png" alt="海岸手账插画">'}<div class="hero-mask"></div><button type="button" class="hero-crop" data-action="cover-pick" aria-label="${space.cover?'更换封面照片':'设置一张照片当封面'}" title="${space.cover?'更换背景':'设置背景'}">${icon('image')}<span>${space.cover?'更换背景':'设置背景'}</span></button><div class="hero-copy"><div class="hero-main"><span class="hero-names-text">${heroNames}</span>${partner?'':`<button class="link-btn" data-action="invite">发送邀请，让 TA 住进来 →</button>`}<div class="hero-days"><small>我们相恋</small><strong>${days??'—'}<em>天</em></strong></div><div class="hero-foot">${days===null?`<button class="link-btn" data-action="space">设置相恋日期 →</button>`:`<span class="hero-since">${esc(space.since)} 起 · 今天也要好好相爱</span><button class="link-btn" data-action="love-card">存一张天数卡片 →</button>`}</div></div></div></section>`;
 const composeCta=`<button class="compose-cta" data-action="compose">${icon('edit')} 记录此刻</button>`;
 const homeHeading=heading('我们的每一天','一半是生活，一半是你。','compose','记录此刻','edit').replace('page-heading','page-heading home-heading');
 return `${homeHeading}${heroCopy}${todayCard}<div id="peer-home-slot">${typeof peerQuickBarHtml==='function'?peerQuickBarHtml():''}</div>${habitCard}${composeCta}${dailyQuoteBlock()}
 <div class="home-grid"><div class="home-main"><section><div class="section-heading"><h2>${icon('book')} 最近的小美好</h2><button class="link-btn" data-nav="timeline">所有时光 ${icon('arrow')}</button></div>${posts.length?posts.map(recordCard).join(''):`<div class="card">${empty('故事，从这一刻开始','一张照片、一句想说的话，都是值得收藏的小美好。','compose')}</div>`}</section>
 <section class="on-this-day" id="on-this-day"><div class="loading-heart" style="font-size:var(--fs-xl)">♡</div><p class="meta meta-center">正在翻看这一天的回忆…</p></section>
 <section class="yearbook" id="yearbook"><h2>📖 今年的我们</h2><div class="yearbook-summary"><p>点开看看，这一年我们一起写下了什么。</p><span class="yearbook-toggle-row">${button('展开小年报','expand-yearbook','soft small','arrow')}</span></div></section></div>
 <aside class="home-aside"><div class="card mood-card"><div class="section-heading"><h2>☀ 今天的心情</h2><button class="link-btn" data-action="mood-history">回顾 →</button></div>${moodRows}${button('分享今天的心情','mood','soft')}</div>
 <div class="card anniversary-card">${anniversary?`<button type="button" class="anniversary-link" data-action="tool-anniversary" aria-label="最近纪念日：${esc(anniversary.body.title)}，${anniversary.days} 天后"><span class="tiny">${icon('calendar')} 下一个值得期待的日子<span class="tiny-go">${icon('arrow')}</span></span><h3>${esc(anniversary.body.title)}</h3><div class="countdown">${anniversary.days}<small>天后</small></div><p>${anniversary.due} · 别忘了给彼此一个拥抱</p></button>`:`<span class="tiny">${icon('calendar')} 下一个值得期待的日子</span><h3>留一个日子，给仪式感</h3><div class="countdown">♡</div>${button('添加纪念日','new-anniversary','small secondary')}`}</div>
 <div class="card"><div class="section-heading"><h2>✧ 我们的小心愿</h2><button class="link-btn" data-action="tool-wish">全部 →</button></div>${wishes.length?wishes.slice(0,3).map(r=>`<button class="wish-line ${r.body.done?'done':''}" data-action="toggle-wish" data-id="${r.id}"><span class="check-circle"></span>${esc(r.body.title)}</button>`).join(''):empty('一起期待下一件小事','想去的地方，想做的事情，都记在这里。','new-wish','许个心愿',true)}</div>${songsCard()}</aside></div>`;
}

function mediaMarkup(media=[]) {
 if(!media.length)return '';
 const VOICE_ICON='<svg class="v-icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M3 9.5v5c0 .55.45 1 1 1h3.2L12 19.4V4.6L7.2 8.5H4c-.55 0-1 .45-1 1Z" fill="currentColor"/><path class="v-w1" d="M15.5 8.7a4.7 4.7 0 0 1 0 6.6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/><path class="v-w2" d="M18.2 6.2a8.4 8.4 0 0 1 0 11.6" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/></svg>';
 return `<div class="media-grid ${media.length===1?'single':''}">${media.map(m=>{const safeId=esc(m.id),urlId=encodeURIComponent(m.id);return m.mime.startsWith('image/')?`<button data-action="photo" data-id="${safeId}" aria-label="查看照片 ${esc(m.name)}"><img loading="lazy" src="/media/${urlId}?preview=true" alt="${esc(m.name)}"></button>`:m.mime.startsWith('video/')?`<button class="media-video" data-action="video" data-id="${safeId}" aria-label="播放视频 ${esc(m.name)}"><video muted playsinline preload="metadata" poster="/media/${urlId}?poster=true" src="/media/${urlId}?preview=true"></video><span class="play-badge"><svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M8 5v14l11-7z"/></svg></span></button>`:`<button type="button" class="voice-chip" data-voice-play aria-label="播放语音">${VOICE_ICON}<b class="voice-dur">--</b><audio class="voice-audio" preload="metadata" src="/media/${urlId}?preview=true"></audio></button>`;}).join('')}</div>`;
}
/* 微信式语音消息：点击整条气泡播放；原生 <audio controls> 在 Android WebView 里样式不可控，已弃用 */
const fmtVoiceTime=s=>{if(!isFinite(s)||s<=0)return "0''";return s<60?Math.round(s)+"''":Math.floor(s/60)+':'+String(Math.floor(s%60)).padStart(2,'0');};
/* 沉浸式下「撤回 / 记入时光」默认收起（见 CSS），手机点一下这条消息才展开。
   没有 hover 的触屏设备必须有这条路，否则操作永远摸不出来。
   发出失败的那些行带 .pending，始终显示，别把"没发出去"也藏了。 */
document.addEventListener('click',e=>{
 const line=e.target.closest('.chat-line:not(.pending)');
 if(!line)return;
 document.querySelectorAll('.chat-line.tap-ops').forEach(x=>{if(x!==line)x.classList.remove('tap-ops');});
 line.classList.toggle('tap-ops');
});
/* ── 长按消息浮起（呈现层，不碰键盘/面板逻辑，附录 B-2）──────────
   按住 480ms → 气泡 scale 1.02 + 抬升阴影 + 操作行展开（复用 tap-ops）。
   独立小状态：lpTimer/lpFired 两个局部变量，不建全局状态机。 */
let lpTimer=null,lpFired=null,lpX=0,lpY=0;
document.addEventListener('pointerdown',e=>{
 if(state.page!=='messages')return;
 const line=e.target.closest&&e.target.closest('.chat-line');
 if(!line||line.classList.contains('pending'))return;
 if(e.target.closest('button,a,input,textarea,summary,[data-voice-play],.chat-sticker,.chat-quote'))return;
 lpFired=null;lpX=e.clientX;lpY=e.clientY;
 lpTimer=setTimeout(()=>{lpTimer=null;lpFired=line;
  try{getSelection().removeAllRanges();}catch{}
  document.querySelectorAll('.chat-line.tap-ops').forEach(x=>{if(x!==line)x.classList.remove('tap-ops','msg-lift');});
  line.classList.add('tap-ops','msg-lift');
 },480);
},true);
['pointerup','pointercancel','pointermove'].forEach(ev=>document.addEventListener(ev,e=>{
 if(!lpTimer)return;
 if(ev==='pointermove'&&Math.hypot(e.clientX-lpX,e.clientY-lpY)<8)return; /* 手指微动不算滚走 */
 clearTimeout(lpTimer);lpTimer=null;
},true));
document.addEventListener('click',e=>{
 if(!lpFired)return;
 /* 长按后的那次 click 不再当 tap 处理，否则抬起时操作行又收回去 */
 if(lpFired.contains(e.target)){e.preventDefault();e.stopPropagation();lpFired=null;}
},true);
document.addEventListener('click',()=>{
 if(lpFired)return;
 document.querySelectorAll('.chat-line.msg-lift').forEach(x=>x.classList.remove('msg-lift'));
});
document.addEventListener('contextmenu',e=>{
 if(state.page!=='messages')return;
 const line=e.target.closest&&e.target.closest('.chat-line');
 if(line&&!e.target.closest('input,textarea'))e.preventDefault();
},true);
document.addEventListener('click',e=>{
 const chip=e.target.closest('[data-voice-play]');if(!chip)return;
 const audio=chip.querySelector('audio');if(!audio)return;
 if(audio.paused){document.querySelectorAll('.voice-chip.playing audio').forEach(a=>{if(a!==audio)a.pause();});audio.play().catch(()=>toast('语音播放失败，请稍后再试'));}
 else audio.pause();
});
['loadedmetadata','durationchange','play','pause','ended'].forEach(ev=>document.addEventListener(ev,e=>{
 const t=e.target;if(!t||!t.classList||!t.classList.contains('voice-audio'))return;
 const chip=t.closest('.voice-chip');if(!chip)return;
 if(ev==='play')chip.classList.add('playing');
 if(ev==='pause'||ev==='ended')chip.classList.remove('playing');
 if(ev==='loadedmetadata'||ev==='durationchange'){
  chip.querySelector('.voice-dur').textContent=fmtVoiceTime(t.duration);
  if(isFinite(t.duration))chip.style.minWidth=(84+Math.min(t.duration,90)*2.2).toFixed(0)+'px';
 }
},true));
/* 在线搜来的封面走 /api/music/stream 转发，Apple 那边偶尔拿不到图：失败就退回一个音符。
   用捕获阶段监听而不是行内 onerror —— CSP 的 script-src 'self' 会把行内处理器整条拦掉。 */
document.addEventListener('error',e=>{
 const img=e.target;
 if(!img||img.tagName!=='IMG'||!img.parentNode)return;
 const box=img.parentNode;
 if(!box.classList||!(box.classList.contains('cs-cover')||box.classList.contains('sp-cover')))return;
 box.innerHTML=icon('music');
},true);
/* 相册 blur-up 的清晰化：小图一到先画 8×8 取平均色当主色底，
   再摘掉 .blur-up（CSS 侧 500ms 过渡：blur(20px)→0、1.04→1）。
   挂捕获阶段 document load 委托——相册每次重绘都重建节点，逐个绑会跟丢。 */
document.addEventListener('load',e=>{
 const img=e.target;
 if(!img||img.tagName!=='IMG'||!img.classList.contains('blur-up'))return;
 const item=img.closest('.photo-item');
 if(item&&!item.dataset.ph){
  item.dataset.ph='1';
  try{
   const c=document.createElement('canvas');c.width=c.height=8;
   const x=c.getContext('2d');
   x.drawImage(img,0,0,8,8);
   const d=x.getImageData(0,0,8,8).data;
   let r=0,g=0,b=0;const n=d.length/4;
   for(let i=0;i<d.length;i+=4){r+=d[i];g+=d[i+1];b+=d[i+2];}
   item.style.setProperty('--ph',`rgb(${r/n|0},${g/n|0},${b/n|0})`);
  }catch(_){/* 画布被污染等意外就退回纯色占位，不影响清晰化 */}
 }
 requestAnimationFrame(()=>img.classList.remove('blur-up'));
},true);
/* 纪念日序数：把所有年度重复的纪念日按日期排好，给每个标上「今年第几个」 */
function anniversaryOrdinals(){
 const items=recordsOf('anniversary').filter(r=>r.body.annual===true||r.body.annual==='lunar');
 const year=Number(today().slice(0,4));
 const sorted=items.map(r=>{
  let d=r.body.date;
  if(r.body.annual===true){
   d=year+d.slice(4);
   if(d.endsWith('02-29')&&new Date(year,1,29).getMonth()!==1)d=year+'-02-28';
   if(d<today())d=(year+1)+r.body.date.slice(4);
   if(d.endsWith('02-29')&&new Date(year+1,1,29).getMonth()!==1)d=(year+1)+'-02-28';
  }
  return {id:r.id,due:d,ordinal:0};
 }).sort((a,b)=>a.due<b.due?-1:1);
 sorted.forEach((s,i)=>s.ordinal=i+1);
 const map={};sorted.forEach(s=>map[s.id]=s.ordinal);
 return map;
}

function recordCard(r) {
 if(r.kind==='personal_wish')return personalWishCard(r);
 if(r.kind==='music')return musicCard(r);
 // period 的日记录行（有 date 没 start）只活在生理期页里，别混进动态流和别的列表
 if(r.kind==='period'&&!r.body.start)return '';
 const own=r.author===state.me.user.id,sharedEdit=['album','anniversary','wish','habit','quest','ledger','music'].includes(r.kind),b=r.body;
 return `<article class="card kind-${r.kind}" data-record="${r.id}"><div class="card-header">${avatar(r.author)}<div><strong>${esc(person(r.author).name)}</strong><small>${esc(b.date||dateLabel(r.created))}${['diary','draft','surprise'].includes(r.kind)?' · '+kindLabel[r.kind]:''}${b.was_surprise?' · 一份公开的惊喜':''}</small></div><div class="card-menu">${own||sharedEdit?`<details class="more-menu"><summary aria-label="更多操作" title="更多操作">⋯</summary><div class="menu-pop"><button data-action="edit-record" data-id="${r.id}">${icon('edit')} 编辑</button><button data-action="delete-record" data-id="${r.id}" class="danger">${icon('trash')} 删除</button></div></details>`:''}</div></div>${b.title?`<h3 class="card-title">${esc(b.title)}</h3>`:''}<p class="card-text">${esc(b.content||'')}</p>${mediaMarkup(r.media)}${b.song?songCardMarkup(b.song):''}${r.kind==='surprise'?`<p class="hint">${icon('lock')} 将于 ${dateLabel(b.publish_at)} 公开，目前只有你能看见。</p>`:''}${r.kind==='anniversary'?`<p class="meta">${esc(b.date)} · ${b.annual==='lunar'?'每年农历日期':b.annual===false?'一次性纪念日':'每年公历日期'} · 提前 ${b.remind_days??1} 天提醒${b.annual!==false?` · 今年第 ${(anniversaryOrdinals()[r.id]||0)} 个`:''}</p><div class="inline-actions">${button('回看这一天','anniversary-memories','small soft','calendar',`data-date="${esc(b.date)}"`)}</div>`:''}${r.kind==='wish'?`<p class="meta">${esc(b.category||'小心愿')}${b.target?' · 约定 '+esc(b.target):''}</p><div class="inline-actions">${button(b.done?'已完成 · 再次点亮期待':'完成这个心愿','toggle-wish','small soft','check',`data-id="${r.id}"`)}${b.done?button('记录实现的那一刻','wish-memory','small secondary','edit',`data-id="${r.id}"`):''}</div>`:''}${r.kind==='quest'?`<p class="meta">${esc(b.category||'日常')}${b.date?' · 计划 '+esc(b.date):''}</p><div class="inline-actions">${button(b.done?'已完成 · 取消勾选':'标记为完成','toggle-quest','small soft','check',`data-id="${r.id}"`)}${b.done?button('记录实现的那一刻','wish-memory','small secondary','edit',`data-id="${r.id}"`):''}</div>`:''}${r.kind==='ledger'?`<p class="meta"><strong>¥${Number(b.amount||0).toFixed(2)}</strong> · ${esc(b.category||'其他')}${b.date?' · '+esc(b.date):''}</p>`:''}${r.kind==='period'?`<p class="meta">${esc(b.start)} 开始 · 经期 ${b.length||5} 天${b.cycle?' · 周期 '+b.cycle+' 天':''}</p>`:''}${r.kind==='habit'?`<p class="meta">${(r.checks||[]).length} 次用心坚持 · 今天 ${new Set((r.checks||[]).filter(c=>c.day===today()).map(c=>c.author)).size}/2 人完成</p><div class="inline-actions">${button((r.checks||[]).some(c=>c.author===state.me.user.id&&c.day===today())?'今天已打卡':'今天也一起坚持','check','small soft','check',`data-id="${r.id}"`)}</div>`:''}${r.kind==='question'?`<p class="meta">${r.answer_count===2?'两个人的答案都到齐啦':'双方回答后，才会揭晓彼此的答案'}</p>${(r.answers||[]).map(a=>`<div class="answer-box"><strong>${esc(person(a.author).name)}</strong><br>${esc(a.content)}</div>`).join('')}<div class="inline-actions">${button('写下我的答案','answer','small soft','edit',`data-id="${r.id}"`)}</div>`:''}${r.kind==='mood'?`<div class="inline-actions">${esc(b.emoji||'☀')}</div>`:''}${r.kind==='draft'?`<div class="inline-actions">${button('继续编辑','edit-record','soft small','edit',`data-id="${r.id}"`)}</div>`:''}<div class="card-footer"><span class="date-tag">${icon('clock')} ${dateLabel(r.created)}</span>${!['draft','diary','surprise'].includes(r.kind)?`<button class="${r.likes.includes(state.me.user.id)?'liked':''}" data-action="like" data-id="${r.id}">${icon('heart')} ${r.likes.length||'喜欢'}</button><button data-action="comment" data-id="${r.id}">${icon('chat')} ${r.comments.length||'回复'}</button>`:`<span>${icon('lock')} 仅自己可见</span>`}</div>${r.comments.length?`<div class="comments">${r.comments.map(c=>`<div><strong>${esc(person(c.author).name)}：</strong>${esc(c.content)}${c.author===state.me.user.id?`<button class="comment-delete" data-action="delete-comment" data-id="${c.id}">删除</button>`:''}</div>`).join('')}</div>`:''}</article>`;
}

function timelinePage() {
 const f=state.filters||{},posts=state.timelinePosts||[];
 const active=[['author','作者'],['date','日期'],['media','类型']].filter(([k])=>f[k]).length+(f.q?1:0);
 const chips=[f.q?`<span class="filter-chip">“${esc(f.q)}”</span>`:'',f.author?`<span class="filter-chip">${esc(person(f.author).name)}</span>`:'',f.date?`<span class="filter-chip">${esc(f.date)}</span>`:'',f.media?`<span class="filter-chip">${{image:'照片',video:'视频',audio:'语音'}[f.media]}</span>`:''].join('');
 const listHtml=posts.length?posts.map(recordCard).join(''):(state.timelineSkeleton?timelineSkeletonCards():empty(f.q||active?'没有符合条件的记录':'这一页，留给新的故事',f.q||active?'换个条件，或清除筛选再试试。':'可以发照片、文字、视频，或者留下一段声音。','compose'));
 return `${heading('时光慢慢，爱意满满','那些一起走过的日子，都在这里。','compose','记录此刻','edit')}<div class="inline-actions" style="margin:-8px 0 12px"><button type="button" class="chip-btn" data-nav="memories">✨ 我们的回忆</button><button type="button" class="chip-btn" data-nav="on-this-day">📖 历史上的今天</button><button type="button" class="chip-btn" data-nav="yearbook">📊 年度回忆</button></div><div class="filters"><input id="filter-q" placeholder="搜索我们的故事…" value="${esc(f.q||'')}" aria-label="搜索动态"><details class="filter-box" ${(['author','date','media'].some(k=>f[k]))?'open':''}><summary>${icon('calendar')} 筛选${active?`<span class="filter-chip">${active}</span>`:''}</summary><div class="filter-body">${chips}<select id="filter-author" aria-label="按作者筛选"><option value="">两个人的时光</option>${state.me.users.map(u=>`<option value="${u.id}" ${f.author===u.id?'selected':''}>${esc(u.name)}</option>`).join('')}</select><input id="filter-date" type="date" value="${esc(f.date||'')}" aria-label="按日期筛选"><select id="filter-media" aria-label="按类型筛选"><option value="">所有记录</option>${[['image','照片'],['video','视频'],['audio','语音']].map(([id,label])=>`<option value="${id}" ${f.media===id?'selected':''}>${label}</option>`).join('')}</select>${active?button('清除筛选','clear-filters','small secondary'):''}</div></details></div><div id="timeline-list">${listHtml}</div><div id="timeline-sentinel" class="timeline-sentinel" aria-hidden="true"><span class="dot"></span><span class="dot"></span><span class="dot"></span></div>`;
}
/* 信息流骨架屏：形状对齐真实卡片（34px 圆头像、名字/日期两行、标题条、正文条、16:10 图片块）。
   扫光不落在每个块上，整条列表共用一道 1.5s 的斜向光带（.timeline-skeleton::after），免得各闪各的。 */
function timelineSkeletonCards(){
 const card=`<article class="card sk-card" aria-hidden="true"><div class="card-header"><span class="avatar sk-avatar"></span><div><b class="sk-line" style="width:86px;height:15px;margin:2px 0 4px"></b><b class="sk-line" style="width:112px;height:11px;margin:0"></b></div></div><b class="sk-line" style="width:42%;height:15px"></b><b class="sk-line" style="width:100%"></b><b class="sk-line" style="width:68%"></b><div class="sk-media"></div></article>`;
 return `<div class="timeline-skeleton">${card}${card}${card}</div>`;
}
/* 时光页信息流的收尾三件套：骨架换真容时给卡片挂 60ms 错开的浮现动画；
   距底部约一屏时经 IntersectionObserver 预取下一页（rootMargin 100% ≈ 一屏）。
   只追加新卡片、不整页重绘，滚动位置天然不跳。 */
/* 骨架 → 内容的交叉过渡：卡片先以 pre 态入列（不可见），骨架 120ms 淡出让位，
   卡片自上而下 40ms 错开浮现。内容硬换是「廉价感」主源之一（动效库：骨架换内容要衔接）。 */
function revealTimeline(){
 const list=$('#timeline-list');if(!list)return;
 const sk=list.querySelector('.timeline-skeleton');
 const t=document.createElement('template');t.innerHTML=state.timelinePosts.map(recordCard).join('');
 [...t.content.children].forEach(el=>el.classList.add('pre-reveal'));
 list.append(t.content);
 paintTimelineExtras();
 requestAnimationFrame(()=>requestAnimationFrame(()=>{
  if(sk)sk.classList.add('sk-out');
  [...list.querySelectorAll('.pre-reveal')].forEach((el,i)=>{
   el.style.animationDelay=Math.min(i*40,600)+'ms';
   el.classList.remove('pre-reveal');el.classList.add('reveal-in');
  });
  setTimeout(()=>{if(sk)sk.remove();},180);
 }));
}
function paintTimelineExtras(){
 const list=$('#timeline-list');if(!list)return;
 setupTimelineScroll();
}
function setupTimelineScroll(){
 if(window.__tlIO){window.__tlIO.disconnect();window.__tlIO=null;}
 const sent=$('#timeline-sentinel');if(!sent||!state.timelineHasMore)return;
 if(!('IntersectionObserver' in window)){sent.classList.add('manual');sent.innerHTML=button('继续往前翻','load-more-timeline','secondary');return;}
 window.__tlIO=new IntersectionObserver(es=>{if(es.some(x=>x.isIntersecting)){window.__tlIO.disconnect();window.__tlIO=null;loadMoreTimeline();}},{rootMargin:'0px 0px 100% 0px'});
 window.__tlIO.observe(sent);
}
async function loadMoreTimeline(){
 if(state.timelineLoading||!state.timelineHasMore)return;
 state.timelineAutoLoaded=true;
 const sent=$('#timeline-sentinel');if(!sent)return;
 sent.classList.add('loading');
 try{
  const list=$('#timeline-list');
  const domIds=new Set([...list.querySelectorAll('[data-record]')].map(el=>el.dataset.record));
  await loadTimeline(false);
  const fresh=state.timelinePosts.filter(r=>!domIds.has(r.id));
  if(fresh.length){
   const t=document.createElement('template');t.innerHTML=fresh.map(recordCard).join('');
   [...t.content.children].forEach((el,i)=>{el.classList.add('slide-in');el.style.animationDelay=Math.min(i*50,500)+'ms';});
   list.append(t.content);
  }
 }catch(e){toast(e.message);}
 finally{
  const s=$('#timeline-sentinel');
  if(s)s.classList.remove('loading');
  setupTimelineScroll();
  if(!state.timelineHasMore&&s)s.outerHTML='<div class="timeline-end">没有更多了</div>';
 }
}
function isAlbumLocked(albumId){
 if(!albumId)return false;
 const rec=recordsOf('album').find(a=>a.id===albumId);
 const mode=rec?.body?.lock_mode;
 if(mode!=='shared'&&mode!=='personal')return false;
 return !(state.unlockedAlbumScopes&&state.unlockedAlbumScopes[mode]);
}
function albumLockGateHtml(albumId){
 const rec=recordsOf('album').find(a=>a.id===albumId);
 const mode=rec?.body?.lock_mode||'shared';
 const configured=mode==='personal'?state.albumLockStatus?.personal_configured:state.albumLockStatus?.shared_configured;
 const scopeLabel=mode==='personal'?'个人私密相册':'共享加密相册';
 return `<div class="album-lock-gate">
  <div class="lock-icon">${icon('lock')}</div>
  <h2>${esc(rec?.body?.title||scopeLabel)}已锁定</h2>
  <p class="meta">${scopeLabel}受密码保护。网页端使用密码解锁（不使用原生生物识别），解锁状态仅保留在当前页面内存，退出或点击「立即上锁」会立刻重新锁定。</p>
  <div class="inline-actions" style="justify-content:center">
   ${configured
    ?`<button type="button" class="button primary" data-action="album-lock-unlock" data-scope="${mode}">输入密码解锁</button>`
    :`<button type="button" class="button primary" data-action="album-lock-setup" data-scope="${mode}">先设置加密密码</button>`}
   <button type="button" class="button secondary" data-action="album-filter" data-id="">返回全部照片</button>
  </div>
 </div>`;
}
function openAlbumLockUnlock(scope){
 const label=scope==='personal'?'个人私密相册':'共享加密相册';
 simpleForm(`解锁${label}`,`<label>请输入加密密码<input type="password" name="password" minlength="4" maxlength="32" required autofocus></label>`,async(data)=>{
  const res=await post('/album-lock/verify',{scope,password:data.password});
  if(!res.ok)throw new Error(res.detail||'密码不正确');
  state.unlockedAlbumScopes={...(state.unlockedAlbumScopes||{}),[scope]:true};
  state.albumPhotos=null;state.albumNextCursor=null;
  toast('相册已解锁');
 },'解锁');
}
function openAlbumLockPassword(scope){
 const configured=scope==='personal'?state.albumLockStatus?.personal_configured:state.albumLockStatus?.shared_configured;
 const label=scope==='personal'?'个人私密相册':'共享加密相册';
 simpleForm(`${configured?'修改':'设置'}${label}密码`,
  `${configured?'<label>原密码<input type="password" name="old_password" minlength="4" maxlength="32" required></label>':''}
   <label>新密码（4–32 位）<input type="password" name="password" minlength="4" maxlength="32" required></label>`,
  async(data)=>{
   const res=await post('/album-lock/password',{scope,password:data.password,old_password:data.old_password||''});
   state.albumLockStatus={shared_configured:res.shared_configured,personal_configured:res.personal_configured};
   toast('相册锁密码已更新');
  },'保存密码');
}
function photoGrid(list){
 const cols=state.albumCols===4?' cols-4':'';
 return `<div class="photo-grid${cols}">${list.map(p=>`<button class="photo-item" data-action="photo" data-id="${p.id}"><img class="blur-up" loading="lazy" decoding="async" data-src="/media/${p.id}?preview=true" alt="${esc(p.caption||p.name)}"><span>${esc(p.date||'属于我们的瞬间')}</span></button>`).join('')}</div>`;
}
/* blur-up 收尾：给视口外 300px 内的占位图真正派 src；观察器挂在全局，
   每次重绘先断旧的再挂新的，不留野观察者。不支持 IO 的老 WebView 直接全量加载。 */
function setupBlurUp(){
 if(window.__buIO){window.__buIO.disconnect();window.__buIO=null;}
 const imgs=[...document.querySelectorAll('img.blur-up[data-src]')];
 if(!imgs.length)return;
 if(!('IntersectionObserver' in window)){imgs.forEach(im=>{im.src=im.dataset.src;im.removeAttribute('data-src');});return;}
 window.__buIO=new IntersectionObserver(es=>{es.forEach(en=>{if(!en.isIntersecting)return;const im=en.target;im.src=im.dataset.src;im.removeAttribute('data-src');window.__buIO.unobserve(im);});},{rootMargin:'300px 0px'});
 imgs.forEach(im=>window.__buIO.observe(im));
}
/* 相册两种看法：按手工分类（原来的方式），或按月份自动归组。
   照片上传时没存 EXIF 拍摄地，「按地点」做不了真地图，所以按时间这条线做扎实：
   月份分组不依赖任何手工维护，翻老照片时最直觉。 */
function albumsPage() {
 const selected=state.album||'',view=state.tab==='map'?'map':(state.albumView||'album');
 const albums=recordsOf('album');
 const list=state.albumPhotos;
 const anyUnlocked=Boolean(state.unlockedAlbumScopes?.shared||state.unlockedAlbumScopes?.personal);
 const selectedLocked=isAlbumLocked(selected);
 const views=`<div class="album-viewbar"><div class="tabs album-views"><button data-action="album-view" data-view="album" class="${view==='album'?'active':''}">按相册分类</button><button data-action="album-view" data-view="date" class="${view==='date'?'active':''}">按时间</button><button data-action="album-map" class="${view==='map'?'active':''}">🗺 地图</button></div>${view!=='map'?`<button type="button" class="chip-btn" data-action="album-density">${state.albumCols===4?'4 列':'3 列'}</button>`:''}${view==='date'?'<button type="button" class="chip-btn" data-action="album-month-jump">跳月份</button>':''}${anyUnlocked?'<button type="button" class="chip-btn" data-action="album-lock-clear">立即上锁</button>':''}<button type="button" class="chip-btn" data-action="album-dup-check">查重</button></div>`;
 const chips=view==='album'?`<div class="tabs"><button data-action="album-filter" data-id="" class="${selected?'':'active'}">全部照片 · ${list?(state.albumTotal||list.length):state.photos.length}</button>${albums.map(a=>{const lm=a.body?.lock_mode;return `<button data-action="album-filter" data-id="${a.id}" class="${selected===a.id?'active':''}">${lm==='personal'?'🔒 ':lm==='shared'?'🔐 ':''}${esc(a.body.title)}</button>`;}).join('')}<button data-action="new-album">＋ 新建相册</button></div>`:'';
 const editRow=selected?`<div class="inline-actions" style="margin:0 0 18px">${button('编辑相册','edit-record','small secondary','edit',`data-id="${selected}"`)}${button('删除相册分类','delete-record','small secondary','trash',`data-id="${selected}"`)}${recordsOf('album').find(a=>a.id===selected)?.body?.lock_mode?button('管理密码','album-lock-setup','small soft','lock',`data-scope="${recordsOf('album').find(a=>a.id===selected).body.lock_mode}"`):''}</div>`:'';
 if(selectedLocked)return `${heading('把喜欢的瞬间，装进口袋','照片留住的不只是风景，还有身边的你。')}${views}${chips}${albumLockGateHtml(selected)}`;
 if(view==='map'){
  const showTrips=state.routeParam==='trips'||!!state.mapShowTrips;
  return `${heading('把喜欢的瞬间，装进口袋','照片留住的不只是风景，还有身边的你。','upload-album','上传照片','photo')}${views}
   <div class="inline-actions" style="margin:0 0 10px"><button type="button" class="chip-btn${showTrips?' active':''}" data-action="album-trips-toggle">${showTrips?'✓ 已叠加共同旅行足迹':'叠加共同旅行足迹'}</button></div>
   <div class="photo-map-wrap">
    <button class="photo-map-back" data-action="album-view" data-view="album">← 回相册</button>
    <span id="photo-map-count" class="photo-map-count"></span>
    <div id="photo-map"></div>
    <div id="photo-map-drawer" class="photo-map-drawer" hidden></div>
   </div>`;
 }
 let body='';
 if(!list){
  body='<div class="album-loading">正在整理照片…</div>';
  setTimeout(()=>loadAlbumPhotos(true),0);
 } else if(!list.length){
  body=empty('每一张，都是喜欢你的证据','直接上传，或在发布动态时添加照片，都会收藏在这里。','upload-album','上传第一张照片');
 } else if(view==='date'){
  const groups={};
  list.forEach(p=>{
   const stamp=p.taken_at||0;
   const key=stamp>0?monthKeyOf(stamp):'';
   (groups[key]=groups[key]||[]).push(p);
  });
  body=Object.keys(groups).sort((a,b)=>{if(!a)return 1;if(!b)return -1;return b.localeCompare(a);}).map(key=>{
   const title=key?`${key.slice(0,4)} 年 ${Number(key.slice(5))} 月`:'无拍摄时间';
   return `<section class="album-group" data-month-key="${key||'none'}"><h3 class="album-group-head">${title}<small>${groups[key].length} 张</small></h3>${photoGrid(groups[key])}</section>`;
  }).join('');
  if(state.albumHasMore)body+=`<div class="album-more" data-album-more>正在加载更多…</div>`;
 } else {
  body=photoGrid(list);
  if(state.albumHasMore)body+=`<div class="album-more" data-album-more>正在加载更多…</div>`;
 }
 return `${heading('把喜欢的瞬间，装进口袋','照片留住的不只是风景，还有身边的你。','upload-album','上传照片','photo')}${views}${chips}${editRow}${body}`;
}

/** Unix 秒 → 本地 yyyy-MM（与 App 侧 _monthKeyOfEpoch 同口径）。 */
function monthKeyOf(sec){
 const tz=state.me?.space.timezone||'Asia/Shanghai';
 const p=new Intl.DateTimeFormat('zh-CN',{timeZone:tz,year:'numeric',month:'2-digit'}).formatToParts(new Date(sec*1000));
 const y=p.find(x=>x.type==='year')?.value||'';
 const m=p.find(x=>x.type==='month')?.value||'';
 return y&&m?`${y}-${m}`:'';
}

/** 2.9.2/2.9.7：相册按需请求（按时间视图固定 taken，按相册分类保持 upload）。 */
async function loadAlbumPhotos(reset){
 if(state.albumLoading)return;
 state.albumLoading=true;
 try{
  const sort=(state.albumView==='date')?'taken':'upload',album=state.album||'';
  const params=new URLSearchParams({sort,limit:'60'});
  if(album)params.set('album',album);
  if(!reset&&state.albumNextCursor)params.set('cursor',state.albumNextCursor);
  const data=await api('/photos?'+params.toString());
  const items=Array.isArray(data)?data:(data.items||[]);
  state.albumPhotos=reset||!state.albumPhotos?items:[...state.albumPhotos,...items.filter(p=>!state.albumPhotos.some(x=>x.id===p.id))];
  state.albumNextCursor=data.next_cursor||null;
  state.albumHasMore=!!data.has_more;
  state.albumTotal=data.total??(state.albumPhotos||[]).length;
 }catch(e){
  state.albumPhotos=state.albumPhotos||[];
  toast(e.message||'照片没拉下来');
 }finally{
  state.albumLoading=false;
  renderPage();
 }
}

/** 相册触底加载：进入按时间视图时挂滚动监听（页面重绘会重挂，不重复注册）。 */
function setupAlbumScroll(){
 if(state.page!=='albums')return;
 const host=$('#page');
 if(!host||host.dataset.albumScroll)return;
 host.dataset.albumScroll='1';
 host.addEventListener('scroll',()=>{
  if(!state.albumHasMore||state.albumLoading)return;
  if(host.scrollTop+host.clientHeight>=host.scrollHeight-200)loadAlbumPhotos(false);
 },{passive:true});
}

/* ── 私聊渲染 / 壁纸 / 表情 / 贴纸：已拆分到 static/chat.js（原 753–1075 行）── */

/* 键盘避让的监听：syncKeyboard 已随 chat.js 走，但注册语句留在本文件——
   chat.js 必须「只有声明」才能保证与加载顺序无关，这里破例就白拆了。 */
if(window.visualViewport){addEventListener('resize',syncKeyboard);window.visualViewport.addEventListener('resize',syncKeyboard);window.visualViewport.addEventListener('scroll',syncKeyboard);}
/* ── 歌曲分享播放器：已拆分到 static/music.js（原 758–939 行）── */

/* ── 相册多选 / 气泡 / 贴纸面板：已拆分到 static/chat.js（原 1258–1541 行）── */

/* 点击表情面板与输入栏以外的区域时收起面板 */
document.addEventListener('click',e=>{const d=$('#sticker-dock');if(d&&!d.hidden&&!e.target.closest('#sticker-dock')&&!e.target.closest('.chat-compose')&&!e.target.closest('[data-action="sticker-panel"]'))dockClose();},true);
/* 点输入框 → 面板让位给键盘。
   面板与键盘同高互斥，但**不能**把面板直接藏掉：键盘要 170~200ms 才升上来，
   中间那段时间底部是空的，看起来就是闪一下。改由 fnHandoff() 逐帧按键盘当前
   高度把面板压下去，两者之和恒定 → 输入栏一动不动（见 chat.js）。
   用 focusin 委托而不是给 #chat-text 绑事件：输入栏每次重绘都会重建节点。 */
document.addEventListener('focusin',e=>{
 const t=e.target;
 if(!t||t.id!=='chat-text')return;
 /* 表情面板与键盘二选一：点输入框就先把表情收掉，否则两块叠在一起。
    🔴 必须走 dockHold('close') 而不是 hidden=true 或固定时长 dockClose：
    focusin 这一刻键盘还没升（系统要 100~200ms 才弹），固定时长收会先空出一大截，
    贴底的消息「啪」地下坠 238px 再被升起的键盘顶回去（实测）。
    hold 是每帧写「dock 高 = 自然高 - 键盘高」，键盘一到就跟着让，总高恒定。 */
 const d=$('#sticker-dock');if(d&&!d.hidden)dockHold('close');
 if(fnShown())fnHandoff();
},true);
document.addEventListener('change',e=>{
 if(e.target.id!=='sticker-file'||!e.target.files[0])return;
 const file=e.target.files[0];e.target.value='';
 uploadFile(file).then(m=>{const list=myStickers();if(list.some(s=>s.mid===m.id))return;setStickers([{mid:m.id,name:m.name||'表情包'},...list]);renderStickerTabs();toast('已加入我的表情包');}).catch(err=>toast(err.message));
});

const platformLabel={auto:'聊天记录',wechat:'微信',qq:'QQ',douyin:'抖音'};
const kindPlaceholder={image:'[图片]',voice:'[语音]',video:'[视频]',sticker:'[表情]',system:'[互动消息]'};
const dateShort = ts => new Date(ts*1000).toLocaleDateString('zh-CN',{timeZone:state.me?.space.timezone || 'Asia/Shanghai',year:'numeric',month:'short',day:'numeric'});
function importsPage(){
 const list=state.imports||[];
 return `${heading('收藏我们的聊天记录','把微信、QQ、抖音里的回忆，也安放在这里。','import-chat','导入聊天记录','download')}${list.length?list.map(i=>`<button class="card import-card" data-action="open-import" data-id="${i.id}"><div class="import-head"><span class="import-platform">${platformLabel[i.platform]||'聊天'}</span><strong>${esc(i.title)}</strong></div><p class="meta">${i.message_count} 条记录${i.start_at?` · ${dateShort(i.start_at)}${i.end_at?' ~ '+dateShort(i.end_at):''}`:''}</p>${i.last?`<p class="import-last">${esc(i.last.slice(0,60))}</p>`:''}<small class="meta">两人共享 · 由 ${esc(person(i.author).name)} 导入</small></button>`).join(''):empty('这里还空着','支持微信、QQ、抖音导出的 txt / csv / json / zip 文件，导入后两人都能看到。','import-chat','导入第一份聊天记录')}`;
}
function importDetailPage(){
 const i=(state.imports||[]).find(x=>x.id===state.importId)||{};
 // 聊天记录是两人共享的：谁都能看、谁都能删，所以这里不再按 author 判断权限
 return `<div class="page-heading"><div><h1>${esc(i.title||'聊天记录')}</h1><p>${platformLabel[i.platform]||'聊天记录'} · ${i.message_count||0} 条记录 · 我们两人共享${i.author?` · 由 ${esc(person(i.author).name)} 导入`:''}</p></div>${button('返回列表','imports-back','secondary','arrow')}</div><div class="filters"><input id="import-q" placeholder="搜索聊天内容…" aria-label="搜索聊天内容"><input id="import-day" type="date" aria-label="跳转到日期"></div><div id="import-log" class="chat-log import-log"><div class="loading"><span class="loading-heart">♡</span></div></div><div class="inline-actions" style="justify-content:center"><button class="button soft small" id="import-earlier">加载更早的记录</button></div><div class="form-actions">${button('删除这份聊天记录','delete-import','secondary small','trash',`data-id="${i.id}"`)}</div>`;
}
function importMsgRows(items){
 let lastDay='';
 return items.map(m=>{
  let sep='';
  if(m.day&&m.day!==lastDay){lastDay=m.day;sep=`<div class="chat-day">${esc(m.day)}</div>`;}else if(m.day){lastDay=m.day;}
  const body=m.kind==='text'?esc(m.content):(m.media_id?`<img class="import-msg-image" src="/media/${encodeURIComponent(m.media_id)}?preview=true" alt="聊天图片" loading="lazy">`:`<span class="import-placeholder">${kindPlaceholder[m.kind]||esc(m.content)}</span>`);
  const toDraft=m.kind==='text'&&m.content?`<button data-action="import-to-draft" data-content="${esc(m.content.slice(0,500))}" data-day="${esc(m.day||'')}">记入时光</button>`:'';
  return sep+`<div class="chat-line ${m.mine?'mine':''}"><span class="avatar">${esc((m.sender||'?').slice(0,1))}</span><div><div class="chat-bubble"><span style="white-space:pre-wrap">${body}</span></div><div class="chat-time">${esc(m.sender)}${m.sent_at?' · '+dateLabel(m.sent_at):''}${toDraft}</div></div></div>`;
 }).join('');
}
async function initImportLog(){
 const log=$('#import-log');if(!log||!state.importId)return;
 let cursor=0,query='',day='',loading=false;
 const earlier=$('#import-earlier');
 async function load(reset=false){
  if(loading)return;loading=true;
  try{
   const params=new URLSearchParams({limit:'100'});
   if(query)params.set('q',query);
   if(day)params.set('day',day);
   if(!reset&&cursor)params.set('cursor',cursor);
   const data=await api('/imports/'+state.importId+'/messages?'+params);
   if(reset){log.innerHTML='';if(!data.messages.length){log.innerHTML=empty('没有找到相关记录','换个关键词，或换个日期试试。','','',true);}}
   log.insertAdjacentHTML('afterbegin',importMsgRows(data.messages));
   cursor=data.earliest||cursor;
   earlier.style.display=data.has_more?'':'none';
   if(reset)log.scrollTop=log.scrollHeight;
  }catch(e){toast(e.message);}finally{loading=false;}
 }
 load(true);
 earlier.onclick=()=>load();
 let timer;
 $('#import-q').oninput=e=>{clearTimeout(timer);timer=setTimeout(()=>{query=e.target.value.trim();cursor=0;load(true);},400);};
 $('#import-day').onchange=e=>{day=e.target.value;cursor=0;load(true);};
}
function postForm(path,formData,onProgress){
 // 用 XHR 而不是 fetch，只为了拿到上传进度：几十 MB 的导出文件在手机网络上
 // 要走很久，没有进度条用户会以为卡死了
 return new Promise((resolve,reject)=>{const xhr=new XMLHttpRequest();xhr.open('POST','/api'+path);xhr.setRequestHeader('X-Love-Space','1');
  if(onProgress&&xhr.upload)xhr.upload.onprogress=e=>{if(e.lengthComputable)onProgress(e.loaded/e.total);};
  xhr.onload=()=>{let data;try{data=JSON.parse(xhr.responseText);}catch{return reject(new Error('服务暂时不可用，请重试'));}if(xhr.status>=200&&xhr.status<300)resolve(data);else reject(new Error(typeof data.detail==='string'?data.detail:'请求失败，请重试'));};
  xhr.onerror=()=>reject(new Error('网络中断，请检查连接后重试'));
  xhr.ontimeout=()=>reject(new Error('上传超时，文件可能过大或网络不稳定'));
  xhr.send(formData);});
}
/* 记录类型的图标：年报、看板这些"按类型聚合"的地方共用一份，别各写一张表 */
const KIND_EMOJI={post:'📝',diary:'📔',draft:'📄',surprise:'🎁',anniversary:'📅',wish:'✨',personal_wish:'💝',mood:'🌤',note:'💌',question:'💭',habit:'🌱',quest:'💫',ledger:'💰',period:'🌸',music:'🎵',album:'📷',chat:'💬',trip:'🧳'};
const WEEKDAY_LABEL=['周一','周二','周三','周四','周五','周六','周日'];
/* 小年报：基础计数之外，给"这一年是怎么过的"——记录了几天、最长连续多少天、
   最勤的月份与星期、记得最多的类型、收到的回应、常写的字、最常出现的心情。
   关键词由后端做 2-gram 词频，这里只按词频缩放字号，不再二次排序。 */
function yearbookBody(data){
 const k=data.by_kind||{};
 const highlights=[['📝','时光动态',k.post||0],['📷','收藏照片',data.photos],['☀','心情记录',data.moods],['✨','完成心愿',data.wishes_done],['📅','纪念日',data.anniversaries]].filter(x=>x[2]>0);
 const facts=[];
 if(data.active_days)facts.push(['🗓️','记录下来的日子',`${data.active_days} 天`]);
 if(data.streak>1)facts.push(['🔥','最长连续记录',`${data.streak} 天`]);
 if(data.best_month)facts.push(['📅','最勤快的一个月',`${data.best_month.month} 月 · ${data.best_month.count} 条`]);
 if(data.best_weekday)facts.push(['📆','最活跃的一天',`${WEEKDAY_LABEL[data.best_weekday.weekday]||''} · ${data.best_weekday.count} 条`]);
 if(data.top_kind&&kindLabel[data.top_kind.kind])facts.push([KIND_EMOJI[data.top_kind.kind]||'📝','记得最多',`${kindLabel[data.top_kind.kind]} ${data.top_kind.count} 条`]);
 if(data.interactions)facts.push(['💬','收到的回应',`${data.interactions} 次赞与评论`]);
 const words=(data.words||[]).slice(0,8);
 const maxWord=Math.max(1,...words.map(w=>w.n));
 const moods=(data.mood_top||[]).filter(m=>m.n>0);
 const grid=`<div class="yearbook-grid"><div class="yearbook-stat"><strong>${data.total}</strong><small>条记录</small></div><div class="yearbook-stat"><strong>${data.photos}</strong><small>张照片</small></div><div class="yearbook-stat"><strong>${data.moods}</strong><small>次心情</small></div><div class="yearbook-stat"><strong>${data.wishes_done}</strong><small>个心愿</small></div></div>`;
 if(!data.total)return grid+'<p class="meta">这一年，还在慢慢写下我们的故事…</p>';
 return grid
  +(facts.length?`<div class="yearbook-facts">${facts.map(([e,l,v])=>`<div class="yearbook-fact"><span class="yf-emoji">${e}</span><span class="yf-label">${l}</span><span class="yf-value">${v}</span></div>`).join('')}</div>`:'')
  +(words.length?`<div class="yearbook-section"><h3>这一年常写的字</h3><div class="yearbook-words">${words.map(w=>`<span class="yearbook-word" style="font-size:calc(${12+Math.round(w.n/maxWord*8)}px * var(--fs-scale))">${esc(w.w)}<i>${w.n}</i></span>`).join('')}</div></div>`:'')
  +(moods.length?`<div class="yearbook-section"><h3>最常出现的心情</h3><div class="yearbook-moods">${moods.map(m=>`<span class="yearbook-mood">${esc(m.emoji)}<i>${m.n}</i></span>`).join('')}</div></div>`:'')
  +(highlights.length?`<div class="yearbook-highlights">${highlights.map(([e,l,n])=>`<div class="yearbook-highlight"><span class="hl-emoji">${e}</span><span class="hl-text">${l}</span><span class="hl-num">${n}</span></div>`).join('')}</div>`:'');
}
async function loadYearbook(){
 const box=$('#yearbook');if(!box)return;
 try{
  const data=await api('/yearbook');
  state.yearbookData=data;
  box.innerHTML=`<h2>📖 ${data.is_current?'今年':' '+data.year+' 年'}的我们</h2><div class="yearbook-summary"><p>${data.total} 条记录 · ${data.photos} 张照片 · ${data.moods} 次心情${data.streak>1?` · 连续 ${data.streak} 天`:''}</p><span class="yearbook-toggle-row">${button('展开小年报','expand-yearbook','soft small','arrow')}</span></div>`;
 }catch(e){box.innerHTML='<p class="meta">年报暂时打不开，请稍后再试。</p>';}
}
async function loadCalendar(force){
 if(!state.calMonth){const d=new Date();state.calMonth=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');}
 // 已加载当月数据时直接返回，避免 renderPage → loadCalendar → renderPage 循环重绘（点击日期闪烁的根因）
 if(!force && state.calLoadedMonth===state.calMonth && state.calDays) return;
 try{const data=await api('/calendar?month='+state.calMonth);state.calDays=data.days;state.calLoadedMonth=state.calMonth;renderPage();}catch(e){toast(e.message);}
}
async function loadOnThisDay(){
 const box=$('#on-this-day');if(!box)return;
 try{
  const groups=await api('/on-this-day');
  if(!groups.length){box.innerHTML='<h2>📖 历史上的今天</h2><p class="otd-empty">这一天的回忆，正在被我们一起写下。<br>未来再回来翻看，时光会记得我们走过的每一程。</p>';return;}
  box.innerHTML='<h2>📖 历史上的今天 · 我们的小时光</h2>'+groups.slice(0,4).map(g=>g.items.map(it=>`<button class="otd-item" data-action="otd-detail" data-id="${it.id}"><span class="otd-year">${g.is_today?'今天':g.year}</span><span class="otd-snippet">${esc(it.body.title||it.body.content||kindLabel[it.kind]||'一份回忆')}</span></button>`).join('')).join('');
 }catch(e){box.innerHTML='<p class="meta">回忆暂时打不开，请稍后再试。</p>';}
}
const IMPORT_MAX_BYTES=50*1024*1024;
const IMPORT_EXTS=['.txt','.csv','.json','.zip'];
function importChatModal(){
 openModal('导入聊天记录',`<form id="import-form" class="modal-form">${selectField('来自哪个平台','platform',[['auto','自动识别'],['wechat','微信'],['qq','QQ'],['douyin','抖音']],'auto')}${field('给这份记录起个名字（可选）','title','','text','maxlength="60" placeholder="如：和小兔的微信记录"')}<label class="import-file-tile"><span class="upload-ico">📄</span><b>选择导出的文件</b><small>txt / csv / json / zip，最大 50MB</small><input type="file" id="import-file" accept=".txt,.csv,.json,.zip" required><span id="import-file-name" class="import-file-name">支持微信、QQ、抖音等导出的聊天记录；zip 可带图片</span></label><p class="small-note">微信可用「留痕」等工具导出 txt / csv；QQ 用消息管理器导出 txt；抖音用第三方工具导出 csv / json。文件只在我们自己的服务器上解析，导入后两人都能看到这份记录。</p><div id="import-preview"></div><div id="import-progress" class="import-progress" hidden><div class="bar-track"><div class="bar-fill" id="import-bar" style="width:0%"></div></div><small class="meta" id="import-progress-text">准备中…</small></div><div class="form-error" role="alert"></div><div class="form-actions"><button class="button secondary" type="button" id="import-preview-btn">解析预览</button><button class="button primary" type="submit" id="import-submit" disabled>确认导入</button></div></form>`);
 const form=$('#import-form'),error=$('.form-error',form),previewBox=$('#import-preview');
 const submit=$('#import-submit'),previewBtn=$('#import-preview-btn');
 const progressBox=$('#import-progress'),bar=$('#import-bar'),progressText=$('#import-progress-text');
 let preview=null;
 const showError=msg=>{error.textContent=msg;};
 const resetPreview=()=>{preview=null;previewBox.innerHTML='';submit.disabled=true;};
 // 上传进度只有上传阶段有数字，服务器解析阶段只能给不确定态，别写成假的 100%
 const setProgress=(ratio,text)=>{progressBox.hidden=false;bar.style.width=Math.round((ratio??0)*100)+'%';bar.classList.toggle('indeterminate',ratio==null);progressText.textContent=text;};
 const hideProgress=()=>{progressBox.hidden=true;bar.classList.remove('indeterminate');};
 // 先看本地能查的：扩展名和体积。等到 50MB 传完再被服务器拒掉，用户已经白等一分钟
 const checkFile=file=>{
  if(!file)return '请先选择文件';
  const lower=file.name.toLowerCase();
  if(IMPORT_EXTS.every(ext=>!lower.endsWith(ext)))return `不支持 ${lower.slice(lower.lastIndexOf('.'))} 文件，请导出为 txt / csv / json / zip`;
  if(file.size>IMPORT_MAX_BYTES)return `文件 ${(file.size/1048576).toFixed(1)}MB，超过 50MB 上限，请先拆分`;
  return '';
 };
 $('#import-file').onchange=e=>{
  const file=e.target.files[0];const box=$('#import-file-name');
  if(box)box.textContent=file?file.name:'支持微信、QQ、抖音等导出的聊天记录；zip 可带图片';
  resetPreview();hideProgress();error.textContent='';
  const bad=file?checkFile(file):'';
  if(bad){showError(bad);previewBtn.disabled=true;return;}
  previewBtn.disabled=false;
  if(file)showError('');
 };
 previewBtn.onclick=async()=>{
  const file=$('#import-file').files[0];
  const bad=checkFile(file);if(bad){showError(bad);return;}
  showError('');previewBtn.disabled=true;previewBtn.textContent='解析中…';
  previewBox.innerHTML='<p class="meta">正在解析…</p>';
  const data=new FormData();data.append('file',file);
  setProgress(null,'正在上传并解析…');
  try{
   preview=await postForm('/imports/preview',data,
    r=>setProgress(r,`上传中 ${Math.round(r*100)}%`));
   hideProgress();
   const range=preview.start_at?`${dateLabel(preview.start_at)} ~ ${dateLabel(preview.end_at)}`:'时间未知';
   previewBox.innerHTML=`<div class="import-preview-box"><p>识别到 <strong>${preview.count}</strong> 条记录 · ${range}</p><p class="meta">参与人：${preview.participants.map(esc).join('、')||'未识别'}</p>${preview.media_count?`<p class="meta">其中 ${preview.media_count} 张图片会一并导入</p>`:''}${selectField('这里哪个昵称是我（显示在右侧）','me',preview.participants.map(p=>[p,p]),preview.participants[0]||'')}</div>`;
   submit.disabled=false;
  }catch(e){
   resetPreview();hideProgress();showError(e.message);
  }finally{previewBtn.disabled=false;previewBtn.textContent='解析预览';}
 };
 form.onsubmit=async e=>{
  e.preventDefault();
  if(!preview){showError('请先点「解析预览」确认内容');return;}
  const file=$('#import-file').files[0];
  const bad=checkFile(file);if(bad){showError(bad);return;}
  showError('');submit.disabled=true;submit.textContent='导入中…';
  const data=new FormData();data.append('file',file);
  data.append('platform',form.platform.value);data.append('title',form.title.value);
  data.append('me',form.me?form.me.value:'');
  setProgress(0,'上传中 0%');
  try{
   const result=await postForm('/imports',data,r=>{
    if(r>=1)setProgress(null,`已上传完，正在写入 ${preview.count} 条记录…`);
    else setProgress(r,`上传中 ${Math.round(r*100)}%`);
   });
   hideProgress();
   state.importId=result.id;closeModal();await refresh();navigate('imports');
   toast(`已导入 ${result.count} 条聊天记录${result.media_count?`，含 ${result.media_count} 张图片`:''}`);
  }catch(err){
   hideProgress();showError(err.message);
  }finally{submit.disabled=false;submit.textContent='确认导入';}
 };
}

function calDetailHTML(){
 const [y,m]=state.calMonth.split('-').map(Number);
 const days=state.calDays||{},person=id=>state.me.users.find(u=>u.id===id);
 const selected=state.calSelected;
 if(!selected)return `<div class="card cal-detail-card cal-detail-empty">${icon('calendar')}<p>点日历上的某一天，看看那天我们一起记下了什么。</p></div>`;
 const sel=days[selected]||null;
 const wd='日一二三四五六'[new Date(y,m-1,Number(selected)).getDay()];
 const rows=[
  ...((sel&&sel.anniversaries)||[]).map(a=>`<div class="otd-item"><span class="otd-year">纪念</span><button class="link-btn" data-action="otd-detail" data-id="${a.id}">${esc(a.title)}</button></div>`),
  ...((sel&&sel.moods)||[]).map(md=>`<div class="otd-item"><span class="otd-year">心情</span><span class="meta">${esc(person(md.author)?.name||'')}: ${esc(md.emoji)}</span></div>`),
  ...((sel&&sel.posts)||[]).map(p=>`<div class="otd-item"><span class="otd-year">动态</span><button class="link-btn" data-action="otd-detail" data-id="${p.id}">${esc(p.title||'一份回忆')}</button></div>`),
  ...((sel&&sel.checks&&sel.checks.length)?[`<div class="otd-item"><span class="otd-year">打卡</span><span class="meta">${sel.checks.length} 人完成</span></div>`]:[])
 ].join('');
 return `<div class="card cal-detail-card"><div class="cal-detail-head"><strong>${m} 月 ${Number(selected)} 日</strong><span>${y} 年 · 周${wd}</span></div>${rows||'<p class="meta">这一天还空着，留一段空白也挺好。</p>'}</div>`;
}
function calendarPage(){
 if(!state.calMonth){const d=new Date();state.calMonth=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');}
 const [y,m]=state.calMonth.split('-').map(Number);
 const first=new Date(y,m-1,1),start=first.getDay(),daysInMonth=new Date(y,m,0).getDate();
 const cells=[];for(let i=0;i<start;i++)cells.push('');
 for(let d=1;d<=daysInMonth;d++)cells.push(String(d).padStart(2,'0'));
 const days=state.calDays||{};
 const selected=state.calSelected;
 const t=today(),todayDay=t.startsWith(`${y}-${String(m).padStart(2,'0')}`)?String(Number(t.slice(8))):'';
 /* 四种标记四种颜色，图例和格子里的小圆点共用这一份，改色只改这里 */
 const DOT_KINDS=[['anniversaries','var(--primary)','纪念日'],['posts','var(--primary-dark)','动态'],['moods','var(--green)','心情'],['checks','var(--amber)','打卡']];
 const activeDays=Object.keys(days).filter(k=>{const info=days[k];return info&&DOT_KINDS.some(([key])=>info[key]&&info[key].length);}).length;
 const weekHtml=ws=>ws.map((w,i)=>`<span class="cal-week${i===0||i===6?' is-end':''}">${w}</span>`).join('');
 const cellsHtml=cells.map(d=>{
  if(!d)return '<span class="cal-blank"></span>';
  const info=days[d],wd=(start+Number(d)-1)%7;
  const dots=info?DOT_KINDS.filter(([k])=>info[k]?.length).map(([k,c,label])=>`<i class="cal-dot" style="background:${c}" title="${label}"></i>`).join(''):'';
  return `<button type="button" class="cal-day${selected===d?' selected':''}${info?' has-events':''}${String(Number(d))===todayDay?' is-today':''}${wd===0||wd===6?' is-end':''}" data-action="cal-day" data-id="${d}" aria-label="${m} 月 ${Number(d)} 日${info?'，有记录':''}"><span class="cal-num">${Number(d)}</span><span class="cal-dots">${dots}</span></button>`;
 }).join('');
 return `<div class="calendar-page">${heading('共同年历','重要的日子，一眼看清。','')}
 <div class="cal-bar"><div class="cal-bar-title"><strong>${m} 月</strong><span>${y} 年 · ${activeDays?`记了 ${activeDays} 天`:'还空着'}</span></div><div class="cal-bar-nav"><button type="button" class="cal-nav" data-action="cal-prev" aria-label="上个月">‹</button><button type="button" class="cal-today" data-action="cal-today">今天</button><button type="button" class="cal-nav" data-action="cal-next" aria-label="下个月">›</button></div></div>
 <div class="cal-board"><div class="cal-weekrow">${weekHtml(['日','一','二','三','四','五','六'])}</div><div class="calendar-grid">${cellsHtml}</div></div>
 <p class="cal-legend">${DOT_KINDS.map(([,c,label])=>`<span class="cal-legend-item"><i style="background:${c}"></i>${label}</span>`).join('')}<span class="cal-legend-hint">点一格看看那天</span></p>
 <div id="cal-detail">${calDetailHTML()}</div></div>`;
}
const toolsList=[['calendar','🗓️','共同年历','重要的日子，一眼看清'],['anniversary','📅','纪念日','每个重要的日子，都认真对待'],['quest','💫','恋爱清单','一起做完这些小事，就是我们的故事'],['wish','✨','共同愿望','把一起想做的事，一件件实现'],['ledger','💰','共同账本','为了彼此花过的钱，也是一段回忆'],['personal-wish','💝','个人心愿','对方看得到心愿名称，输入一次密码后就能读到内容'],['mood','🌤','心情手记','晴天雨天，都想陪着你'],['note','💌','悄悄留言','有些喜欢，值得慢慢读'],['question','💭','情侣问答','每天再多了解彼此一点'],['music','🎵','音乐','一起听歌，收藏喜欢的旋律'],['habit','🌱','共同打卡','和你一起，成为更好的我们']];
function togetherPage() {
 if(state.tab==='peer-report'&&typeof peerHubPage==='function')return peerHubPage();
 if(state.tab==='trips'&&typeof tripsPage==='function')return tripsPage();
 if(state.tab==='calendar')return calendarPage();
 if(state.tab==='personal-wish')return personalWishPage();
 if(state.tab==='quest')return questPage();
 if(state.tab==='ledger')return ledgerPage();
 if(state.tab==='period')return periodPage();
 if(state.tab==='period-analysis')return periodAnalysisPage();
 if(state.tab==='music')return musicPage();
 if(state.tab){const meta=toolsList.find(x=>x[0]===state.tab);if(meta)return `${heading(meta[2],meta[3],'new-'+state.tab,'添加'+({anniversary:'纪念日',wish:'愿望',mood:'心情',note:'留言',question:'问题',habit:'目标'}[state.tab]))}${state.tab==='question'?'<p class="hint">可以写下自己的问题，也可以从内置题目里挑一个。双方回答后才揭晓彼此的答案。</p>':''}${recordsOf(state.tab).length?recordsOf(state.tab).map(recordCard).join(''):empty('给我们，多一点小小的仪式感',meta[3],'new-'+state.tab,'现在开始')}`;}
 const row=(attr,tone,ico,title,sub)=>`<button type="button" class="apple-row" ${attr}><span class="apple-row-icon ${tone}">${icon(ico)}</span><span class="apple-row-body"><strong>${title}</strong><small>${sub}</small></span>${icon('arrow').replace('class="icon"','class="apple-row-arrow"')}</button>`;
 return `${heading('关于我们','把喜欢落在实处，把日子过成纪念。')}
  <div class="tools-grid" style="margin-bottom:12px">
   <button type="button" class="tool-card tool-card-wide" data-action="tool-period"><span class="tool-emoji">🌸</span><span class="tool-wide-copy"><h3>生理期</h3><p>记下周期与分析，把照顾提前一点</p></span><span class="tool-wide-go">${icon('arrow')}</span></button>
   <button type="button" class="tool-card tool-card-wide" data-action="peer-go" data-id="today"><span class="tool-emoji">📍</span><span class="tool-wide-copy"><h3>报备中心</h3><p>今日状态、轨迹足迹、手机使用与隐私设置</p></span><span class="tool-wide-go">${icon('arrow')}</span></button>
  </div>
  <h2 class="apple-group-title">日常互动</h2>
  <div class="apple-group">
   ${row('data-action="tool-anniversary"','tone-rose','calendar','纪念日','每个重要的日子，都认真对待')}
   ${row('data-action="tool-calendar"','tone-coral','calendar','共同年历','重要的日子，一眼看清')}
   ${row('data-action="tool-mood"','tone-amber','smile','心情手记','晴天雨天，都想陪着你')}
   ${row('data-action="tool-note"','tone-pink','chat','悄悄留言','有些喜欢，值得慢慢读')}
   ${row('data-action="tool-wish"','tone-purple','star','共同愿望','把一起想做的事，一件件实现')}
   ${row('data-action="tool-question"','tone-indigo','info','情侣问答','每天再多了解彼此一点')}
   ${row('data-action="tool-habit"','tone-emerald','check','共同打卡','和你一起，成为更好的我们')}
  </div>
  <h2 class="apple-group-title">计划与回忆</h2>
  <div class="apple-group">
   ${row('data-action="tool-quest"','tone-rose','heart','恋爱清单','一起做完这些小事，就是我们的故事')}
   ${row('data-action="tool-trips"','tone-teal','location','双人旅记','路线、地图、花费、行李与回忆')}
   ${row('data-action="tool-ledger"','tone-emerald','transfer','共同账本','共同/个人范围切换与账单文本解析')}
   ${row('data-action="tool-music"','tone-sky','music','音乐','歌单、歌词、收藏与在线设置')}
   ${row('data-nav="watch"','tone-indigo','film','一起看','房间同步播放、片源与来源管理')}
   ${row('data-nav="dashboard"','tone-blue','grid','数据看板','我们的点滴，都在这里')}
   ${row('data-nav="weekly"','tone-amber','clock','回忆周报','把这一周，收进一封信')}
  </div>
  <h2 class="apple-group-title">回忆与扩展（含网页独有）</h2>
  <div class="apple-group">
   ${row('data-nav="memories"','tone-pink','star','我们的回忆','共同回忆、故事辑与年度回顾')}
   ${row('data-nav="imports"','tone-slate','book','聊天记录导入（Web 独有）','导入微信 / QQ / 抖音聊天记录')}
   ${row('data-nav="figure"','tone-purple','camera','情侣摆拍参考','照着姿势参考，拍一张')}
  </div>`;
}
/* 恋爱清单：对齐「小恩爱 200+ 件小事」的思路，但只用 40 条精选做引子，
   不批量灌库——清单是两个人的，不是产品的。 */
const QUEST_IDEAS=[
 ['日常','一起做一顿完整的早餐'],['日常','互换一天的家务'],['日常','一起逛一次菜市场'],['日常','给对方读一段书'],
 ['日常','一起养一盆植物'],['日常','写一封手写信给对方'],['日常','一起拍一组生活照'],['日常','给对方剪一次指甲'],
 ['旅行','一起看一次日出'],['旅行','一起看一次日落'],['旅行','去一次海边踩水'],['旅行','坐一次绿皮火车'],
 ['旅行','在陌生的城市迷路一次'],['旅行','一起看一场livehouse'],['旅行','去一次露营看星星'],['旅行','拍一张跳起来的合照'],
 ['美食','一起做一次火锅'],['美食','一起排队买一次网红小吃'],['美食','互相喂对方吃一样没吃过的'],['美食','一起去一次夜市'],
 ['美食','一起烤一次蛋糕'],['美食','记住对方最爱的三道菜'],['美食','一起喝到微醺'],['美食','给对方做一次生日面'],
 ['约会','看一场电影并牵着手'],['约会','一起去一次游乐园'],['约会','一起逛一次美术馆'],['约会','去一次城市最高的地方'],
 ['约会','一起看一次烟花'],['约会','重走第一次见面的路'],['约会','一起唱一次KTV'],['约会','雨天共撑一把伞'],
 ['生活','一起做一次体检'],['生活','一起存一笔旅行基金'],['生活','一起布置一次房间'],['生活','一起过完一个没有手机的晚上'],
 ['生活','一起吵一架然后和好'],['生活','一起制定一次年度计划'],['生活','互相写一份「喜欢你的十件事」'],['生活','一起看完一部很长的剧'],
];

/* 情侣问答题库：40+ 条，分回忆/默契/未来/趣味四组。
   问题表单里用 optgroup 分组展示，比平铺 select 好扫。 */
const QUESTION_BANK=[
  ['回忆',['第一次心动，是哪个瞬间？','如果可以重温一天，你会选哪天？','你记得我说过最温柔的话是哪句？','我们第一次见面，你心里在想什么？','你最想封存的一个我们共同的瞬间是？','我做过最让你感动的事是什么？','你记得我们第一次吵架是为什么吗？','有没有一个瞬间，你觉得"就是TA了"？','我们之间最默契的一次不用说话的经历是？','你最想回到我们关系的哪个阶段？']],
  ['默契',['什么样的陪伴让你最有安全感？','你觉得我们最像的地方是什么？','如果用一个词形容我们的关系，会是什么？','你觉得我最懂你的时候是什么时候？','我们之间最不需要解释就能懂的事是什么？','你觉得我们在一起后，彼此最大的变化是？','你最欣赏我性格里的哪一点？','你觉得我们最互补的地方在哪？','如果我们的默契值满分是100，现在你打几分？','你觉得我们最不像情侣的地方是什么？']],
  ['未来',['今年最想和我一起完成什么事？','如果明年我们可以去任何地方，你最想去哪？','你觉得十年后的我们会是什么样子？','你最想和我一起学的新技能是什么？','如果我们有一个只属于我们的传统，你希望是什么？','你最想和我一起完成的三个愿望是？','你觉得我们未来最需要一起面对的挑战是什么？','如果时间可以倒流但只能改一件事，你会改什么？','你最想和我一起过的一个节日是？','你觉得我们在一起最应该坚持的习惯是？']],
  ['趣味',['如果我是一种动物，你觉得我是什么？','你觉得我喝醉之后最可爱的地方是？','如果我们要一起拍一部电影，你最想演什么角色？','你觉得我最像哪种食物？','如果我们要一起开一家店，你最想开什么？','你觉得我最应该改掉的一个坏习惯是？','如果我们要一起学一门乐器，你最想学什么？','你觉得我最应该在公众场合少做的事是？','如果我们要一起做一个短视频，你最想拍什么？','你觉得我最应该尝试的一件新事物是？']],
];
const money=n=>'¥'+Number(n||0).toFixed(2);

 function questPage(){
 const items=recordsOf('quest').slice().sort((a,b)=>(a.body.done?1:0)-(b.body.done?1:0));
 const done=items.filter(r=>r.body.done).length,total=items.length,pct=total?Math.round(done/total*100):0;
 const back='';
 const progress=total?`<section class="card"><div class="section-heading"><h2>💫 一起完成 ${done} / ${total}</h2></div><div class="stat-bar big"><i style="width:${pct}%"></i></div><p class="meta">${pct}% · ${pct>=100?'全部做完了，可以写新的清单了':pct>=50?'已经过半，继续':'慢慢来，一件一件做'}</p></section>`:'';
 const ideas=QUEST_IDEAS.filter(([,t])=>!items.some(r=>r.body.title===t));
 const ideaBlock=`<details class="card"><summary style="cursor:pointer;font-weight:600">没灵感？从精选清单里挑（剩余 ${ideas.length} 条）</summary><div class="tabs" style="flex-wrap:wrap;margin-top:12px">${ideas.length?ideas.map(([c,t])=>`<button data-action="add-quest" data-title="${esc(t)}" data-cat="${esc(c)}">＋ ${esc(t)}</button>`).join(''):'<p class="meta">精选清单已经全部添加过了。</p>'}</div></details>`;
 const customBlock=`<section class="card"><div class="section-heading"><h2>写下你们自己的</h2></div><form id="quest-custom-form" class="quest-custom-form"><div class="quest-input-row"><input id="quest-custom-input" placeholder="想一起做的一件小事…" maxlength="80" required><button type="submit" class="button primary small">${icon('plus')} 加入</button></div><p class="small-note">自定义的小事会标记「自定义」，和精选清单分开展示。</p></form></section>`;
 return `${heading('恋爱清单','一件小事，也是一个故事。','new-quest','添加小事','heart')}${back}${progress}${items.length?items.map(recordCard).join(''):empty('清单还空着','从下面挑几件，或者写下你们自己的。','new-quest','添加第一件小事')}${customBlock}${ideaBlock}`;
}

function ledgerPage(){
 const scope=state.ledgerScope==='mine'?'mine':'shared';
 const rawItems=recordsOf('ledger').slice().sort((a,b)=>String(b.body.date||'').localeCompare(String(a.body.date||'')));
 const items=scope==='mine'?rawItems.filter(r=>r.body.scope==='mine'&&r.author===state.me.user.id):rawItems.filter(r=>r.body.scope!=='mine');
 const nowMonth=today().slice(0,7);
 const month=state.ledgerMonth||nowMonth;
 const inMonth=items.filter(r=>String(r.body.date||'').slice(0,7)===month);
 const sum=rows=>rows.reduce((s,r)=>s+Number(r.body.amount||0),0);
 const monthTotal=sum(inMonth),allTotal=sum(items);
 const byUser=state.me.users.map(u=>({u,v:sum(inMonth.filter(r=>r.author===u.id))}));
 const allByUser=state.me.users.map(u=>({u,v:sum(items.filter(r=>r.author===u.id))}));
 const byCat={};inMonth.forEach(r=>{const k=r.body.category||'其他';byCat[k]=(byCat[k]||0)+Number(r.body.amount||0);});
 const cats=Object.entries(byCat).sort((a,b)=>b[1]-a[1]);
 const catPeak=Math.max(1,...cats.map(c=>c[1]));
 const trend=[];
 for(let i=5;i>=0;i--){
  const d=new Date(month+'-01T00:00:00');d.setMonth(d.getMonth()-i);
  const key=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');
  trend.push({key,label:(d.getMonth()+1)+'月',total:sum(items.filter(r=>String(r.body.date||'').slice(0,7)===key))});
 }
 const trendPeak=Math.max(1,...trend.map(t=>t.total));
 const [yy,mm]=month.split('-');
 const monthLabel=`${yy} 年 ${Number(mm)} 月`;
 const switcher=`<div class="ledger-month-switch"><button class="icon-btn" data-action="ledger-month" data-delta="-1" aria-label="上个月">${icon('back')}</button><strong>${monthLabel}${month===nowMonth?' · 本月':''}</strong><button class="icon-btn" data-action="ledger-month" data-delta="1" aria-label="下个月"${month>=nowMonth?' disabled':''}>${icon('arrow')}</button></div>`;
 const scopeBar=`<div class="subpage-bar"><div class="seg-toggle"><button type="button" class="${scope==='shared'?'active':''}" data-action="ledger-scope" data-id="shared">共同账单</button><button type="button" class="${scope==='mine'?'active':''}" data-action="ledger-scope" data-id="mine">我的账单</button></div><button type="button" class="button soft small" data-action="ledger-auto-parse">自动记账解析</button></div>`;
 const summary=items.length?`<section class="card"><div class="section-heading"><h2>💰 ${scope==='mine'?'我的账单':'共同账本'}</h2>${switcher}</div><div class="stats-hero" style="grid-template-columns:repeat(2,minmax(0,1fr));margin:0 0 6px"><div class="stat-card"><span>${month===nowMonth?'本月':Number(mm)+' 月'}花了</span><strong>${money(monthTotal)}</strong></div><div class="stat-card"><span>累计记录</span><strong>${money(allTotal)}</strong></div></div><div class="ledger-meta">这个月 ${inMonth.length} 笔${inMonth.length?'':'，还没记过'}</div>${scope==='shared'?byUser.map(x=>`<div class="stat-row"><span>${esc(x.u.name)}</span><div class="stat-bar"><i style="width:${monthTotal?Math.round(x.v/monthTotal*100):0}%"></i></div><b>${money(x.v)}</b></div>`).join('')+'<p class="small-note">这个月谁付的；合计 '+money(monthTotal)+'。</p>':''}<div class="section-heading" style="margin-top:14px"><h2>最近六个月</h2></div><div class="ledger-trend">${trend.map(t=>`<div class="ledger-trend-col${t.key===month?' active':''}"><span class="lt-amount">${t.total?'¥'+Math.round(t.total):''}</span><div class="lt-bar"><i style="height:${Math.max(t.total?6:2,Math.round(t.total/trendPeak*100))}%"></i></div><span class="lt-label">${t.label}</span></div>`).join('')}</div>${scope==='shared'?`<div class="section-heading" style="margin-top:14px"><h2>累计谁花得多</h2></div>${allByUser.map(x=>`<div class="stat-row"><span>${esc(x.u.name)}</span><div class="stat-bar"><i style="width:${allTotal?Math.round(x.v/allTotal*100):0}%"></i></div><b>${money(x.v)}</b></div>`).join('')}`:''}${cats.length?`<div class="section-heading" style="margin-top:14px"><h2>花在哪</h2></div>${cats.map(([k,v])=>`<div class="stat-row"><span>${esc(k)}</span><div class="stat-bar"><i style="width:${Math.round(v/catPeak*100)}%"></i></div><b>${money(v)}</b></div>`).join('')}`:''}</section>`:'';
 return `${heading('共同账本','一起花的钱，也是共同生活的一部分。','new-ledger','记一笔','book')}${scopeBar}${summary}${items.length?items.map(recordCard).join(''):empty('账本还是空的','可以手动记一笔，或粘贴支付文本自动解析。','new-ledger','记第一笔')}`;
}

/* ── 生理期：已拆分到 static/period.js（原 1846–2667 行）── */


/* ── 音乐页：已拆分到 static/music.js（原 1249–1279 行）── */

function personalWishPage(){const wishes=recordsOf('personal_wish');return `${heading('个人心愿','写下的人可以直接回看，对方输入一次密码后就能一直看到。','new-personal-wish','许下心愿','heart')}<p class="hint">心愿名称彼此可见。密码至少 6 位（建议纯数字），每条心愿都要不同；告诉对方后，对方解锁一次即可永久查看。</p>${wishes.length?wishes.map(personalWishCard).join(''):empty('留一份只差密码就能打开的心愿','对方能看见心愿名称，具体内容仍由你掌握。','new-personal-wish','许下第一份心愿')}`;}
function dashboardPage(){
 const d=state.dashboard;
 const back='';
 if(!d)return `${heading('数据看板','我们的点点滴滴，都在这里。')}${back}<p class="hint">正在整理数据…</p>`;
 const months=d.months||[],peak=Math.max(1,...months.map(m=>m.count));
 const bars=months.length?months.map(m=>`<div class="bar" title="${esc(m.month)} · ${m.count} 条"><i style="height:${Math.max(4,Math.round(m.count/peak*100))}%"></i><span>${Number(m.month.slice(5))}月</span></div>`).join(''):'<p class="meta">还没有记录，写下第一条就会出现在这里。</p>';
 const total=Math.max(1,d.total||0);
 const kinds=Object.entries(d.by_kind||{}).filter(([k])=>kindLabel[k]).sort((a,b)=>b[1]-a[1]);
 const kindRows=kinds.length?kinds.map(([k,n])=>`<div class="stat-row"><span>${kindLabel[k]}</span><div class="stat-bar"><i style="width:${Math.round(n/total*100)}%"></i></div><b>${n}</b></div>`).join(''):'<p class="meta">还没有记录。</p>';
 const moods=Object.entries(d.moods||{}).sort((a,b)=>b[1]-a[1]),peakMood=Math.max(1,...moods.map(x=>x[1]));
 const moodRows=moods.length?moods.map(([e,n])=>`<div class="mood-stat"><span class="mood-emoji">${esc(e)}</span><div class="stat-bar"><i style="width:${Math.round(n/peakMood*100)}%"></i></div><b>${n}</b></div>`).join(''):'<p class="meta">还没有心情记录。</p>';
 const wn=d.wishes_total||0,wd=d.wishes_done||0,wp=wn?Math.round(wd/wn*100):0;
 return `${heading('数据看板','把日子过成数据，也过成回忆。')}${back}<div class="stats-hero"><div class="stat-card"><span>在一起</span><strong>${d.days_together==null?'—':d.days_together}<em>天</em></strong></div><div class="stat-card"><span>共同记录</span><strong>${d.total}<em>条</em></strong></div><div class="stat-card"><span>照片</span><strong>${d.photos}<em>张</em></strong></div><div class="stat-card"><span>互动</span><strong>${(d.likes||0)+(d.comments||0)}<em>次</em></strong></div></div><div class="grid-2"><section class="card"><div class="section-heading"><h2>${icon('book')} 最近一年</h2></div><div class="bars">${bars}</div><p class="small-note">每个月写下的记录条数</p></section><section class="card"><div class="section-heading"><h2>${icon('heart')} 愿望进度</h2></div>${wn?`<p class="meta">已实现 <strong>${wd}</strong> / ${wn} 个共同愿望</p><div class="stat-bar big"><i style="width:${wp}%"></i></div><p class="small-note">完成度 ${wp}%</p>`:'<p class="meta">还没有共同愿望，去许一个吧。</p>'}</section></div><div class="grid-2"><section class="card"><div class="section-heading"><h2>记录构成</h2></div>${kindRows}</section><section class="card"><div class="section-heading"><h2>心情分布</h2></div>${moodRows}</section></div><section class="card"><div class="section-heading"><h2>${icon('chat')} 互动小结</h2></div><div class="stats-hero" style="grid-template-columns:repeat(2,minmax(0,1fr));margin:0"><div class="stat-card"><span>喜欢</span><strong>${d.likes||0}<em>次</em></strong></div><div class="stat-card"><span>留言与评论</span><strong>${d.comments||0}<em>条</em></strong></div></div><p class="small-note">私密日记、草稿与定时惊喜只统计你自己的，另一半看不到；这里的数字只包含你能看到的内容。</p></section>`;
}
function weeklyPage(){
 const w=state.weekly;
 const back='';
 if(!w)return `${heading('回忆周报','把这一周，收进一封小小的信。')}${back}<p class="hint">正在整理这一周…</p>`;
 const off=w.offset||0,short=d=>d.slice(5).replace('-','.');
 const delta=w.delta>0?`比上一周多写了 ${w.delta} 条`:w.delta<0?`比上一周少了 ${-w.delta} 条`:'和上一周一样多';
 const streakLine=w.streak>0?`🔥 已连续记录 ${w.streak} 天`:(w.last_record_days_ago!=null?`上次记录在 ${w.last_record_days_ago} 天前`:'还没有开始记录');
 const kinds=Object.entries(w.by_kind||{}).filter(([k])=>kindLabel[k]).sort((a,b)=>b[1]-a[1]),total=Math.max(1,w.total||0);
 const kindRows=kinds.length?kinds.map(([k,n])=>`<div class="stat-row"><span>${kindLabel[k]}</span><div class="stat-bar"><i style="width:${Math.round(n/total*100)}%"></i></div><b>${n}</b></div>`).join(''):'<p class="meta">这一周还没有记录。</p>';
 const moods=Object.entries(w.moods||{}).sort((a,b)=>b[1]-a[1]),peak=Math.max(1,...moods.map(x=>x[1]));
 const moodRows=moods.length?moods.map(([e,n])=>`<div class="mood-stat"><span class="mood-emoji">${esc(e)}</span><div class="stat-bar"><i style="width:${Math.round(n/peak*100)}%"></i></div><b>${n}</b></div>`).join(''):'<p class="meta">这一周还没有心情记录。</p>';
 return `${heading('回忆周报','把这一周，收进一封小小的信。')}${back}<div class="tabs week-switch"><button data-action="week-prev">← 上一周</button><span class="week-range">${w.start.slice(0,4)} 年 · ${short(w.start)} – ${short(w.end)}</span><button data-action="week-next" ${off>=0?'disabled':''}>下一周 →</button></div><section class="card week-hero"><h2>${esc(w.message)}</h2><p class="meta">${esc(delta)}${w.top_mood?` · 这周最常见的心情是 ${esc(w.top_mood)}`:''}<br><strong style="color:var(--accent)">${esc(streakLine)}</strong></p></section><div class="stats-hero"><div class="stat-card"><span>记录</span><strong>${w.total}<em>条</em></strong></div><div class="stat-card"><span>有记录的天数</span><strong>${w.days_active}<em>天</em></strong></div><div class="stat-card"><span>照片</span><strong>${w.photos}<em>张</em></strong></div><div class="stat-card"><span>互动</span><strong>${(w.likes||0)+(w.comments||0)}<em>次</em></strong></div></div><div class="grid-2"><section class="card"><div class="section-heading"><h2>这一周写了什么</h2></div>${kindRows}</section><section class="card"><div class="section-heading"><h2>心情分布</h2></div>${moodRows}</section></div>${w.highlights.length?`<div class="section-heading"><h2>${icon('heart')} 本周精选</h2></div>${w.highlights.map(recordCard).join('')}`:empty('这一周的信封还是空的','写下一点什么，下一封周报就会有了。','compose','记录此刻')}<div class="inline-actions" style="margin-top:16px">${button('复制文字版','week-copy','small soft','download')}</div>`;
}
/* ── 链路检测 ──────────────────────────────────────────────────────────
   多线路的真实探测能力在原生层（MainActivity.probeAll），网页侧拿不到，
   所以 App 内走 LinkBridge 插件；浏览器里退化成 fetch 打点 —— 跨域用
   mode:'no-cors' 拿不到状态码，但能区分「连上了」和「压根没连上」，够判死活。
   切换线路只在 App 内可用：换域要重种登录 cookie，那是原生层的活。

   ⚠️ 浏览器里跨域打点有两个死穴，以前没处理，表现出来就是「只有本网址可达」：
   ① CSP 的 connect-src 只写了 'self' → fetch 直接被拦，报错在控制台，页面上
      只剩「不可达」。现在服务端按 SPACE_ROUTES 把四条线路的 origin 都放通了；
   ② fetch 没有默认超时，线路挂着不响应会一直等，整页卡在「检测中」。加 8s abort。 */
let BROWSER_ROUTES=[
 {name:'Cloudflare 隧道',url:'https://love.yangyuhui.xyz/'},
 {name:'节点小宝',url:'https://love-space.iepose.cn/'},
 {name:'腾讯云 CloudBase',url:'https://love.350921.xyz/'},
 {name:'Lucky 直连',url:'https://love-space.yangyuhui.xyz:4019/'},
 {name:'内网直连',url:'http://192.168.31.95:1314/'}];
/* 服务端才是线路清单的权威来源（app/config.py: SPACE_ROUTES）。
   拿到就覆盖本地这份兜底清单，省得改一处漏两处。 */
async function loadRoutes(){
 try{
  const res=await fetch('/api/routes',{cache:'no-store'});
  if(!res.ok)return;
  const data=await res.json();
  const list=(data?.routes||[]).filter(r=>r&&r.url);
  if(list.length)BROWSER_ROUTES=list.map(r=>({name:r.name||r.url,url:r.url}));
 }catch{}
}
const PROBE_ABORT_MS=8000;
function linkTone(ms){if(ms<0)return 'var(--muted)';if(ms<=300)return 'var(--green)';if(ms<=1200)return 'var(--amber)';return 'var(--danger)';}
function linkText(ms){return ms<0?'不可达':ms+' ms';}
function linkBridge(){return window.Capacitor?.Plugins?.LinkBridge||null;}
/* 桥不可靠：远程加载模式下 Capacitor 桥不保证注入，isNativeApp 统一定义在文件尾部。 */
/* 桥不在时的备用通道：主框架导航到自定义 scheme，原生 WebViewClient 的
   shouldOverrideUrlLoading 会截到并 return true（页面原地不动，不会弹错误页）。
   离线页的 lovespace://retry 就是这么工作的，已经验证过。 */
function nativeScheme(u){try{location.href='lovespace://'+u;}catch{}}
function linkCheckPage(){
 const rows=state.linkRoutes,native=isNativeApp();
 const body=!rows
  ?empty('还没有检测结果','点上面的「开始检测」，会依次测一遍每条线路的响应速度。')
  :`<div class="link-list">${rows.map(r=>`<div class="link-row${r.current?' is-current':''}">
      <div class="link-row-main"><strong>${esc(r.name)}</strong><small class="meta">${esc(String(r.url||'').replace(/^https?:\/\//,'').replace(/\/$/,''))}</small></div>
      <span class="link-ms" style="color:${linkTone(r.ms)}">${linkText(r.ms)}</span>
      ${r.current?'<span class="status-pill sent">当前</span>':(r.best?'<span class="status-pill">最快</span>':'')}
      ${r.current||!native?'':`<button class="link-use" data-action="link-use" data-id="${esc(r.url)}">切换</button>`}
    </div>`).join('')}</div>`;
 return `${heading('链路检测','看看现在哪条线路最快，也可以手动切换。')}
  <div class="inline-actions" style="margin:-6px 0 14px">
   <button class="button primary" data-action="link-probe" ${state.linkProbing?'disabled':''}>${icon('gear')} ${state.linkProbing?'检测中…':'开始检测'}</button>
  </div>
  <section class="card">${body}</section>
  <p class="hint">${native
    ?'检测在手机本地直接发起，不经过服务器；数值是访问 /api/status 的往返耗时。在这里切换后，下次打开 App 会直接走这条线路。平时不会自动切换——只有当页面超过 6 秒还加载不出来、或这条线路连不上时，才会自动择优换一条。'
    :'当前在浏览器里，只能测到「跨域是否连得上」，数值仅供参考；完整检测与线路切换请在 App 内操作。'}</p>`;
}
async function probeRoutesInBrowser(){
 const origin=location.origin;
 const out=await Promise.all(BROWSER_ROUTES.map(async r=>{
  const base=String(r.url||'').replace(/\/$/,''),same=base===origin;
  // 打 /api/status 而不是首页：体积小，且能顺带确认后端还活着。加时间戳避开缓存。
  const url=base+'/api/status?_p='+Date.now();
  const ctrl=typeof AbortController==='function'?new AbortController():null;
  const timer=ctrl?setTimeout(()=>ctrl.abort(),PROBE_ABORT_MS):null;
  const t0=performance.now();
  try{
   if(same)await fetch(url,{cache:'no-store',signal:ctrl?ctrl.signal:undefined});
   else await fetch(url,{mode:'no-cors',cache:'no-store',signal:ctrl?ctrl.signal:undefined});
   return {...r,ms:Math.round(performance.now()-t0),current:same,best:false};
  }catch{return {...r,ms:-1,current:same,best:false};}
  finally{if(timer)clearTimeout(timer);}
 }));
 const fastest=out.filter(r=>r.ms>=0).sort((a,b)=>a.ms-b.ms)[0];
 if(fastest)fastest.best=true;
 return out;
}
async function runLinkProbe(){
 if(state.linkProbing)return;
 state.linkProbing=true;renderPage();
 const bridge=linkBridge();
 if(!bridge&&isNativeApp()){
  /* 桥没注入但确实在 App 里：走 lovespace:// 协议通道，原生端现场探测
     完用 evaluateJavascript 回调 window.__lovespaceLinkProbe。
     挂 30 秒看门狗，防止原生端万一没接住时按钮永远「检测中」。 */
  clearTimeout(runLinkProbe._guard);
  runLinkProbe._guard=setTimeout(()=>{
   window.__lovespaceLinkProbe=null;
   state.linkProbing=false;renderPage();
   toast('检测超时，请再试一次');
  },30000);
  window.__lovespaceLinkProbe=(data)=>{
   clearTimeout(runLinkProbe._guard);
   window.__lovespaceLinkProbe=null;
   try{
    const routes=(data?.routes||[]).map(r=>({name:r.name,url:r.url,ms:Number(r.ms),current:Boolean(r.current),best:Boolean(r.best)}));
    if(!routes.length)throw new Error('没有取到线路信息');
    state.linkRoutes=routes;
    const alive=routes.filter(r=>r.ms>=0).length;
    toast(alive?`检测完成，${alive}/${routes.length} 条线路可用`:'所有线路都没连上，检查一下网络');
   }catch(e){
    toast(e?.message||'检测失败，请稍后再试');
   }
   state.linkProbing=false;renderPage();
  };
  nativeScheme('link-probe');
  return;
 }
 try{
  let routes;
  if(bridge){
   const res=await bridge.probe();
   routes=(res?.routes||[]).map(r=>({name:r.name,url:r.url,ms:Number(r.ms),current:Boolean(r.current),best:Boolean(r.best)}));
  }else{
   await loadRoutes();
   routes=await probeRoutesInBrowser();
  }
  if(!routes.length)throw new Error('没有取到线路信息');
  state.linkRoutes=routes;
  const alive=routes.filter(r=>r.ms>=0).length;
  toast(alive?`检测完成，${alive}/${routes.length} 条线路可用`:'所有线路都没连上，检查一下网络');
 }catch(e){
  toast(e?.message||'检测失败，请稍后再试');
 }finally{
  state.linkProbing=false;renderPage();
 }
}
async function useLinkRoute(url){
 const bridge=linkBridge();
 if(bridge){
  try{
   await bridge.use({url});
   toast('正在切换到新线路…');
  }catch(e){toast(e?.message||'切换失败');}
  return;
 }
 if(isNativeApp()){
  /* 桥没注入的备用通道：原生端 switchToRoute 接管，整页加载新线路 */
  nativeScheme('link-use?url='+encodeURIComponent(url));
  toast('正在切换到新线路…');
  return;
 }
 toast('切换线路需要在 App 内操作');
}
function onThisDayPage(){
 const day=state.otdDate||today().slice(5);
 const groups=state.otdData||[];
 return `${heading('历史上的今天','翻开往年的这一天，看看那时我们在做什么。')}
  <div class="subpage-bar">
   <input type="date" id="otd-date-input" value="${today().slice(0,4)}-${day}" style="width:auto;min-height:38px">
   <button type="button" class="chip-btn" data-action="otd-today">回到今天</button>
  </div>
  ${groups.length?groups.map(g=>`<section class="card"><h3>${g.is_today?'今天':esc(g.year+' 年')}</h3>${(g.items||[]).map(it=>`<button type="button" class="otd-item" data-action="otd-detail" data-id="${it.id}"><span class="otd-year">${esc(kindLabel[it.kind]||'记录')}</span><span class="otd-snippet">${esc(it.body?.title||it.body?.content||'查看详情')}</span></button>`).join('')}</section>`).join(''):`<section class="card">${empty('这一天还没有回忆','换一个日期看看，或今天写下一条新故事。')}</section>`}`;
}
function yearbookPage(){
 const d=state.yearbookData;
 return `${heading('年度回忆报告','把这一年的点点滴滴，整理成一本小年报。')}
  <div class="inline-actions" style="margin:-6px 0 14px">
   <button type="button" class="button soft small" data-nav="memories/annual">查看双人年度回忆</button>
  </div>
  <section class="card">${d?yearbookBody(d):'<p class="meta">正在整理年度回忆…</p>'}</section>`;
}
function memoriesPage(){
 const tab=state.tab||'list';
 const data=state.memoriesData||{};
 const items=data.items||data.stories||data.records||[];
 const tabs=`<div class="sub-tabs">
  <button type="button" class="${tab==='list'?'active':''}" data-nav="memories">全部回忆</button>
  <button type="button" class="${tab==='stories'?'active':''}" data-nav="memories/stories">回忆故事</button>
  <button type="button" class="${tab==='annual'?'active':''}" data-nav="memories/annual">年度回忆</button>
 </div>`;
 return `${heading('我们的回忆','跨年月翻看共同走过的温暖片段。')}${tabs}
  ${items.length?`<div class="grid-auto">${items.map(it=>`<article class="card"><h3>${esc(it.title||it.body?.title||it.label||it.date||'回忆片段')}</h3><p class="meta">${esc(it.date||it.subtitle||it.month||'')}</p>${it.snippet||it.content||it.body?.content?`<p class="card-text">${esc(it.snippet||it.content||it.body?.content)}</p>`:''}${it.id?`<div class="inline-actions"><button type="button" class="link-btn" data-action="otd-detail" data-id="${esc(it.id)}">查看详情 ${icon('arrow')}</button></div>`:''}</article>`).join('')}</div>`:`<section class="card">${empty('暂时没有可展示的回忆片段','多记录动态、照片与旅行，回忆辑会自动长出来。')}</section>`}`;
}
function profilePage(){
 const u=state.me.user;
 const paired=state.me.users.length>=2;
 return `${heading('账号资料','管理头像、昵称、密码与登录状态。')}
  <section class="card">
   <div class="card-header">${avatar(u.id)}<div><strong>${esc(u.name)}</strong><small>@${esc(u.username)} · ${u.admin?'空间管理员':'空间成员'}</small></div></div>
   <div class="inline-actions">
    <button type="button" class="button primary small" data-action="profile">编辑头像、昵称与密码</button>
    ${!paired?'<button type="button" class="button soft small" data-action="invite">邀请另一半入住</button>':''}
    <button type="button" class="button danger small" data-action="logout">退出登录</button>
   </div>
  </section>`;
}
function settingsSubpageMarkup(tab){
 const s=state.me.space||{};
 if(tab==='notify'){
  const perm=('Notification' in window)?Notification.permission:'unsupported';
  const permText={granted:'已允许',denied:'已拒绝',default:'尚未询问',unsupported:'浏览器不支持'}[perm]||perm;
  return `${heading('消息通知','管理浏览器通知权限与 Web Push 提醒。')}
   <div class="platform-note">${icon('info')}<span>Android 原生前台保活、小米/HyperOS 后台放行引导仅适用于原生 App；网页端使用浏览器通知与 Web Push。</span></div>
   <section class="card"><div class="section-heading"><h2>浏览器通知权限</h2><span class="status-pill ${perm==='granted'?'sent':'pending'}">${permText}</span></div>
   <div class="inline-actions"><button type="button" class="button primary small" data-nav="channels">管理 Web Push 与外部渠道</button></div></section>`;
 }
 if(tab==='export'){
  return `${heading('数据导出','打包下载你有权查看的记录、媒体与日历。')}
   <div class="apple-group">
    <a class="apple-row" href="/api/export" download><span class="apple-row-icon tone-blue">${icon('download')}</span><span class="apple-row-body"><strong>记录与媒体包（ZIP）</strong><small>导出可见记录与原始附件</small></span></a>
    <a class="apple-row" href="/api/export/markdown" download><span class="apple-row-icon tone-purple">${icon('book')}</span><span class="apple-row-body"><strong>Markdown 知识库（第二大脑）</strong><small>适合导入 Obsidian / Logseq</small></span></a>
    <a class="apple-row" href="/api/export/ics" download><span class="apple-row-icon tone-emerald">${icon('calendar')}</span><span class="apple-row-body"><strong>日历订阅（.ics）</strong><small>纪念日与计划可导入系统日历</small></span></a>
   </div>`;
 }
 if(tab==='invite'){
  return `${heading('邀请另一半入住','生成 24 小时一次性邀请链接。')}
   <section class="card"><p class="meta">仅在空间未满两人时可生成邀请链接。</p><div class="inline-actions"><button type="button" class="button primary small" data-action="invite">生成邀请链接</button></div></section>`;
 }
 if(tab==='space')return `${heading('空间信息','空间名称与相恋起始日期。')}<section class="card"><p class="meta">当前名称：<strong>${esc(s.name||'')}</strong> · 相恋日期：<strong>${esc(s.since||'未设置')}</strong></p><div class="inline-actions"><button type="button" class="button primary small" data-action="space">修改空间信息</button></div></section>`;
 if(tab==='theme')return `${heading('主题与外观','7 套内置主题、自定义色、深浅色、字号与减弱动画。')}<section class="card"><p class="meta">当前主题：<strong>${esc(themeMeta(s.theme,s.custom_color).name)}</strong></p><div class="inline-actions"><button type="button" class="button primary small" data-action="theme-form">打开主题设置</button></div></section>`;
 if(tab==='cover')return `${heading('主页背景','默认海岸手账插画或自定义合照封面与构图。')}<section class="card"><div class="inline-actions"><button type="button" class="button primary small" data-action="home-bg">更换主页背景</button><button type="button" class="button soft small" data-action="cover-crop">调整构图</button></div></section>`;
 if(tab==='chat-wallpaper')return `${heading('聊天背景','选择内置壁纸或自定义照片并调节暗度。')}<section class="card"><div class="inline-actions"><button type="button" class="button primary small" data-action="chat-bg">设置聊天背景</button></div></section>`;
 if(tab==='chat-bubble')return `${heading('聊天气泡','挑选聊天气泡皮肤与字色镜像。')}<section class="card"><div class="inline-actions"><button type="button" class="button primary small" data-action="chat-bubble">选择气泡皮肤</button></div></section>`;
 if(tab==='links')return linkCheckPage();
 return '';
}
function settingsPage() {
 if(state.tab){const sub=settingsSubpageMarkup(state.tab);if(sub)return sub;}
 const v=state.appVersion||{};
 const st=state.storage;
 const fmtSize=b=>b>=1073741824?(b/1073741824).toFixed(2)+' GB':(b/1048576).toFixed(1)+' MB';
 const isAdmin=!!state.me.user.admin;
 const row=(attr,tone,ico,title,sub)=>`<button type="button" class="apple-row" ${attr}><span class="apple-row-icon ${tone}">${icon(ico)}</span><span class="apple-row-body"><strong>${title}</strong>${sub?`<small>${sub}</small>`:''}</span>${icon('arrow').replace('class="icon"','class="apple-row-arrow"')}</button>`;
 const storageStrip=isAdmin&&st?`<button class="storage-strip" data-nav="backups"><span class="storage-strip-icon">${icon('gear')}</span><span class="storage-strip-body"><strong>已用 ${fmtSize(st.total||0)}</strong><small>可用 ${fmtSize(st.disk_free||0)} · ${st.record_count||0} 条记录 · ${st.media_count||0} 个媒体文件</small></span><span class="storage-strip-more">备份与存储 ${icon('arrow')}</span></button>`:'';
 return `${heading('设置','管理外观、连接、隐私与数据。')}
  <h2 class="apple-group-title">外观</h2>
  <div class="apple-group">
   ${row('data-nav="settings/space"','tone-rose','home','空间信息','名称与相恋日期')}
   ${row('data-nav="settings/theme"','tone-purple','sun','主题与外观','7 套配色、自定义色、深浅色与字号')}
   ${row('data-nav="settings/cover"','tone-amber','image','主页背景','海岸手账默认图或合照封面构图')}
   ${row('data-nav="settings/chat-wallpaper"','tone-sky','photo','聊天背景','聊天壁纸与暗度')}
   ${row('data-nav="settings/chat-bubble"','tone-pink','chat','聊天气泡','气泡皮肤与字色镜像')}
  </div>
  <h2 class="apple-group-title">连接与提醒</h2>
  <div class="apple-group">
   ${row('data-nav="channels"','tone-coral','bell','提醒渠道','10 种外部渠道与发送日志')}
   ${row('data-nav="settings/notify"','tone-amber','bell','消息通知','浏览器通知与 Web Push')}
   ${row('data-nav="settings/links"','tone-blue','transfer','线路与连接','多线路测速与连接状态')}
   ${row('data-action="tool-music"','tone-sky','music','在线音乐设置','在音乐页管理接口、登录与修复')}
  </div>
  <h2 class="apple-group-title">定位与陪伴</h2>
  <div class="apple-group">
   ${row('data-action="peer-go" data-id="settings"','tone-teal','location','报备设置','共享档位、常用地点、预设与审计')}
  </div>
  <h2 class="apple-group-title">数据与账号</h2>
  ${storageStrip}
  <div class="apple-group">
   ${row('data-nav="settings/export"','tone-emerald','download','数据导出','ZIP / Markdown / ICS 下载')}
   ${isAdmin?row('data-nav="backups"','tone-slate','gear','备份与存储','仅管理员可见 · 备份与清理未完成上传'):''}
   ${state.me.users.length<2?row('data-nav="settings/invite"','tone-rose','heart','邀请另一半入住','生成 24 小时一次性邀请链接'):''}
   ${row('data-nav="profile"','tone-indigo','edit','我的账号','头像、昵称、密码与退出')}
  </div>
  <h2 class="apple-group-title">关于</h2>
  <div class="apple-group">
   <div class="apple-row"><span class="apple-row-icon tone-rose">${icon('heart')}</span><span class="apple-row-body"><strong>恋爱空间 Web</strong><small>${v.version?('网页 v'+esc(v.version)+(state.apkVersion?' · APK v'+esc(state.apkVersion):'')):'加载中…'}</small></span></div>
   ${row('data-action="check-update"','tone-blue','info','检查更新','查看服务端版本与 APK 信息')}
   ${row('data-action="copy-apk-link"','tone-teal','download','复制 App 下载链接','发给对方或手机浏览器打开')}
   ${row('data-action="kb-diag"','tone-slate','gear','复制键盘诊断数据','排查移动端输入法高度问题')}
  </div>`;
}
function personalPage() {
 const tab=state.tab||'diary',tabs=[['diary','私密日记'],['draft','草稿箱'],['surprise','定时惊喜'],['trash','回收站'],['personal-wish','个人心愿']];
 let content='';
 if(tab==='settings')return settingsPage();
 if(tab==='personal-wish')content=personalWishPage();
 else if(tab==='trash')content=`<p class="hint">回收站里的内容不会自动删除，你可以随时恢复自己的记录。</p>${(state.trash||[]).length?state.trash.map(r=>`<article class="card"><h3>${esc(r.body.title||r.body.content||kindLabel[r.kind])}</h3><p class="meta">${kindLabel[r.kind]} · ${dateLabel(r.deleted)} 删除</p><div class="inline-actions">${button('恢复这份回忆','restore','soft small','clock',`data-id="${r.id}"`)}${button('彻底删除','purge','danger small','trash',`data-id="${r.id}"`)}</div></article>`).join(''):empty('回收站是空的','你的回忆都在好好保存。')}`;
 else content=`<p class="hint">${icon('lock')} ${tab==='surprise'?'到约定的时间，惊喜才会被另一半看见。':'这个角落只有你能看见。草稿主动发布后，才会进入共同空间。'}</p>${recordsOf(tab).length?recordsOf(tab).map(r=>tab==='draft'?`<article class="card"><h3>${esc(r.body.title||r.body.content||'未命名草稿')}</h3><p class="meta">${dateLabel(r.created)}</p><div class="inline-actions">${button('继续编辑','edit-record','soft small','edit',`data-id="${r.id}"`)}${button('发布到时光','draft-publish','primary small','send',`data-id="${r.id}"`)}${button('删除','delete-record','danger small','trash',`data-id="${r.id}"`)}</div></article>`:recordCard(r)).join(''):empty(tab==='diary'?'给自己，留一点心里话':tab==='draft'?'还没写完的故事，在这里等你':'提前准备一份温柔的惊喜','慢慢写，不着急。',tab==='draft'?'compose':'new-'+tab,tab==='draft'?'写一份草稿':'开始记录')}`;
 return `${heading('我的小角落','有些心事留给自己，有些惊喜留给未来。',['diary','surprise'].includes(tab)?'new-'+tab:'',tab==='surprise'?'准备惊喜':'写日记')}<div class="tabs">${tabs.map(([id,label])=>`<button data-action="personal-tab" data-id="${id}" class="${tab===id?'active':''}">${label}</button>`).join('')}</div>${content}`;
}
function noticesPage(){
 const sysNotices=state.notices.filter(n=>n.event!=='chat'),readCount=sysNotices.filter(n=>n.seen).length;
 const groups={};
 sysNotices.forEach(n=>{const k=n.event||'system';(groups[k]=groups[k]||[]).push(n);});
 const groupHtml=Object.entries(groups).map(([ev,list])=>{
  const unseen=list.filter(n=>!n.seen).length;
  return `<details class="card notice-group" open><summary class="section-heading" style="cursor:pointer;margin:0"><h2>${icon('bell')} ${esc(eventLabel(ev))} ${unseen?`<span class="status-pill pending">${unseen} 未读</span>`:`<span class="meta">${list.length}</span>`}</h2></summary><div style="margin-top:8px">${list.map(n=>`<div class="notice ${n.seen?'':'unread'}"><span class="stat-icon">${icon('bell')}</span><div><p>${esc(n.title)}</p><small class="meta">${dateLabel(n.created)}</small></div><div class="inline-actions" style="margin-left:auto">${!n.seen?`<button type="button" class="link-btn" data-action="notice-read-one" data-id="${esc(n.id)}">已读</button>`:''}${n.record_id?`<button class="link-btn" data-action="notice-detail" data-id="${esc(n.record_id)}" data-nid="${esc(n.id)}">查看 ${icon('arrow')}</button>`:''}</div></div>`).join('')}</div></details>`;
 }).join('');
 return `${heading('小小的提醒','每一份回应，都值得被看见。','read-notices','全部已读','check')}${readCount?`<div class="inline-actions" style="justify-content:flex-end;margin:-8px 0 16px">${button('删除已读提醒（'+readCount+'）','delete-read-notices','small secondary','trash')}</div>`:''}${sysNotices.length?groupHtml:`<div class="card">${empty('还没有新的提醒','收到留言、互动和纪念日提醒时，会出现在这里。聊天消息请在私聊中查看。')}</div>`}`;
}
const channelNames={smtp:'邮件',bark:'Bark',serverchan:'Server酱',pushplus:'PushPlus',wecom:'企业微信机器人',webhook:'自定义 Webhook',telegram:'Telegram',dingtalk:'钉钉机器人',feishu:'飞书机器人',ntfy:'ntfy'};
const eventNames={chat:'聊天消息',comment:'点赞与评论',note:'留言',activity:'新动态与互动',anniversary:'纪念日',period:'生理期提醒',wish:'愿望到期',surprise:'惊喜公开',habit:'共同打卡',backup:'备份失败',storage:'空间不足',system:'系统消息',peer:'报备',peer_battery_low:'电量提醒',peer_alert:'定位守护',peer_report:'报备提醒',peer_report_ack:'报备回应'};
/* 2.8.8 汉化批：未登记的事件一律回落中文通用词，绝不再回显英文原名 */
function eventLabel(id){return eventNames[id]||'其他提醒';}
function channelsPage(){
 const native=isNativeApp(),supported=browserPushSupported();
 const webpushCard=native?'':`<section class="card webpush-card"><div class="section-heading"><h2>${icon('bell')} 浏览器系统通知</h2><span class="status-pill ${state.webpush?.local?'sent':'pending'}">${state.webpush?.local?'本设备已开启':(state.webpush?.devices?`已绑定 ${state.webpush.devices} 台设备`:'尚未开启')}</span></div><p class="meta">网页关闭或切到后台时，也可由系统送达提醒。锁屏通知只显示通用提示，不包含聊天或心愿内容。${/iphone|ipad|ipod/i.test(navigator.userAgent)?' iPhone/iPad 请先将恋爱空间添加到主屏幕，再开启通知。':''}</p>${!supported?'<p class="small-note">当前浏览器不支持网页系统通知，请使用支持通知的浏览器或配置其他通知渠道。</p>':state.webpush?.local?`<div class="inline-actions">${button('发送测试通知','test-webpush','small soft','bell')}${button('关闭本设备通知','disable-webpush','small secondary')}</div>`:button('开启本设备通知','enable-webpush','small primary','bell')}</section>`;
 return `${heading('不错过，每一份在意','让想念与提醒，抵达你喜欢的地方。','new-channel','添加渠道','bell')}${webpushCard}<p class="hint">可同时启用多个渠道，各自设置事件和免打扰时间。外部通知只发送提醒摘要，详情请登录空间查看。测试发送会跳过免打扰。</p><div class="channel-list">${state.channels.length?state.channels.map(c=>`<div class="card"><span class="stat-icon">${icon('bell')}</span><div><h3>${esc(c.name)}</h3><p class="meta">${channelNames[c.kind]} · ${c.quiet_start===c.quiet_end?'全天接收':c.quiet_start+':00–'+c.quiet_end+':00 免打扰'}<br>${c.events.map(x=>eventLabel(x)).join('、')}</p></div><div class="inline-actions">${button('测试','test-channel','small soft','',`data-id="${c.id}"`)}${button('移除','delete-channel','small secondary','',`data-id="${c.id}"`)}</div></div>`).join(''):empty('选择你的提醒方式','支持邮件、Bark、Server酱、PushPlus、企业微信、Telegram、钉钉、飞书、ntfy 和 Webhook。','new-channel','添加第一个渠道')}</div><section class="card"><div class="section-heading"><h2>最近发送记录</h2>${button('刷新','refresh','small secondary')}</div>${state.deliveries.length?state.deliveries.map(d=>`<div class="delivery"><div><p>${esc(d.title)} · ${esc(d.name)}</p><small class="meta">${d.error?esc(d.error):d.sent_at?dateLabel(d.sent_at):'等待发送'} · 尝试 ${d.attempts} 次</small></div><span class="status-pill ${d.status}">${({sent:'已发送',pending:'待发送',sending:'发送中',failed:'失败',merged:'已合并',skipped:'已跳过'})[d.status]}</span>${d.status==='failed'?button('重试','retry-delivery','small secondary','',`data-id="${d.id}"`):''}</div>`).join(''):'<p class="meta">配置好渠道后，点击测试即可验证能否收到通知。</p>'}</section>`;
}
function backupsPage(){
 const s=state.storage||{};
 const fmt=b=>b>=1073741824?(b/1073741824).toFixed(2)+' GB':(b/1048576).toFixed(1)+' MB';
 const pct=s.disk_total?Math.round((1-s.disk_free/s.disk_total)*100):0;
 const kindTotal=s.media_by_kind?Object.values(s.media_by_kind).reduce((a,b)=>a+b,0):0;
 const kindBars=[['image','照片'],['video','视频'],['audio','语音']].map(([k,l])=>{const v=s.media_by_kind?.[k]||0;return `<div class="storage-bar"><span>${l}</span><div class="bar-track"><div class="bar-fill" style="width:${kindTotal?Math.round(v/kindTotal*100):0}%"></div></div><span class="meta">${fmt(v)}</span></div>`;}).join('');
 return `${heading('让回忆，有一个安心的家','完整备份、迁移和恢复。','backup','立即备份','download')}
  <section class="card storage-panel">
   <div class="section-heading"><h2>${icon('gear')} 存储占用</h2><button type="button" class="button soft small" data-action="clear-partials">清理未完成的上传</button></div>
   <div class="storage-overview"><div class="storage-stat"><strong>${fmt(s.total||0)}</strong><small>已使用</small></div><div class="storage-stat"><strong>${fmt(s.disk_free||0)}</strong><small>可用空间</small></div><div class="storage-stat"><strong>${pct}%</strong><small>磁盘占用率</small></div></div>
   ${kindBars}
   <div class="storage-meta"><p class="meta">数据库 ${fmt(s.db||0)} · 备份 ${fmt(s.backups||0)} · 未完成分片 ${fmt(s.partial_uploads||0)} · ${s.record_count||0} 条记录 · ${s.media_count||0} 个媒体文件</p></div>
  </section>
  <p class="hint">每天自动备份，保留最近七份成功备份。完整备份包含双方数据与渠道密钥，仅供服务器管理员妥善保管。恢复操作通过服务器命令进行，并恢复到新的空目录。</p>
  <section class="card">${(state.backups||[]).length?state.backups.map(b=>`<div class="delivery"><div class="backup-name"><p>${esc(b.name)}${b.encrypted?' <span class="status-pill sent">🔒 已加密</span>':''}</p><small class="meta">${dateLabel(b.created)} · ${(b.size/1024/1024).toFixed(2)} MB</small></div><a class="button secondary small" href="/api/backups/${encodeURIComponent(b.name)}" download>${icon('download')} 下载</a></div>`).join(''):empty('备份还未生成','可以现在创建第一份完整备份。')}</section>`;
}

/* 图片/视频查看器要占满视口，靠 .viewer 这个显式 class 定样式
   （不用 CSS :has()，旧 WebView 不支持时会把舞台高度算塌） */
function openModal(title,content,{wide=false,sheet=false,cleanup=null}={}) {
 closeModal(); clearTimeout(modalCloseTimer);modalCloseTimer=null; focusReturn=document.activeElement;
 const viewer = wide && /class="lightbox-body"/.test(content);
 $('#modal-root').innerHTML=`<div class="modal-overlay${sheet?' sheet':''}"><section class="modal ${wide?'wide':''}${sheet?' sheet':''}${viewer?' viewer':''}" role="dialog" aria-modal="true" aria-labelledby="modal-title"><header class="modal-header"><h2 id="modal-title">${esc(title)}</h2><button class="icon-btn" data-action="close-modal" aria-label="关闭">${icon('close')}</button></header>${content}</section></div>`;
 enhanceNativeControls($('.modal'));
 /* 发布弹窗的「退后一步」（附录 B / 动效库 12）：手机宽度下背后页面缩到 0.92、
   变圆角、压暗；弹窗可拖（把手=头部区域），上拖有阻力、下拖 1:1，
   超过 1/3 高度或下甩速度够快就关闭，否则弹回。桌面仍是居中弹窗。 */
 if(sheet){
  document.body.classList.add('sheet-behind');
  if(matchMedia('(max-width:640px)').matches)wireSheetDrag($('.modal-overlay'));
 }
 /* 发布底部弹窗的拖拽（sw 295）：绑定在头部区域（把手），不碰表单内容。
   上拖阻力（×0.25）、下拖 1:1；背后页面缩放实时联动（拖一半退一半）；
   松手：位移 > 1/3 高度或下甩 >1000px/s 关闭，否则弹簧弹回。 */
function wireSheetDrag(ov){
 const sheet=$('.modal.sheet',ov),head=$('.modal-header',sheet);
 if(!sheet||!head||head.dataset.dragBound)return;
 head.dataset.dragBound='1';
 const shell=document.querySelector('.shell');
 let st=null;
 head.addEventListener('pointerdown',e=>{
  if(e.target.closest('button,input,textarea,select,label,a'))return;
  st={y0:e.clientY,cur:0,ly:e.clientY,lt:Date.now(),v:0};
  sheet.classList.add('sheet-drag');
  try{head.setPointerCapture(e.pointerId);}catch(_){}
 });
 head.addEventListener('pointermove',e=>{
  if(!st)return;
  const now=Date.now();st.v=(e.clientY-st.ly)/Math.max(1,now-st.lt);st.ly=e.clientY;st.lt=now;
  const raw=e.clientY-st.y0,dy=raw<0?raw*.25:raw;st.cur=dy;
  sheet.style.transform=`translate3d(0,${dy}px,0)`;
  const p=Math.min(1,Math.abs(dy)/(sheet.offsetHeight||500));
  if(shell)shell.style.transform=`scale(${(.92+.08*p).toFixed(4)}) translateY(${(6*(1-p)).toFixed(1)}px)`;
 });
 const fin=()=>{
  if(!st)return;const s=st;st=null;
  sheet.classList.remove('sheet-drag');
  const Hh=sheet.offsetHeight||500,dy=s.cur;
  const commit=dy>Hh/3||s.v>1;
  if(commit){
   sheet.style.transition='transform .3s cubic-bezier(.55,.06,.68,.19)';
   sheet.style.transform='translate3d(0,102%,0)';
   setTimeout(()=>{sheet.style.transform='';sheet.style.transition='';closeModal();},300);
  }else{
   sheet.style.transition='transform var(--dur-3) var(--ease-spring)';
   sheet.style.transform='translate3d(0,0,0)';
   setTimeout(()=>{sheet.style.transition='';},420);
  }
 };
 head.addEventListener('pointerup',fin);
 head.addEventListener('pointercancel',fin);
}
/* 点遮罩空白处关闭：选片浮层（pick-overlay）一直是这个交互，普通弹窗之前只能点右上角叉。
    影院层（全屏片源浏览）例外——误触一下就丢掉选片进度太坑，必须点返回箭头。
    viewer（看图/看视频）也不做：点画面两侧的黑边容易误关，关它有右上角叉。 */
 const ov=$('.modal-overlay');
 if(ov&&!viewer)ov.addEventListener('click',e=>{if(e.target===ov)closeModal();});
 modalCleanup=cleanup;document.body.style.overflow='hidden';setTimeout(()=>$('.modal input:not([type=checkbox]),.modal textarea,.modal button')?.focus(),50);
}
let modalCloseTimer=null;
function closeModal(){
 /* 弹窗里试听的那首歌：弹窗一关就停，别让"关掉界面的声音"继续响（气泡里的播放不受影响） */
 if(songCur&&songCur.kind==='preview'){try{songAudio.pause();}catch{}songReset();}
 if(modalCleanup){modalCleanup();modalCleanup=null;}
 document.body.classList.remove('sheet-behind');
 /* 关闭沿打开的原路退回（淡出 + 轻微缩回），走完再清 DOM——硬拆是「廉价感」来源之一。 */
 const ov=$('#modal-root .modal-overlay');
 if(ov&&!matchMedia('(prefers-reduced-motion: reduce)').matches){
  ov.classList.add('closing');clearTimeout(modalCloseTimer);
  modalCloseTimer=setTimeout(()=>{modalCloseTimer=null;$('#modal-root').innerHTML='';document.body.style.overflow='';},150);
 }else{$('#modal-root').innerHTML='';document.body.style.overflow='';}
 focusReturn?.focus?.();}
/* 全局搜索：在顶栏搜索图标或聊天页放大镜打开，对已加载的记录做标题+正文本地模糊匹配。
   不新拉后端接口——state.records 里已有非聊天记录（含私信）与最近 200 条聊天，够覆盖常见场景。
   scope='chat' 时只搜聊天，供聊天页内搜索用。 */
function openSearchPanel(scope){
 const chatOnly=scope==='chat';
 const overlay=document.createElement('div');
 overlay.className='search-overlay';
 overlay.innerHTML=`<div class="search-panel" role="dialog" aria-modal="true" aria-label="搜索">
  <div class="search-input-row">
   <span style="color:var(--muted)">${icon('search')}</span>
   <input id="search-input" placeholder="${chatOnly?'搜索最近的消息…':'搜索留言、愿望、清单、账本、动态、聊天…'}" autocomplete="off">
   <button class="icon-btn" data-action="close-search" aria-label="关闭搜索">${icon('close')}</button>
  </div>
  <div id="search-results"></div>
 </div>`;
 document.body.appendChild(overlay);
 document.body.style.overflow='hidden';
 focusReturn=document.activeElement;
 const input=$('#search-input',overlay);
 input.focus();
 const results=$('#search-results',overlay);
 const render=()=>{
  const q=input.value.trim().toLowerCase();
  if(!q){results.innerHTML=`<div class="search-empty">${icon('search')} 输入关键词，找找我们的小回忆</div>`;return;}
  const q2=q.replace(/[.*+?^${}()|[\]\\]/g,'\\$&');
  const re=new RegExp(q2,'i');
  const emoji=m=>m||'';
  const group=kind=>{
   const items=state.records.filter(r=>{
    if(r.kind==='album')return false;
    if(chatOnly&&r.kind!=='chat')return false;
    if(r.kind==='chat'&&r.body?.recalled)return false;
    const b=r.body||{};
    return re.test(b.title||'')||re.test(b.content||'')||re.test((b.reply_to||{}).text||'');
   }).map(r=>{
    const b=r.body||{};
    const title=b.title||(r.kind==='chat'?chatTimeLabel(r.created,null)||'聊天消息':'');
    const content=(b.content||'').slice(0,80);
    const highlight=s=>{
     const str=String(s||'');
     const m=re.exec(str);
     if(!m)return esc(str);
     return esc(str.slice(0,m.index))+'<mark>'+esc(m[0])+'</mark>'+esc(str.slice(m.index+m[0].length));
    };
    const srTitle=highlight(title);
    const srSub=highlight(content);
    return `<button class="search-result-item" data-action="search-jump" data-id="${r.id}">
     <span class="sr-type">${KIND_EMOJI[r.kind]||'📄'}</span>
     <span class="sr-text"><span class="sr-title">${srTitle||'（无标题）'}</span><span class="sr-sub">${srSub}</span></span>
    </button>`;
   }).join('');
   return items?`<div class="search-group-heading">${kindLabel[kind]||kind}</div><div class="search-results">${items}</div>`:'';
  };
  const types=chatOnly?['chat']:['chat','post','diary','note','wish','quest','ledger','question','habit','mood','anniversary','music','period','surprise','draft'];
  const html=types.map(group).filter(Boolean).join('')||`<div class="search-empty">没有找到「${esc(q)}」相关的记录</div>`;
  results.innerHTML=html;
 };
 input.addEventListener('input',render);
 input.addEventListener('keydown',e=>{
  if(e.key==='Escape')closeSearchPanel(overlay);
  if(e.key==='Enter'){
   const first=$('#search-results .search-result-item',overlay);
   if(first)jumpToRecord(first.dataset.id,overlay);
  }
 });
 overlay.addEventListener('click',e=>{
  if(e.target===overlay)closeSearchPanel(overlay);
  const item=e.target.closest('[data-action="search-jump"]');
  if(item)jumpToRecord(item.dataset.id,overlay);
  if(e.target.closest('[data-action="close-search"]'))closeSearchPanel(overlay);
 });
 render();
}
function closeSearchPanel(overlay){
 overlay?.remove();
 document.body.style.overflow='';
 focusReturn?.focus?.();
}
function jumpToRecord(id,overlay){
 closeSearchPanel(overlay);
 const r=state.records.find(x=>x.id===id);
 if(!r)return;
 /* 聊天消息跳到聊天页并把那条滚到中间高亮：聊天区不在 tab 体系里，单独处理 */
 if(r.kind==='chat'){
  navigate('messages');
  setTimeout(()=>{
   const node=$('#msg-'+id);
   if(!node)return toast('这条消息在更早的记录里，往上翻翻看');
   node.scrollIntoView({block:'center'});
   node.classList.add('flash');
   setTimeout(()=>node.classList.remove('flash'),1400);
  },120);
  return;
 }
 /* 根据记录类型跳到对应页面 */
 const pageMap={post:'timeline',diary:'personal',note:'together',wish:'together',quest:'together',ledger:'together',question:'together',habit:'together',mood:'together',anniversary:'together',music:'together',period:'together',surprise:'personal',draft:'personal'};
 const tabMap={note:'note',wish:'wish',quest:'quest',ledger:'ledger',question:'question',habit:'habit',mood:'mood',anniversary:'anniversary',music:'music',period:'period'};
 const page=pageMap[r.kind]||'timeline';
 const tab=tabMap[r.kind]||'';
 navigate(page,tab);
 toast('已跳转到记录');
}
function field(label,name,value='',type='text',extra='',placeholder=''){return `<label>${label}<input name="${name}" type="${type}" value="${esc(value)}" ${placeholder?`placeholder="${esc(placeholder)}" `:''}${extra}></label>`;}
function selectField(label,name,options,value){return `<label>${label}<select name="${name}">${options.map(([v,l])=>`<option value="${esc(v)}" ${String(value)===String(v)?'selected':''}>${esc(l)}</option>`).join('')}</select></label>`;}

/* ── 自绘「日期 / 下拉选择」控件 ──
   原生 <input type=date> 和 <select> 在手机上弹出的是系统 UI——绿头白底的日历、
   白底黑字的列表，跟应用的主题完全两个世界。这里换成「只读按钮 + 原地展开的面板」：
   视觉走同一套令牌，点选即收，从头到尾不离开当前弹窗。 */
const WEEK_HEAD=['一','二','三','四','五','六','日'];
function formatDateCn(v){
 if(!v)return '';
 const d=new Date(v+'T00:00:00');if(isNaN(d))return v;
 const wk=['周日','周一','周二','周三','周四','周五','周六'][d.getDay()],[y,m,day]=v.split('-');
 /* 当年的日期不写年份：双列表单里半栏只有 180px 左右，
    「2026年11月4日 · 周三」会被折成两行，把整行撑高、跟右列错位。 */
 if(Number(y)===new Date().getFullYear())return `${Number(m)}月${Number(day)}日 · ${wk}`;
 return `${y}年${Number(m)}月${Number(day)}日`;
}
function miniCalHtml(month,selected){
 const [y,m]=month.split('-').map(Number);
 const lead=(new Date(y,m-1,1).getDay()+6)%7,days=new Date(y,m,0).getDate(),td=today();
 let cells='';for(let i=0;i<lead;i++)cells+='<i class="mc-blank"></i>';
 for(let d=1;d<=days;d++){
  const ds=`${y}-${String(m).padStart(2,'0')}-${String(d).padStart(2,'0')}`;
  cells+=`<button type="button" class="mc-day${ds===selected?' on':''}${ds===td?' ring':''}" data-day="${ds}">${d}</button>`;
 }
 return `<div class="mc-head"><button type="button" class="mc-nav" data-mc-nav="-1" aria-label="上个月">‹</button><b>${y} 年 ${m} 月</b><button type="button" class="mc-nav" data-mc-nav="1" aria-label="下个月">›</button></div><div class="mc-week">${WEEK_HEAD.map(w=>`<i>${w}</i>`).join('')}</div><div class="mc-grid">${cells}</div>`;
}
/* ── 面板互斥与定位 ──
   日期、相册、自绘 select 共用一个状态：同一时刻只允许一个下拉面板展开，
   打开新的之前先收掉旧的。展开前先看一眼剩余空间——表单底部放不下且上方
   够用就改成向上弹，别让面板顶出屏幕。 */
let openPanel=null;
function closeOpenPanel(){
 if(!openPanel)return;
 openPanel.box.hidden=true;openPanel.btn.classList.remove('open');openPanel=null;
}
function togglePanel(btn,box){
 if(openPanel&&openPanel.box===box){closeOpenPanel();return;}
 closeOpenPanel();
 box.classList.remove('up');box.hidden=false;
 const need=box.offsetHeight,r=btn.getBoundingClientRect();
 if(window.innerHeight-r.bottom<need+16&&r.top>need+16)box.classList.add('up');
 btn.classList.add('open');openPanel={btn,box};
}
function wireDatePick(form,btn,input,box){
 if(!btn||!input||!box)return;
 let month=(input.value||today()).slice(0,7);
 const paint=()=>{box.innerHTML=miniCalHtml(month,input.value);};
 btn.textContent=input.value?formatDateCn(input.value):'选个日子';
 btn.onclick=()=>{if(openPanel&&openPanel.box===box){closeOpenPanel();return;}month=(input.value||today()).slice(0,7);paint();togglePanel(btn,box);};
 box.onclick=e=>{
  const nav=e.target.closest('[data-mc-nav]');
  if(nav){let [y,m]=month.split('-').map(Number);m+=Number(nav.dataset.mcNav);if(m<1){m=12;y--;}if(m>12){m=1;y++;}month=`${y}-${String(m).padStart(2,'0')}`;paint();return;}
  const day=e.target.closest('[data-day]');
  if(day){input.value=day.dataset.day;btn.textContent=formatDateCn(input.value);closeOpenPanel();}
 };
}
function wireChipsPick(form,btn,input,box){
 if(!btn||!input||!box)return;
 const sync=()=>{const on=box.querySelector('.chip.on');btn.textContent=on?on.textContent.trim():(box.dataset.placeholder||'请选择');};
 sync();
 btn.onclick=()=>togglePanel(btn,box);
 box.onclick=e=>{const chip=e.target.closest('[data-value]');if(!chip)return;
  box.querySelectorAll('.chip').forEach(c=>c.classList.toggle('on',c===chip));
  input.value=chip.dataset.value;sync();closeOpenPanel();};
}
/* 弹窗里剩余的原生控件统一升级：simpleForm 拼出来的 date / datetime-local / select
   不必逐个改模板，openModal 写入 DOM 后扫一遍，就地换成自绘控件。
   原控件只做视觉隐藏（保留 name、required、既有的 onchange 绑定），面板把值写回它，
   FormData 与提交逻辑零改动。datetime-local 的「时间」暂留原生 time 行——
   分钟级时间用芯片铺不满，原生 time 在行内显示 hh:mm，观感尚可。 */
function enhanceNativeControls(root){
 if(!root)return;
 root.querySelectorAll('input[type=date],input[type=datetime-local],select').forEach(el=>{
  if(el.closest('.pick-field'))return;
  const label=el.closest('label');
  const text=label?((label.childNodes[0]?.textContent)||'').trim():'';
  const wrap=document.createElement('div');wrap.className='pick-field';
  const lab=document.createElement('span');lab.className='pick-label';lab.textContent=text;
  const btn=document.createElement('button');btn.type='button';btn.className='fake-field';
  const panel=document.createElement('div');panel.className='fake-panel';panel.hidden=true;
  if(label){label.innerHTML='';label.appendChild(wrap);}else{el.parentNode.insertBefore(wrap,el);}
  el.classList.add('src-input');
  wrap.append(lab,btn,panel,el);
  if(el.tagName==='SELECT'){
   let html='';
   const chip=o=>`<button type="button" class="chip${o.selected?' on':''}" data-value="${esc(o.value)}">${esc(o.textContent)}</button>`;
   for(const node of el.children){
    if(node.tagName==='OPTGROUP')html+=`<i class="chip-group">${esc(node.label)}</i>`+[...node.children].map(chip).join('');
    else html+=chip(node);
   }
   panel.classList.add('chip-list');panel.innerHTML=html;
   const sync=()=>{const o=el.selectedOptions[0];btn.textContent=o?o.textContent:'请选择';};
   sync();
   btn.onclick=()=>togglePanel(btn,panel);
   panel.onclick=e=>{const c=e.target.closest('[data-value]');if(!c)return;
    panel.querySelectorAll('.chip').forEach(x=>x.classList.toggle('on',x===c));
    el.value=c.dataset.value;el.dispatchEvent(new Event('change',{bubbles:true}));sync();closeOpenPanel();};
  }else{
   const dtLocal=el.type==='datetime-local';
   panel.classList.add('mini-cal');
   let month=(el.value||today()).slice(0,7);
   const timeRow=dtLocal?`<div class="mc-time"><span>时间</span><input type="time" step="300" value="${esc((el.value||'').slice(11,16)||'20:00')}"></div>`:'';
   const paint=()=>{panel.innerHTML=miniCalHtml(month,(el.value||'').slice(0,10))+timeRow;};
   const sync=()=>{const v=el.value;btn.textContent=dtLocal?(v?`${formatDateCn(v.slice(0,10))} ${v.slice(11,16)}`:'选个时间'):(v?formatDateCn(v):'选个日子');};
   paint();sync();
   btn.onclick=()=>{if(openPanel&&openPanel.box===panel){closeOpenPanel();return;}month=(el.value||today()).slice(0,7);paint();togglePanel(btn,panel);};
   panel.onclick=e=>{
    const nav=e.target.closest('[data-mc-nav]');
    if(nav){let [y,m]=month.split('-').map(Number);m+=Number(nav.dataset.mcNav);if(m<1){m=12;y--;}if(m>12){m=1;y++;}month=`${y}-${String(m).padStart(2,'0')}`;paint();return;}
    const day=e.target.closest('[data-day]');
    if(day){
     if(dtLocal){const t=panel.querySelector('.mc-time input')?.value||'20:00';el.value=`${day.dataset.day}T${t}`;}
     else el.value=day.dataset.day;
     el.dispatchEvent(new Event('change',{bubbles:true}));sync();closeOpenPanel();}
   };
   if(dtLocal){const t=panel.querySelector('.mc-time input');if(t)t.onchange=e=>{if(el.value)el.value=`${el.value.slice(0,10)}T${e.target.value||'20:00'}`;};}
  }
 });
}
function simpleForm(title,fields,onSubmit,label='保存') {
 openModal(title,`<form class="modal-form" id="simple-form">${fields}${formError()}${modalActions(label)}</form>`);
 $('#simple-form').onsubmit=async e=>{e.preventDefault();const form=e.currentTarget,b=$('button[type=submit]',form);b.disabled=true;try{await onSubmit(Object.fromEntries(new FormData(form)),form);closeModal();await refresh();toast('已保存这份小美好');}catch(err){$('.form-error',form).textContent=err.message;}finally{b.disabled=false;}};
}
function personalWishForm(){const clientId=uuid();openModal('许下一份个人心愿',`<form class="modal-form" id="personal-wish-form"><label>心愿名称（对方可见）<input name="title" required maxlength="100" placeholder="例如：有一天想和你去看海"></label><label>具体心愿内容（需要密码才能查看）<textarea name="content" required maxlength="20000" placeholder="写下想留给自己的心愿…"></textarea></label><label>这条心愿的独立密码<input name="password" type="password" required minlength="6" maxlength="128" inputmode="numeric" autocomplete="new-password" placeholder="至少 6 位，建议纯数字"></label><p class="small-note">每条心愿都要设置不同密码。写下心愿的你可以直接回看内容；把密码告诉对方后，对方输入一次就能看到，之后不必再输。忘记密码无法找回。</p>${formError()}${modalActions('加密保存')}</form>`);$('#personal-wish-form').onsubmit=async e=>{e.preventDefault();const form=e.currentTarget,submit=$('button[type=submit]',form);submit.disabled=true;try{await post('/personal-wishes',{...Object.fromEntries(new FormData(form)),client_id:clientId});closeModal();await refresh();toast('这份个人心愿已加密保存');}catch(err){$('.form-error',form).textContent=err.message;}finally{submit.disabled=false;}};}
function unlockPersonalWish(rid){const wish=state.records.find(r=>r.id===rid);if(!wish)return;openModal('打开这份个人心愿',`<form class="modal-form" id="unlock-personal-wish-form"><p class="meta">「${esc(wish.body.title)}」的内容已加密，请输入心愿本人交给你的密码。</p><label>心愿密码<input name="password" type="password" required maxlength="128" autocomplete="current-password" placeholder="向心愿本人获取这条心愿的密码"></label>${formError()}${modalActions('解锁心愿')}</form>`);$('#unlock-personal-wish-form').onsubmit=async e=>{e.preventDefault();const form=e.currentTarget,submit=$('button[type=submit]',form);submit.disabled=true;try{await post('/personal-wishes/'+encodeURIComponent(rid)+'/unlock',Object.fromEntries(new FormData(form)));closeModal();await refresh();toast('已解锁，内容现在直接显示在心愿卡片里');}catch(err){$('.form-error',form).textContent=err.message;}finally{submit.disabled=false;}};}
async function confirmAction(title,text,callback) {openModal(title,`<p class="meta">${esc(text)}</p><div class="form-actions" style="margin-top:25px">${button('再想想','close-modal')}<button class="button danger" id="confirm-yes">确认</button></div>`);$('#confirm-yes').onclick=async e=>{e.currentTarget.disabled=true;try{await callback();closeModal();await refresh();}catch(err){toast(err.message);e.target.disabled=false;}};}

const MAX_UPLOAD_BYTES = 250 * 1024 * 1024;
function uploadFile(file,onProgress=()=>{}) {if(file&&file.size>MAX_UPLOAD_BYTES)return Promise.reject(new Error('单个文件不能超过 250 MB'));return new Promise((resolve,reject)=>{const xhr=new XMLHttpRequest(),data=new FormData();data.append('file',file);xhr.open('POST','/api/media');xhr.setRequestHeader('X-Love-Space','1');xhr.timeout=180000;xhr.upload.onprogress=e=>{if(e.lengthComputable)onProgress(Math.round(e.loaded/e.total*100));};xhr.onload=()=>{let result;try{result=JSON.parse(xhr.responseText);}catch{return reject(new Error('上传失败，请重试'));}if(xhr.status>=200&&xhr.status<300)resolve(result);else reject(new Error(result.detail||'上传失败'));};xhr.ontimeout=()=>reject(new Error('上传超时，请检查网络后重试'));xhr.onerror=()=>reject(new Error('网络中断，文字和已上传附件已保留，可重新选择文件上传'));xhr.send(data);});}

function composer(kind='post',record=null,prefill={}) {
 const key='composer:'+state.me.user.id+':'+(record?.id||kind);
 let saved={};try{saved=JSON.parse(localStorage.getItem(key)||'{}');}catch{}
 let data={date:today(),media:[],...prefill,...(record?.body||{}),...saved},media=[...(saved.mediaObjects||record?.media||prefill.mediaObjects||[])],recording=null,stream=null,uploading=false,closed=false;
 const draftKind=record?.kind==='draft';
 const actualKind=record?.kind||kind;
 let commitId=saved.client_id||uuid();
 const persist=()=>{const form=$('#composer-form');if(!form)return;const vals=Object.fromEntries(new FormData(form));localStorage.setItem(key,JSON.stringify({...vals,media:media.map(m=>m.id),mediaObjects:media,client_id:commitId}));};
 openModal(actualKind==='chat'?'分享一个瞬间':record?'继续写我们的故事':kind==='diary'?'给自己的心里话':kind==='surprise'?'藏一份未来的惊喜':'记录此刻的小美好',`<form id="composer-form" class="modal-form">${actualKind!=='chat'?field('给这份回忆一个小标题（可选）','title',data.title||'','text','maxlength="200"'):''}<label>${actualKind==='diary'?'只有你能看见，放心写吧':'这一刻，想说些什么？'}<textarea name="content" maxlength="20000" placeholder="今天的小事，也值得认真收藏…">${esc(data.content||'')}</textarea></label>${actualKind!=='chat'?`<div class="form-row"><div class="pick-field"><span class="pick-label">事情发生的日期</span><button type="button" class="fake-field" id="date-pick-btn"></button><input type="hidden" name="date" value="${esc(data.date||today())}"><div class="fake-panel mini-cal" id="date-pick-box" hidden></div></div><div class="pick-field"><span class="pick-label">收进相册</span><button type="button" class="fake-field" id="album-pick-btn"></button><input type="hidden" name="album" value="${esc(data.album||state.album||'')}"><div class="fake-panel chip-list" id="album-chips" hidden data-placeholder="暂不分类"><button type="button" class="chip${(data.album||state.album||'')===''?' on':''}" data-value="">暂不分类</button>${recordsOf('album').map(a=>`<button type="button" class="chip${(data.album||state.album||'')===a.id?' on':''}" data-value="${esc(a.id)}">${esc(a.body.title)}</button>`).join('')}</div></div></div>`:''}${kind==='surprise'||actualKind==='surprise'?field('给 TA 看见的时间','publish_at',data.publish_at?localDateTime(data.publish_at):'','datetime-local','required'):''}<div class="upload-zone"><div class="upload-main"><label class="upload-tile"><span class="upload-ico">🖼️</span><b>照片 / 视频</b><small>选图或拍摄</small><input type="file" id="composer-files" accept="image/jpeg,image/png,image/webp,image/gif,image/heic,image/heif,video/mp4,video/quicktime,video/webm" multiple></label><label class="upload-tile"><span class="upload-ico">🎵</span><b>语音</b><small>上传已有音频</small><input type="file" id="composer-audio" accept="audio/*"></label><button type="button" class="upload-tile" data-action="record-audio"><span class="upload-ico">🎙️</span><b>录音</b><small>现场说两句</small></button></div><p class="small-note">原文件会被保留 · 最多三十个附件，可调整顺序，也支持把文件拖进来</p></div><div class="upload-preview" id="upload-preview"></div><div class="progress-slot"><span id="upload-progress" class="progress"></span></div><div class="form-error" role="alert"></div><p class="small-note">编辑内容自动暂存于当前浏览器。点击保存草稿，可同步到服务器。</p><div class="form-actions">${actualKind!=='chat'&&!record?.id?'<button class="button secondary" type="submit" name="mode" value="draft">保存草稿</button>':''}${draftKind?'<button class="button secondary" type="submit" name="mode" value="draft">继续存草稿</button>':''}<button class="button primary" type="submit" name="mode" value="${draftKind?'post':kind}">${actualKind==='chat'?'发送':kind==='diary'?'保存日记':kind==='surprise'?'藏好这份惊喜':record&&!draftKind?'保存修改':'发布到我们的时光'}</button></div></form>`,{cleanup:()=>{persist();closed=true;if(recording&&recording.state!=='inactive')recording.stop();stream?.getTracks().forEach(t=>t.stop());},sheet:actualKind==='post'||actualKind==='diary'||actualKind==='draft'||actualKind==='surprise'||actualKind==='chat'});
 const form=$('#composer-form'),progress=$('#upload-progress');
 /* 日期与相册分类：自绘面板，别再用系统 UI */
 wireDatePick(form,$('#date-pick-btn',form),$('[name=date]',form),$('#date-pick-box',form));
 wireChipsPick(form,$('#album-pick-btn',form),$('[name=album]',form),$('#album-chips',form));
 function previews(){if(closed)return;$('#upload-preview').innerHTML=media.map((m,i)=>`<div class="upload-chip">${m.mime.startsWith('image/')?`<img src="/media/${encodeURIComponent(m.id)}?preview=true" alt="附件预览">`:''}<span class="filename">${esc(m.name)}</span><button type="button" data-move="${i}" aria-label="向前移动">←</button><button type="button" data-remove="${i}" aria-label="移除附件">移除</button></div>`).join('');persist();}
 async function addFiles(files){uploading=true;$$('button[type=submit]',form).forEach(b=>b.disabled=true);try{for(const file of files){if(closed)break;if(media.length>=30)throw new Error('每条记录最多三十个附件');progress.textContent='正在上传 '+file.name;const m=await uploadFile(file,p=>progress.textContent=`上传中 ${p}% · ${file.name}`);media.push(m);previews();}progress.textContent='附件已保存';}catch(e){$('.form-error',form).textContent=e.message;}finally{uploading=false;$$('button[type=submit]',form).forEach(b=>b.disabled=false);}}
 $('#composer-files').onchange=e=>{addFiles([...e.target.files]);e.target.value='';};
 $('#composer-audio').onchange=e=>{addFiles([...e.target.files]);e.target.value='';};
 const zone=$('.upload-zone',form);zone.ondragover=e=>{e.preventDefault();zone.classList.add('dragging');};zone.ondragleave=()=>zone.classList.remove('dragging');zone.ondrop=e=>{e.preventDefault();zone.classList.remove('dragging');if(e.dataTransfer?.files.length)addFiles([...e.dataTransfer.files]);};
 form.oninput=persist;
 $('#upload-preview').onclick=e=>{const move=e.target.closest('[data-move]'),remove=e.target.closest('[data-remove]');if(move){const i=Number(move.dataset.move);if(i>0)[media[i-1],media[i]]=[media[i],media[i-1]];}if(remove)media.splice(Number(remove.dataset.remove),1);previews();};
 $('[data-action="record-audio"]').onclick=async e=>{e.stopPropagation();const btn=e.currentTarget;if(recording&&recording.state==='recording'){recording.stop();btn.classList.remove('recording');btn.innerHTML='<span class="upload-ico">🎙️</span><b>录音</b><small>现场说两句</small>';return;}try{if(!navigator.mediaDevices?.getUserMedia||!window.isSecureContext)throw new Error('录音需要 HTTPS 环境；当前是非安全上下文，请改用公网 https:// 地址访问，或直接上传手机已有的音频文件');stream=await navigator.mediaDevices.getUserMedia({audio:true});const mime=['audio/webm','audio/mp4','audio/ogg'].find(m=>MediaRecorder.isTypeSupported(m));recording=new MediaRecorder(stream,mime?{mimeType:mime}:{});const chunks=[];recording.ondataavailable=event=>chunks.push(event.data);recording.onstop=()=>{stream.getTracks().forEach(t=>t.stop());if(!closed){const type=recording.mimeType.split(';')[0],ext=type.includes('mp4')?'m4a':type.includes('ogg')?'ogg':'webm';addFiles([new File(chunks,'语音记录.'+ext,{type})]);}};recording.start();btn.classList.add('recording');btn.innerHTML='<span class="upload-ico">⏹</span><b>完成录音</b><small>再点一次结束</small>';}catch(err){$('.form-error',form).textContent=err.message;toast(err.message);}};
 form.onsubmit=async e=>{e.preventDefault();if(uploading)return;const buttons=$$('button[type=submit]',form);buttons.forEach(b=>b.disabled=true);const selected=e.submitter?.value||kind;try{const values=Object.fromEntries(new FormData(form));delete values.mode;values.media=media.map(m=>m.id);if(values.publish_at)values.publish_at=new Date(values.publish_at).getTime()/1000;if(actualKind==='chat'){await sendChat(values,commitId);}else {const payload={kind:selected,body:values,client_id:commitId};if(record)await put('/records/'+record.id,{...payload,base_body:record.body});else await post('/records',payload);}modalCleanup=()=>{closed=true;stream?.getTracks().forEach(t=>t.stop());};localStorage.removeItem(key);closeModal();await refresh();toast(actualKind==='chat'?'已发送':'这一刻，已经好好收藏');}catch(err){persist();$('.form-error',form).textContent=err.message;}finally{buttons.forEach(b=>b.disabled=false);}};
 previews();
}
function localDateTime(timestamp){const d=new Date(timestamp*1000);return new Date(d-d.getTimezoneOffset()*60000).toISOString().slice(0,16);}

function recordForm(kind,record=null) {
 if(kind==='period')return periodForm(record);
 if(kind==='music')return musicForm(record);
 if(['post','diary','draft','surprise','chat'].includes(kind))return composer(kind,record);
 const b=record?.body||{};let fields='';
 if(kind==='mood')fields=selectField('今天的心情','emoji',MOOD_OPTIONS,b.emoji||'☀️')+field('心情日期','date',b.date||today(),'date','required');
 else if(kind!=='note'&&kind!=='ledger')fields+=field(kind==='question'?'想问 TA 的问题':'标题','title',b.title||'','text','required maxlength="200"');
 if(kind==='question')fields+='<label>或挑选一个内置问题<select id="preset-question"><option value="">选择一个问题…</option>'+QUESTION_BANK.map(([g,items])=>`<optgroup label="${esc(g)}">${items.map(q=>`<option>${esc(q)}</option>`).join('')}</optgroup>`).join('')+'</select></label>';
 if(kind==='anniversary')fields+=`<div class="form-row">${field('日期','date',b.date||today(),'date','required')}${field('提前几天提醒','remind_days',b.remind_days??1,'number','min="0" max="365"')}</div><label class="switch-row">重复方式<select name="annual"><option value="true" ${b.annual===true||b.annual===undefined?'selected':''}>每年公历日期</option><option value="lunar" ${b.annual==='lunar'?'selected':''}>每年农历日期</option><option value="false" ${b.annual===false?'selected':''}>只纪念一次</option></select></label>`;
 if(kind==='wish')fields+=`<div class="form-row">${selectField('分类','category',[['日常','日常'],['旅行','旅行'],['美食','美食'],['约会','约会'],['其他','其他']],b.category||'日常')}${field('约定日期（可选）','target',b.target||'','date')}</div>`;
 if(kind==='quest')fields+=`<div class="form-row">${selectField('分类','category',[['日常','日常'],['旅行','旅行'],['美食','美食'],['约会','约会'],['生活','生活'],['其他','其他']],b.category||'日常')}${field('计划日期（可选）','date',b.date||'','date')}</div>`;
 if(kind==='ledger')fields+=`<div class="form-row">${field('金额（元）','amount',b.amount??'','number','required min="0" max="100000000" step="0.01"')}${selectField('分类','category',[['餐饮','餐饮'],['交通','交通'],['旅行','旅行'],['礼物','礼物'],['生活','生活'],['娱乐','娱乐'],['其他','其他']],b.category||'餐饮')}</div>${field('花在哪天','date',b.date||today(),'date','required')}`;
 if(kind==='album')fields+=selectField('隐私锁模式（修改仅限创建者）','lock_mode',[['none','普通相册（双方可见）'],['shared','共享加密相册（需共享密码解锁）'],['personal','个人私密相册（仅自己可见+独立密码）']],b.lock_mode||'none');
 if(kind!=='album')fields+=`<label>${kind==='mood'?'再说一句今天的心情':kind==='note'?'想对 TA 说的话':kind==='ledger'?'备注（可选）':'补充一些小细节（可选）'}<textarea name="content" maxlength="20000" ${kind==='note'?'required':''}>${esc(b.content||'')}</textarea></label>`;
 simpleForm(record?'编辑'+kindLabel[kind]:'添加'+kindLabel[kind],fields,async(data)=>{data={...b,...data};if(kind==='anniversary'){const annVal=data.annual;data.annual=annVal==='true'?true:annVal==='lunar'?'lunar':false;data.remind_days=Number(data.remind_days);}if(kind==='ledger')data.amount=Number(data.amount);if(record)await put('/records/'+record.id,{kind,body:data,base_body:record.body});else await post('/records',{kind,body:data,client_id:uuid()});});
 if(kind==='question')$('#preset-question').onchange=e=>{$('#simple-form [name=title]').value=e.target.value;};
}

/* 首页「今天的心情」快捷记录：只有表情 + 一句话，日期固定今天。
   存下去就是一条 kind=mood 记录，和「心情手记」完全同一张表——记完两边立刻都能看到。 */
function quickMoodForm() {
 const fields=selectField('今天的心情','emoji',MOOD_OPTIONS,'☀️')
  +`<label>再说一句今天的心情<textarea name="content" maxlength="2000" placeholder="今天怎么样？一句话就好"></textarea></label>`
  +'<p class="small-note">记完会出现在「心情手记」里；想补标题或换日期，去那里编辑。</p>';
 simpleForm('今天的心情',fields,async data=>{
  await post('/records',{kind:'mood',body:{emoji:data.emoji,date:today(),content:(data.content||'').trim()},client_id:uuid()});
 },'记下今天');
}
/* ── 空间设置拆成四块：改什么就进哪一张表 ──────────────────────────────
   原先名称/日期/主题/封面/壁纸全塞在一张大表里，改个主题要滚半屏，还会把
   不相干的字段一起提交（PUT /api/space 是全量覆盖）。现在每张表只动自己那几个键，
   其余原样带回，谁也不碰谁。聊天气泡单独在 bubblePicker() 里选。 */
function spaceForm() {
 const s=state.me.space;
 simpleForm('空间信息',field('空间名称','name',s.name,'text','required maxlength="60"')+field('从哪一天开始相爱','since',s.since,'date')+'<p class="small-note">名字会出现在首页和分享出去的那张卡片上；日期决定首页「在一起第几天」从哪天算起。</p>',async(data)=>{
  await put('/space',{...s,name:data.name,since:data.since});
 });
}
function themeForm() {
 const s=state.me.space, root=document.documentElement;
 const cur=THEME_IDS.includes(s.theme)?s.theme:(s.theme==='custom'?'custom':'rose');
 const darkPref=localStorage.getItem(DARK_KEY)||'auto', oldDark=darkPref;
 const fontPref=localStorage.getItem(FONT_KEY)||'std';
 let pick=cur;
 const ALL=THEME_IDS.concat(['custom']);
 /* 选色卡先"就地预览"——主题是整站气质，光看一个小方块选不出来。
     取消（关弹窗）时由 cleanup 把 class 与内联变量还原，不会留下半套配色。 */
 const preview=(id)=>{
  ALL.forEach(x=>root.classList.remove('theme-'+x));
  root.classList.add('theme-'+id);
  const color=id==='custom'?($('#theme-color')?.value||s.custom_color||'#9A6B5A'):'';
  applyCustomColor(id,color);
  syncMetaThemeColor();
 };
 const swatches=ALL.map(id=>{
  const t=themeMeta(id,s.custom_color);
  const on=id===cur;
  return `<button type="button" class="theme-swatch${on?' on':''}" data-theme="${id}" aria-pressed="${on}">
   <span class="ts-art" style="--sw-a:${t.swatch[0]};--sw-b:${t.swatch[1]};--sw-c:${t.swatch[2]}"><i></i><em></em><b></b></span>
   <span class="ts-copy"><b>${esc(t.name)}</b><small>${esc(t.desc)}</small></span>
   <span class="ts-tick" aria-hidden="true">${icon('check')}</span>
  </button>`;
 }).join('');
 openModal('主题与外观',`<form class="modal-form" id="theme-form">
  <div class="theme-field"><span class="pick-label">主题配色<span class="tf-note">两个人共用</span></span><div class="theme-grid" id="theme-grid">${swatches}</div></div>
  <label id="theme-color-row" ${pick==='custom'?'':'hidden'}>自定义颜色<input type="color" id="theme-color" name="custom_color" value="${s.custom_color||'#9A6B5A'}"></label>
  <div class="form-row">
   ${selectField('夜间模式','dark',[['auto','跟随系统'],['on','始终开启'],['off','始终关闭']],darkPref)}
   ${selectField('字号','font',[['std','标准'],['large','大一号'],['xl','特大']],fontPref)}
  </div>
  <label class="switch-row">启用轻柔动效<input name="motion" type="checkbox" ${s.motion?'checked':''}></label>
  <p class="small-note">夜间模式与字号只记在这台设备上，只影响你自己看到的界面；主题配色是两个人共用的。选中的配色会立刻套用，取消即还原。</p>
  ${formError()}
  ${modalActions()}
 </form>`,{cleanup:()=>{ALL.forEach(x=>root.classList.remove('theme-'+x));root.classList.add('theme-'+cur);localStorage.setItem(DARK_KEY,oldDark);applyDarkMode();applyCustomColor(cur,s.custom_color||'');syncMetaThemeColor();}});
 const grid=$('#theme-grid');
 grid.onclick=e=>{
  const b=e.target.closest('[data-theme]');if(!b)return;
  pick=b.dataset.theme;
  $$('.theme-swatch',grid).forEach(x=>{const on=x===b;x.classList.toggle('on',on);x.setAttribute('aria-pressed',on);});
  const row=$('#theme-color-row');if(row)row.hidden=pick!=='custom';
  preview(pick);
 };
 /* 夜间模式也做即时预览（含色卡明暗）：不然选完"始终开启"要等到保存才变色，
     还以为没生效。取消时 cleanup 会把 DARK_KEY 恢复原值。 */
 $('#theme-form').addEventListener('change',e=>{
  if(e.target.name!=='dark')return;
  localStorage.setItem(DARK_KEY,e.target.value);
  applyDarkMode();
  ALL.forEach(id=>{const b=$(`[data-theme="${id}"]`,grid);if(!b)return;const t=themeMeta(id,s.custom_color);
   b.querySelector('.ts-art').style.cssText=`--sw-a:${t.swatch[0]};--sw-b:${t.swatch[1]};--sw-c:${t.swatch[2]}`;});
  preview(pick);
 });
 const colorIn=$('#theme-color');
 if(colorIn)colorIn.oninput=()=>{if(pick==='custom')preview('custom');};
 $('#theme-form').onsubmit=async e=>{
  e.preventDefault();
  const form=e.currentTarget,btn=$('button[type=submit]',form);
  btn.disabled=true;
  try{
   const data=Object.fromEntries(new FormData(form));
   localStorage.setItem(DARK_KEY,data.dark);
   localStorage.setItem(FONT_KEY,data.font||'std');
   applyDarkMode();applyFontScale();
   let custom=pick==='custom'?(data.custom_color||s.custom_color||'#9A6B5A'):'';
   await put('/space',{...s,theme:pick,custom_color:custom,motion:$('[name=motion]',form).checked});
   closeModal();await refresh();toast('主题换好了，两个人都看得见');
  }catch(err){$('.form-error',form).textContent=err.message;}
  finally{btn.disabled=false;}
 };
}
function homeBgForm() {
 const s=state.me.space;
 simpleForm('主页背景',`<div class="file-picker"><span class="file-picker-title">首页封面照片</span><label class="upload-tile file-picker-tile"><span class="upload-ico">🖼️</span><b>选择封面照片</b><small id="cover-file-name">${s.cover?'已设置封面，可重新选择':'选择一张照片作为我们的空间封面'}</small><input type="file" id="cover-file" accept="image/jpeg,image/png,image/webp"></label><button type="button" class="button soft" data-action="cover-album">从相册里选一张</button><div class="album-inline" id="cover-album-list" hidden></div><input type="hidden" id="cover-album" value=""><p class="small-note">换好照片保存后会直接弹出构图调整：按住图拖动摆位置、缩放挑画面大小。之后想换，回首页点封面右上角那颗图片按钮也一样。</p></div>`,async()=>{
  let cover=s.cover;
  const file=$('#cover-file').files[0];
  if(file)cover=(await uploadFile(file)).id;
  else if($('#cover-album').value)cover=$('#cover-album').value;
  if(!cover)throw new Error('还没选照片');
  await put('/space',{...s,cover,cover_pos:file?{x:50,y:50,z:1}:(s.cover_pos||{x:50,y:50,z:1})});
  if(file)setTimeout(()=>{if(!$('.modal'))coverCropModal(cover);},450);
 });
 const inp=$('#cover-file');
 if(inp)inp.onchange=e=>{const n=$('#cover-file-name');if(n)n.textContent=e.target.files[0]?.name||'选择一张照片作为我们的空间封面';};
}
/* 聊天页里的「换背景」：只管壁纸三件套，不用进空间设置翻一大张表。
   壁纸是 space 级设置，PUT /api/space 要带全量必填字段（name 等），所以这里摊上现有 space 再覆盖。 */
/* 背景色卡：按目标用户当前那份来画，切「设给谁」时整块重绘 */
function chatBgSwatches(uid){
 const cur=chatBgOf(uid),bg=cur.bg||'',wm=cur.media||'';
 return CHAT_BG_PRESETS.map(([key,label])=>{
  const on=key===bg;
  const art=key==='photo'
   ?(wm?`<span class="chat-wallpaper" aria-hidden="true" style="background-image:url('/media/${esc(wm)}?preview=true')"></span>`:'<span class="pico" aria-hidden="true">📷</span>')
   :(key?`<span class="chat-wallpaper" data-bg="${key}" aria-hidden="true"></span>`:'');
  return `<button type="button" class="wallpaper-swatch${on?' selected':''}${key==='photo'&&!wm?' photo-empty':''}" data-bg="${key}" aria-pressed="${on}">${art}<b>${label}</b></button>`;
 }).join('');
}
function chatBgForm(){
 const s=state.me.space||{},me=state.me.user.id;
 const cur=chatBgOf(me);
 const targetOpts=(state.me.users||[]).map(u=>`<option value="${u.id}" ${u.id===me?'selected':''}>${u.id===me?'我自己':esc(u.name)+'（TA 的手机）'}</option>`).join('');
 simpleForm('聊天背景',`<div class="wallpaper-picker"><label>设给谁<select name="chat_bg_target" id="bg-target">${targetOpts}</select></label><div class="wallpaper-swatches" id="wallpaper-swatches">${chatBgSwatches(me)}</div><label class="wallpaper-dim-row">背景遮罩 <input type="range" name="chat_bg_dim" id="wallpaper-dim" min="0" max="80" step="5" value="${cur.dim??35}"><span id="wallpaper-dim-val">${cur.dim??35}%</span></label><label class="upload-tile file-picker-tile"><span class="upload-ico">🖼️</span><b>用你们的照片</b><small id="wallpaper-file-name">${cur.media?'已设置背景照片，可重新选择':'选一张照片铺满整个聊天背景'}</small><input type="file" id="wallpaper-file" accept="image/jpeg,image/png,image/webp"></label><button type="button" class="button soft" data-action="bg-album">从相册里选一张</button><div class="album-inline" id="bg-album-list" hidden></div><input type="hidden" name="chat_bg" value="${esc(cur.bg||'')}"><input type="hidden" name="chat_bg_media" value="${esc(cur.media||'')}"><p class="small-note">你们各看各的背景，互不打扰；但谁都能替对方换一张——上面选「TA 的手机」就行。</p></div>`,async(data)=>{
  let media=data.chat_bg_media||'';
  const file=$('#wallpaper-file').files[0];
  if(file)media=(await uploadFile(file)).id;
  const key=data.chat_bg||'';
  if(key==='photo'&&!media)throw new Error('请先选择一张照片');
  /* 只改壁纸三项 + 目标用户，其余原样回传：PUT /api/space 的 name 等字段是必填的，
     少了会被判 422，把「换个背景」变成一次莫名其妙的失败。 */
  await put('/space',{...s,chat_bg_target:data.chat_bg_target||me,chat_bg:key,chat_bg_media:key==='photo'?media:'',chat_bg_dim:Math.min(80,Math.max(0,Number(data.chat_bg_dim)||0))});
 });
 /* 切「设给谁」→ 换成那个人当前那套（色卡选中、遮罩、照片提示跟着变） */
 $('#bg-target').onchange=e=>{
  const t=e.target.value,cur=chatBgOf(t),dim=cur.dim??35;
  $('#wallpaper-swatches').innerHTML=chatBgSwatches(t);
  $('#simple-form [name=chat_bg]').value=cur.bg||'';
  $('#simple-form [name=chat_bg_media]').value=cur.media||'';
  $('#wallpaper-dim').value=dim;
  $('#wallpaper-dim-val').textContent=dim+'%';
  $('#wallpaper-file-name').textContent=cur.media?'已设置背景照片，可重新选择':'选一张照片铺满整个聊天背景';
 };
 $('#wallpaper-swatches').onclick=e=>{
  const btn=e.target.closest('.wallpaper-swatch');if(!btn)return;
  const key=btn.dataset.bg;
  if(key==='photo'&&!$('#simple-form [name=chat_bg_media]').value){$('#wallpaper-file').click();return;}
  $('#simple-form [name=chat_bg]').value=key;
  $$('.wallpaper-swatch').forEach(b=>{const on=b===btn;b.classList.toggle('selected',on);b.setAttribute('aria-pressed',String(on));});
 };
 $('#wallpaper-file').onchange=e=>{
  const f=e.target.files[0];if(!f)return;
  $('#wallpaper-file-name').textContent=f.name;
  $('#simple-form [name=chat_bg]').value='photo';
  $$('.wallpaper-swatch').forEach(b=>{const on=b.dataset.bg==='photo';b.classList.toggle('selected',on);b.setAttribute('aria-pressed',String(on));b.classList.remove('photo-empty');});
 };
 $('#wallpaper-dim').oninput=e=>{$('#wallpaper-dim-val').textContent=e.target.value+'%';};
}
function personalWishCard(r){const own=r.author===state.me.user.id,open=r.body.locked===false;return `<article class="card personal-wish-card${open?' opened':''}"><div class="card-header">${avatar(r.author)}<div><strong>${own?'你':'TA'}的个人心愿</strong><small>${open?'已解锁 · 内容只有你们两人能看见':'具体内容已加密保存'}</small></div>${own?`<div class="card-menu"><details class="more-menu"><summary aria-label="更多操作" title="更多操作">⋯</summary><div class="menu-pop"><button data-action="delete-record" data-id="${r.id}" class="danger">${icon('trash')} 删除</button></div></details></div>`:''}</div><h3 class="card-title">${esc(r.body.title)}</h3>${open?`<p class="card-text wish-plain">${esc(r.body.content||'')}</p>`:`<p class="card-text">${own?'这是你写下的个人心愿，输入密码即可回看内容。':'TA 留了一份心愿给你，输入一次密码后就能一直读到内容。'}</p><div class="inline-actions">${button('输入密码查看','unlock-personal-wish','soft','lock',`data-id="${r.id}"`)}</div>`}</article>`;}
function profileForm(){const u=state.me.user;simpleForm('让 TA 一眼认出你',field('昵称','name',u.name,'text','required maxlength="30"')+`<div class="file-picker"><span class="file-picker-title">头像照片</span><label class="upload-tile file-picker-tile"><span class="upload-ico">🖼️</span><b>选择头像照片</b><small id="avatar-file-name">${u.avatar?'已设置头像，可重新选择':'上传一张照片，让 TA 一眼认出你'}</small><input type="file" id="avatar-file" accept="image/jpeg,image/png,image/webp"></label></div>`+field('原密码（修改密码时填写）','old_password','','password')+field('新密码（不修改请留空）','new_password','','password','minlength="10"'),async(data)=>{let avatarId=u.avatar;const file=$('#avatar-file').files[0];if(file)avatarId=(await uploadFile(file)).id;const res=await put('/profile',{...data,avatar:avatarId});if(res.login_required){state.me=null;state.stream?.close();closeModal();await boot();}});$('#avatar-file').onchange=e=>{$('#avatar-file-name').textContent=e.target.files[0]?.name||'上传一张照片，让 TA 一眼认出你';};}
async function inviteModal(){const data=await post('/invite');const url=location.origin+'/?invite='+encodeURIComponent(data.token);openModal('邀请你，住进我的小世界',`<p class="meta">把这个链接私下发给另一半。邀请仅可使用一次，二十四小时内有效；重新生成会让旧链接失效。</p><label style="margin-top:18px">专属邀请链接<input id="invite-url" readonly value="${esc(url)}"></label><div class="form-actions" style="margin-top:18px">${button('复制邀请链接','copy-invite','primary')}</div>`);}
let photoIndex = 0;
function preloadPhoto(id){ if(!id) return; const im = new Image(); im.src = `/media/${id}?preview=true`; }
/* ── 图片查看器：满屏铺展 + 缩放/拖拽 ─────────────────────────────
   布局：.lightbox-wrap 是唯一舞台（flex:1，深色底），图片 contain 吃满；
   缩放是叠加在 <img> 上的 transform，translate 以舞台中心为原点。
   交互：滚轮 / 双指捏合（以指针为锚点）缩放，放大后拖拽平移到边缘为止，
   双击或连续两次点按在「适应屏幕」与 2.5× 之间切换，
   右下角浮条另有 −/+ 逐步缩放与「适应」复位。 */
const lbZoom = { s: 1, x: 0, y: 0, MIN: 1, MAX: 6 };
const lbPts = new Map();
let lbDrag = null, lbPinch = null, lbTap = { t: 0, x: 0, y: 0 };

function lbStageEl(){ return $('.lightbox-wrap'); }
function lbImgEl(){ return $('.lightbox-image'); }

function lbApply(){
 const img = lbImgEl(); if(!img) return;
 const stage = lbStageEl();
 if(stage){
  // 用 clientWidth/offsetWidth 而不是 getBoundingClientRect：
  // 弹窗有 pop-in 缩放动画，rect 会被祖先 transform 缩放，量出来偏小
  const sw = stage.clientWidth, sh = stage.clientHeight;
  const w = img.offsetWidth, h = img.offsetHeight;
  const maxX = Math.max(0, (w * lbZoom.s - sw) / 2);
  const maxY = Math.max(0, (h * lbZoom.s - sh) / 2);
  lbZoom.x = Math.min(maxX, Math.max(-maxX, lbZoom.x));
  lbZoom.y = Math.min(maxY, Math.max(-maxY, lbZoom.y));
 }
 img.style.transform = `translate3d(${lbZoom.x}px,${lbZoom.y}px,0) scale(${lbZoom.s})`;
 img.classList.toggle('zoomed', lbZoom.s > 1.01);
 const val = $('.lightbox-zoomval');
 if(val) val.textContent = Math.round(lbZoom.s * 100) + '%';
}
function lbReset(){ lbZoom.s = 1; lbZoom.x = 0; lbZoom.y = 0; lbApply(); }
/* 把图缩放到 next 倍，并让 (cx,cy) 这个屏幕点在缩放前后停在原处 */
function lbScaleTo(next, cx, cy){
 const stage = lbStageEl(); if(!stage) return;
 next = Math.min(lbZoom.MAX, Math.max(lbZoom.MIN, next));
 if(Math.abs(next - lbZoom.s) < .002) return;
 const r = stage.getBoundingClientRect();
 const px = (cx == null ? r.left + r.width / 2 : cx) - (r.left + r.width / 2);
 const py = (cy == null ? r.top + r.height / 2 : cy) - (r.top + r.height / 2);
 const k = next / lbZoom.s;
 lbZoom.x = px - (px - lbZoom.x) * k;
 lbZoom.y = py - (py - lbZoom.y) * k;
 lbZoom.s = next;
 lbApply();
}
function lbStep(f){ lbScaleTo(lbZoom.s * f); }
function lbToggle(cx, cy){ if(lbZoom.s > 1.01) lbReset(); else lbScaleTo(2.5, cx, cy); }

document.addEventListener('wheel', e => {
 const stage = lbStageEl();
 if(!stage || !stage.contains(e.target)) return;
 e.preventDefault();
 lbScaleTo(lbZoom.s * (e.deltaY < 0 ? 1.16 : 1 / 1.16), e.clientX, e.clientY);
}, { passive: false });

document.addEventListener('pointerdown', e => {
 const stage = lbStageEl();
 if(!stage || !stage.contains(e.target) || e.target.closest('.photo-arrow,.lb-zoom')) return;
 if(e.pointerType === 'mouse' && e.button !== 0) return;
 lbPts.set(e.pointerId, { x: e.clientX, y: e.clientY });
 try { stage.setPointerCapture(e.pointerId); } catch(_) {}
 if(lbPts.size === 1){
  lbDrag = { x: e.clientX, y: e.clientY, ox: lbZoom.x, oy: lbZoom.y, moved: false, t: Date.now() };
  lbPinch = null;
 } else if(lbPts.size === 2){
  const [a, b] = [...lbPts.values()];
  lbPinch = { d: Math.hypot(a.x - b.x, a.y - b.y), s: lbZoom.s };
  lbDrag = null;
  /* 第二根手指落下：进行中的切图/关闭手势作废，转入捏合 */
  if(lbSwipe)lbSwipeCancel();
 }
});

document.addEventListener('pointermove', e => {
 if(!lbPts.has(e.pointerId)) return;
 lbPts.set(e.pointerId, { x: e.clientX, y: e.clientY });
 if(lbPinch && lbPts.size >= 2){
  const [a, b] = [...lbPts.values()];
  const d = Math.hypot(a.x - b.x, a.y - b.y);
  if(lbPinch.d > 8) lbScaleTo(lbPinch.s * (d / lbPinch.d), (a.x + b.x) / 2, (a.y + b.y) / 2);
  return;
 }
 if(!lbDrag) return;
 const dx = e.clientX - lbDrag.x, dy = e.clientY - lbDrag.y;
 if(lbZoom.s > 1.01){
  /* 放大后的平移（原逻辑不变） */
  if(!lbDrag.moved && Math.abs(dx) + Math.abs(dy) < 5) return;
  lbDrag.moved = true;
  lbZoom.x = lbDrag.ox + dx;
  lbZoom.y = lbDrag.oy + dy;
  lbApply();
  return;
 }
 /* 未放大：横向拖=1:1 跟手换图，下拖=1:1 跟手关闭（sw 292） */
 if(lbSwitching) return;
 const img = lbImgEl();
 if(!img) return;
 if(!lbDrag.moved && Math.abs(dx) + Math.abs(dy) < 8) return;
 lbDrag.moved = true;
 const ids = lbIds();
 if(!lbSwipe){
  if(Math.abs(dx) > Math.abs(dy) && Math.abs(dx) > 10){
   const dir = dx < 0 ? 1 : -1, ni = lbIndex() + dir;
   if(ni < 0 || ni >= ids.length) lbSwipe = { axis: 'none' };
   else { lbSwipe = { axis: 'x', dir }; lbSwipeStart(dir, `/media/${ids[ni]}?preview=true`); }
  } else if(Math.abs(dy) > Math.abs(dx) && dy > 0){
   lbSwipe = { axis: 'y' }; lbDismissStart();
  } else return;
 }
 if(!lbSwipe || lbSwipe.axis === 'none') return;
 lbSamp = lbSamp || [];lbSamp.push({ x: e.clientX, y: e.clientY, t: Date.now() });
 if(lbSamp.length > 3) lbSamp.shift();
 const stage = lbStageEl(), sw = stage.clientWidth;
 if(lbSwipe.axis === 'x'){
  img.style.transform = `translate3d(${dx}px,0,0)`;
  if(lbGhost) lbGhost.style.transform = `translate3d(${lbSwipe.dir > 0 ? sw + dx : -sw + dx}px,0,0)`;
 } else {
  const d = Math.max(0, dy);
  img.style.transform = `translate3d(0,${d}px,0) scale(${1 - Math.min(d / 2400, .12)})`;
  if(lbSwipe.ov) lbSwipe.ov.style.background = `rgba(24,16,26,${Math.max(.12, 1 - d / 460)})`;
 }
});

function lbPointerEnd(e, allowTap){
 const d = lbDrag;
 if(lbPts.has(e.pointerId)) lbPts.delete(e.pointerId);
 if(lbPts.size < 2) lbPinch = null;
 if(lbPts.size === 0) lbDrag = null;
 if(allowTap && d && !d.moved && Date.now() - d.t < 320){
  const now = Date.now();
  if(now - lbTap.t < 340 && Math.hypot(e.clientX - lbTap.x, e.clientY - lbTap.y) < 44){
   lbTap.t = 0;
   lbToggle(e.clientX, e.clientY);
  } else lbTap = { t: now, x: e.clientX, y: e.clientY };
 }
 /* 手势收尾：按「距离 + 速度」判定提交还是弹回（动效库：绝不直接跳位） */
 if(!lbSwipe) return;
 const s = lbSwipe;lbSwipe = null;
 const img = lbImgEl(), stage = lbStageEl();
 if(!img || !stage){ lbSwipeCancel(); return; }
 let vx = 0, vy = 0;
 if(lbSamp && lbSamp.length >= 2){
  const a = lbSamp[0], b = lbSamp[lbSamp.length - 1], dt = Math.max(1, b.t - a.t);
  vx = (b.x - a.x) / dt; vy = (b.y - a.y) / dt;
 }
 lbSamp = null;
 if(s.axis === 'x'){
  const dx = e.clientX - d.x;
  const prog = s.dir === 1 ? -dx : dx;
  const commit = prog > stage.clientWidth * .28 || (vx * s.dir < -.5 && Math.abs(dx) > 20);
  stage.classList.remove('lb-drag');stage.classList.add('lb-anim');
  img.style.transition = 'transform var(--dur-3) var(--ease-out),opacity var(--dur-3) var(--ease-out)';
  if(commit){
   img.style.transform = `translate3d(${s.dir > 0 ? -stage.clientWidth : stage.clientWidth}px,0,0)`;
   img.style.opacity = .35;
   if(lbGhost) lbGhost.style.transform = 'translate3d(0,0,0)';
   const ni = lbIndex() + s.dir;
   lbSetIndex(ni);lbUpdateUI();
   setTimeout(() => lbReveal(`/media/${lbIds()[ni]}?preview=true`), 320);
  } else lbSwipeCancel();
 } else if(s.axis === 'y'){
  const dy = e.clientY - d.y;
  const commit = dy > 130 || vy > .6;
  if(commit){
   lbSwitching = true;stage.classList.remove('lb-drag');stage.classList.add('lb-anim');
   img.style.transition = 'transform .22s var(--ease-in),opacity .22s var(--ease-in)';
   img.style.transform = 'translate3d(0,70vh,0)';img.style.opacity = 0;
   /* 关闭路径没有 lbReveal 收尾，状态在这里手动复位，否则重开后翻页全被锁死 */
   setTimeout(() => { lbSwitching=false;lbSwipe=null;lbGhost=null;lbSamp=null;
    if(s.ov) s.ov.style.background = ''; closeModal(); }, 230);
  } else lbSwipeCancel();
 }
}
document.addEventListener('pointerup', e => lbPointerEnd(e, true));
document.addEventListener('pointercancel', e => lbPointerEnd(e, false));
/* 换图（src 变更）后回到适应屏幕，避免带着上一张的缩放比；
   同时按这张图的长宽比把外壳宽度收拢，别让竖图两边空着一大片黑 */
document.addEventListener('load', e => {
 const t = e.target;
 if(!t || !t.classList || !t.classList.contains('lightbox-image') || t.classList.contains('lb-ghost')) return;
 if(lbSwitching) return; /* 切换动画未收尾前不让 lbApply 抢写 transform */
 lbReset(); lbFitFrame();
}, true);

function lbFitFrame(pass){
 const modal = document.querySelector('.modal.wide');
 const stage = lbStageEl(), img = lbImgEl();
 if(!modal || !stage || !img || !img.naturalWidth) return;
 if(window.innerWidth <= 640){ modal.style.removeProperty('--lb-w'); return; }
 const sr = { w: stage.clientWidth, h: stage.clientHeight };
 const want = Math.ceil(sr.h * (img.naturalWidth / img.naturalHeight)) + 2;
 const target = Math.max(360, Math.min(want, Math.round(window.innerWidth * .94), 1240));
 modal.style.setProperty('--lb-w', target + 'px');
 // 收窄后底部按钮可能换行、舞台变矮，再纠一次
 if(!pass) requestAnimationFrame(() => lbFitFrame(2));
}
window.addEventListener('resize', () => { if($('.lightbox-body')) lbFitFrame(); });

const lbZoomBar = `<div class="lb-zoom"><button type="button" data-action="lb-out" aria-label="缩小">−</button><span class="lightbox-zoomval">100%</span><button type="button" data-action="lb-in" aria-label="放大">+</button><button type="button" class="lb-fit" data-action="lb-fit">适应</button></div>`;
function photoBodyHtml(){
 const photos = state.photos || [];
 if (!photos.length) return '';
 if (photoIndex < 0) photoIndex = 0;
 if (photoIndex >= photos.length) photoIndex = photos.length - 1;
 const p = photos[photoIndex];
 const arrows = `${photoIndex > 0 ? `<button type="button" class="photo-arrow left" data-action="photo-prev" aria-label="上一张">${icon('back')}</button>` : ''}${photoIndex < photos.length - 1 ? `<button type="button" class="photo-arrow right" data-action="photo-next" aria-label="下一张">${icon('arrow')}</button>` : ''}`;
 const caption = (p.caption || '').trim();
 return `<div class="lightbox-wrap"><img class="lightbox-image" src="/media/${p.id}?preview=true" alt="${esc(p.caption||'我们的照片')}" decoding="async">${arrows}${lbZoomBar}</div>${caption ? `<p class="lightbox-caption">${esc(caption)}</p>` : ''}<div class="lightbox-bar"><span class="lightbox-count">${photoIndex + 1} / ${photos.length}</span><div class="photo-detail-actions"><a class="button secondary small" href="/media/${p.id}?download=true" download>${icon('download')} 下载原文件</a>${button('回到这条时光','notice-detail','small soft','book',`data-id="${p.record_id}"`)}</div></div>`;
}
function renderPhotoModal(){
 const photos = state.photos || [];
 if (!photos.length) return;
 lbFromAlbum = true;
 openModal('收藏的瞬间', `<div class="lightbox-body">${photoBodyHtml()}</div>`, {wide:true});
 preloadPhoto(photos[photoIndex - 1]?.id);
 preloadPhoto(photos[photoIndex + 1]?.id);
}
/* ── 看图器切换引擎（sw 292，两个查看器共用）──────────────────────
   相册查看器（photoIndex/state.photos）与记录媒体查看器（mediaViewer.ids）
   以前各自 src 硬换。现在统一：
   · 按钮翻页 / 手势滑动走同一套动画——旧图带亮度衰减滑向一侧（-45%），
     新图从另一侧整幅滑入（视差式，两侧位移不同，动效库「画廊滑动」）；
   · 未放大时横向拖动 1:1 跟手换图、纵向下拉 1:1 跟手关闭（背景同步变暗），
     松手按「距离 + 速度」判定提交还是弹回，绝不直接跳位；
   · 只动 transform/opacity；放大师（s>1.01）保持原有平移/捏合；
   · 一镜到底（VT）只在进出场用，与切换互不干扰。 */
let lbSwitching=false,lbSwipe=null,lbGhost=null,lbSamp=null;
function lbIds(){ return lbFromAlbum ? (state.photos||[]).map(p=>p.id) : (mediaViewer.ids||[]); }
function lbIndex(){ return lbFromAlbum ? photoIndex : mediaViewer.i; }
function lbSetIndex(v){ if(lbFromAlbum) photoIndex=v; else mediaViewer.i=v; }
function lbCaption(){ if(!lbFromAlbum) return ''; const p=(state.photos||[])[lbIndex()]; return ((p&&p.caption)||'').trim(); }
/* 文案/计数/箭头/下载链接的统一刷新：两个查看器共用一份 */
function lbUpdateUI(){
 const body=$('.lightbox-body'); if(!body)return;
 const ids=lbIds(),i=lbIndex(),id=ids[i];
 const cnt=$('.lightbox-count',body);
 if(cnt&&ids.length>1){cnt.textContent=`${i+1} / ${ids.length}`;cnt.classList.remove('tick');void cnt.offsetWidth;cnt.classList.add('tick');}
 const cap=lbCaption();
 let capEl=$('.lightbox-caption',body);
 if(cap){ if(!capEl){capEl=document.createElement('p');capEl.className='lightbox-caption';$('.lightbox-wrap',body).after(capEl);} capEl.textContent=cap; }
 else if(capEl)capEl.remove();
 const wrap=$('.lightbox-wrap',body);
 if(wrap){
  wrap.querySelectorAll('.photo-arrow').forEach(b=>b.remove());
  const prevAct=lbFromAlbum?'photo-prev':'mv-prev',nextAct=lbFromAlbum?'photo-next':'mv-next';
  if(i>0)wrap.insertAdjacentHTML('beforeend',`<button type="button" class="photo-arrow left" data-action="${prevAct}" aria-label="上一张">${icon('back')}</button>`);
  if(i<ids.length-1)wrap.insertAdjacentHTML('beforeend',`<button type="button" class="photo-arrow right" data-action="${nextAct}" aria-label="下一张">${icon('arrow')}</button>`);
 }
 const dl=$('.photo-detail-actions a[download]',body);
 if(dl)dl.setAttribute('href',`/media/${id}?download=true`);
 const back=$('.photo-detail-actions [data-action="notice-detail"]',body);
 if(back)back.setAttribute('data-id',lbFromAlbum?((state.photos||[])[i]||{}).record_id||'':'');
 preloadPhoto(ids[i-1]);preloadPhoto(ids[i+1]);
}
/* 动画收尾：真图已换上新 src 且解码完成后，摘掉 ghost、复位缩放、重算外框 */
function lbReveal(srcUrl){
 const img=lbImgEl(),ghost=$('.lb-ghost'),wrap=lbStageEl();
 const fin=()=>{ if(ghost)ghost.remove(); lbGhost=null;lbSwipe=null;lbSamp=null;
  if(img){img.style.transition='';img.style.opacity='';}
  if(wrap)wrap.classList.remove('lb-anim','lb-drag');
  lbSwitching=false;lbReset();lbFitFrame(); };
 img.src=srcUrl;
 const p=img.decode?img.decode().catch(()=>{}):Promise.resolve();
 Promise.race([p,new Promise(r=>setTimeout(r,600))]).then(fin);
}
/* 按钮 / 键盘翻页：与手势提交同一套动画 */
function lbGo(dir){
 if(lbSwitching||lbZoom.s>1.01)return;
 const ids=lbIds(),i=lbIndex(),ni=i+dir;
 if(ni<0||ni>=ids.length)return;
 const stage=lbStageEl(),img=lbImgEl();
 if(!stage||!img)return;
 lbSwitching=true;stage.classList.add('lb-anim');
 const ghost=document.createElement('img');
 ghost.className='lightbox-image lb-ghost';ghost.alt='';ghost.draggable=false;
 ghost.src=`/media/${ids[ni]}?preview=true`;
 ghost.style.transform=`translate3d(${dir>0?100:-100}%,0,0)`;
 stage.appendChild(ghost);
 requestAnimationFrame(()=>{ghost.style.transform='translate3d(0,0,0)';
  img.style.transition='transform var(--dur-3) var(--ease-out),opacity var(--dur-3) var(--ease-out)';
  img.style.transform=`translate3d(${dir>0?-45:45}%,0,0)`;img.style.opacity=.35;});
 lbSetIndex(ni);lbUpdateUI();
 setTimeout(()=>lbReveal(`/media/${ids[ni]}?preview=true`),330);
 preloadPhoto(ids[ni+dir]);
}
/* 手势铺场：先放 ghost 在目标侧、舞台进入「跟手」态（关掉过渡才 1:1 跟手） */
function lbSwipeStart(dir,url){
 const stage=lbStageEl();stage.classList.add('lb-drag');
 const ghost=document.createElement('img');
 ghost.className='lightbox-image lb-ghost';ghost.alt='';ghost.draggable=false;ghost.src=url;
 const sw=stage.clientWidth;
 ghost.style.transform=`translate3d(${dir>0?sw:-sw}px,0,0)`;
 stage.appendChild(ghost);lbGhost=ghost;lbSwipe.dir=dir;lbSwipe.sw=sw;
}
function lbDismissStart(){ lbStageEl().classList.add('lb-drag'); lbSwipe.ov=$('.modal-overlay'); }
/* 弹回：没过阈值的滑动沿原路回位，ghost 退场 */
function lbSwipeCancel(){
 const img=lbImgEl(),s=lbSwipe;
 if(lbGhost){const g=lbGhost;g.style.transition='transform var(--dur-2) var(--ease-out)';
  g.style.transform=`translate3d(${s&&s.axis==='x'?(s.dir>0?s.sw:-s.sw):0}px,0,0)`;
  setTimeout(()=>g.remove(),240);}
 if(img){img.style.transition='transform var(--dur-2) var(--ease-out),opacity var(--dur-2) var(--ease-out)';
  img.style.transform='';img.style.opacity='';
  setTimeout(()=>{img.style.transition='';img.style.opacity='';},240);}
 const ov=$('.modal-overlay');if(ov&&s&&s.ov)ov.style.background='';
 lbStageEl().classList.remove('lb-drag');
 lbSwipe=null;lbGhost=null;lbSamp=null;
}
/* 图片查看器分两条路：
   · state.photos 里的（时光/相册照片）→ 原「收藏的瞬间」，可以翻遍整个相册；
   · 不在相册里的（聊天消息、留言、导入记录里带的图）→ 按**它所属的那条记录**单独看。
   以前只有第一条，聊天里的图在相册里查不到，idx 变 -1 落到第一张，
   于是"点聊天里的照片"会莫名其妙跳到收藏相册的第一张。 */
/* ── 「一镜到底」：缩略图 → 全屏 ─────────────────────────────────────
   View Transitions 是 WebView 111+ 的系统能力：给新旧两张图同一个
   view-transition-name，浏览器自己把前者的矩形插值到后者，中间做形变 +
   交叉淡出。不用手写 FLIP，也不用测量两个元素的坐标。
   不支持（老 WebView）就静默退回原来的直接切换，行为完全不变。 */
const VT_NAME = 'lb-photo';
/* 当前查看器是从相册进来的、还是从某条记录（聊天消息/留言/通知）进来的。
   photoIndex 是相册专用的全局下标，从记录进来时它还是上一次看相册的遗留值，
   拿它去找缩略图会飞到一张不相干的图上，所以退场必须按来源分流。 */
let lbFromAlbum = false;
function vtOk(){ return typeof document.startViewTransition === 'function'; }
function vtClear(){
 const img = $('.lightbox-image');
 if(img) img.style.viewTransitionName = '';
 document.querySelectorAll('[data-action="photo"]').forEach(b => { if(b.style.viewTransitionName) b.style.viewTransitionName = ''; });
}
/* 大图先解码再转场：否则转场截到的是空白 <img>，会先淡出一块白再出图。
   带上限，图片慢的时候不让点击没反应。 */
function vtWarm(id, ms = 400){
 return new Promise(res => {
  const im = new Image(); let done = false;
  const fin = () => { if(done) return; done = true; res(); };
  im.onload = () => { const p = im.decode ? im.decode().catch(() => {}) : Promise.resolve(); p.then(fin, fin); };
  im.onerror = fin;
  im.src = `/media/${id}?preview=true`;
  if(im.complete && im.naturalWidth) fin();
  setTimeout(fin, ms);
 });
}
function photoModal(mid){
 const idx = (state.photos || []).findIndex(p => p.id === mid);
 if(idx < 0) return recordMediaModal(mid);
 photoIndex = idx;
 const src = [...document.querySelectorAll('[data-action="photo"]')].find(b => b.dataset.id === mid);
 if(!vtOk() || !src) return renderPhotoModal();
 src.style.viewTransitionName = VT_NAME;
 vtWarm(state.photos[idx].id).then(() => {
 /* 🔴 回调里必须先把缩略图的 name 摘掉。View Transitions 的「旧快照」在回调
    **之前**采样（这时缩略图带 name，正好当起点），「新快照」在回调**之后**采样；
    如果新 DOM 里缩略图和新大图同时叫 lb-photo，浏览器会直接报
    "Unexpected duplicate view-transition-name" 并把整个转场 abort —— 缩略图
    还在页面上（相册没被卸载），不摘就一定撞。 */
 const t = document.startViewTransition(() => {
  if(src.style.viewTransitionName) src.style.viewTransitionName = '';
  renderPhotoModal();
  const img = $('.lightbox-image');
  if(img) img.style.viewTransitionName = VT_NAME;
 });
 t.ready.catch(() => {});          /* abort 时 ready 会 reject，不接就是 unhandled */
 t.finished.then(vtClear, vtClear);
 });
 return;
}
/* 反向：关掉看图器时让图飞回它来的那个缩略图。
   只有「来源缩略图还在当前视口里」才做——从聊天消息/通知点进来的图，相册页根本
   不在当前页；缩略图也可能已经滚出屏幕。这两种情况硬飞会让图窜到屏幕外，
   比直接关更难看，所以一律退回普通关闭。 */
function photoReturnEl(){
 const p = (state.photos || [])[photoIndex];
 if(!p) return null;
 const el = [...document.querySelectorAll('[data-action="photo"]')].find(b => b.dataset.id === p.id);
 if(!el) return null;
 const r = el.getBoundingClientRect();
 if(r.width < 4 || r.bottom < 0 || r.top > (window.innerHeight || 0)) return null;
 return el;
}
function closePhotoViewer(){
 // 2.9.2 地图抽屉进来的查看器：关闭时把相册翻页集合还原（地图视野不受影响）
 if(state.mapPhotosBackup){state.photos=state.mapPhotosBackup;state.mapPhotosBackup=null;}
 const img = $('.lightbox-image');
 if(!vtOk() || !img || !lbFromAlbum) return closeModal();
 const el = photoReturnEl();
 if(!el) return closeModal();
 /* focusReturn 是打开前那个缩略图按钮；转场期间 focus 会让浏览器去滚它，
    快照跟着位移 → 图会歪着飞。转场这条路直接把焦点交还省掉。 */
 focusReturn = null;
 img.style.viewTransitionName = VT_NAME;
 const t = document.startViewTransition(() => {
  img.style.viewTransitionName = '';
  closeModal();
  el.style.viewTransitionName = VT_NAME;
 });
 t.ready.catch(() => {});
 t.finished.then(vtClear, vtClear);
}
/* 单条记录内的图片查看器：只在这条消息/这条动态的图之间左右翻，不串到别人的相册 */
const mediaViewer = {ids:[], i:0};
function recordMediaIds(mid){
 const rec=(state.records||[]).find(r=>(r.media||[]).some(m=>m.id===mid));
 const imgs=(rec?.media||[]).filter(m=>!m.mime||m.mime.startsWith('image/'));
 return {ids: imgs.length?imgs.map(m=>m.id):[mid], title: rec?kindLabel[rec.kind]||'我们的记录':'照片'};
}
function mediaViewerHtml(innerOnly=false){
 const {ids,i}=mediaViewer;
 const arrows=`${i>0?`<button type="button" class="photo-arrow left" data-action="mv-prev" aria-label="上一张">${icon('back')}</button>`:''}${i<ids.length-1?`<button type="button" class="photo-arrow right" data-action="mv-next" aria-label="下一张">${icon('arrow')}</button>`:''}`;
 const inner=`<div class="lightbox-wrap"><img class="lightbox-image" src="/media/${ids[i]}?preview=true" alt="聊天图片" decoding="async">${arrows}${lbZoomBar}</div><div class="lightbox-bar">${ids.length>1?`<span class="lightbox-count">${i+1} / ${ids.length}</span>`:'<span></span>'}<div class="photo-detail-actions"><a class="button secondary small" href="/media/${ids[i]}?download=true" download>${icon('download')} 下载原文件</a></div></div>`;
 return innerOnly?inner:`<div class="lightbox-body">${inner}</div>`;
}
function recordMediaModal(mid){
 const {ids,title}=recordMediaIds(mid);
 mediaViewer.ids=ids; mediaViewer.i=Math.max(0,ids.indexOf(mid));
 lbFromAlbum = false;
 openModal(title, mediaViewerHtml(), {wide:true});
}
function videoModal(id){
 const m = (state.records || []).flatMap(r => r.media || []).find(x => x.id === id);
 openModal(m?.name || '视频', `<video class="lightbox-video" controls autoplay playsinline src="/media/${id}?preview=true"></video>`, {wide:true});
}

function channelForm() {
 const configs={smtp:[['host','邮件服务器地址','text','SMTP host'],['port','端口','number','465 或 587'],['username','登录用户名','text','SMTP username'],['password','邮箱授权码','password','SMTP password'],['from','发件邮箱','email'],['to','收件邮箱','email']],bark:[['key','设备密钥','password','Device Key'],['url','服务地址（默认 https://api.day.app）','url']],serverchan:[['key','发送密钥','password','SendKey']],pushplus:[['token','访问令牌','password','Token']],wecom:[['url','机器人地址','url','Webhook URL']],webhook:[['url','Webhook 地址','url','https://'],['token','访问令牌（可选）','password','Bearer Token']],telegram:[['token','机器人令牌','password','Bot Token，形如 数字:字母'],['chat_id','群组 ID','text','Chat ID，群聊为负数']],dingtalk:[['token','访问令牌','password','access_token'],['secret','加签密钥','password','SEC 开头']],feishu:[['token','Webhook 令牌','password','token'],['secret','签名校验密钥','password','secret']],ntfy:[['host','服务地址','url','https://ntfy.sh'],['topic','主题名称','text','Topic']]};
 simpleForm('添加一个通知渠道',selectField('渠道类型','kind',Object.entries(channelNames),'smtp')+field('给渠道起个名字','name','','text','required')+'<div id="channel-config" class="modal-form"></div><label>接收哪些提醒</label><div class="form-row">'+Object.entries(eventNames).map(([id,label])=>`<label class="switch-row">${label}<input type="checkbox" name="event-${id}" checked></label>`).join('')+'</div><div class="form-row">'+field('免打扰开始（小时）','quiet_start',22,'number','min="0" max="23" required')+field('免打扰结束（小时）','quiet_end',8,'number','min="0" max="23" required')+'</div>'+field('最短发送间隔（秒）','interval',300,'number','min="0" max="86400" required')+'<p class="small-note">开始与结束相同表示全天接收。聊天消息会合并提醒。保存后可发送测试消息。</p>',async(data,form)=>{const config={};configs[data.kind].forEach(([id])=>{if(data['config-'+id])config[id]=data['config-'+id];});await post('/channels',{kind:data.kind,name:data.name,config,events:Object.keys(eventNames).filter(id=>data['event-'+id]),quiet_start:Number(data.quiet_start),quiet_end:Number(data.quiet_end),interval:Number(data.interval),enabled:true});});
 const update=()=>{const kind=$('[name=kind]',$('#simple-form')).value;$('#channel-config').innerHTML=configs[kind].map(([id,label,type,hint])=>field(label,'config-'+id,id==='port'?'465':'',type,(kind==='bark'&&id==='url')||(kind==='webhook'&&id==='token')?'':'required',hint||'')).join('');};$('[name=kind]',$('#simple-form')).onchange=update;update();
}

async function sendChat(body,clientId=uuid()) {
 const pending=pendingChats();if(!pending.some(p=>p.client_id===clientId)){pending.push({client_id:clientId,body});setPending(pending);}
 if(state.chatFailed)delete state.chatFailed[clientId];
 /* 就地重绘 pending 行：发送中的点阵态立即可见（以前只在失败后才出现） */
 paintChat($('#chat-log'));scrollChat();
 try {const rec=await post('/records',{kind:'chat',body,client_id:clientId});state.justSent=rec&&rec.id;setPending(pendingChats().filter(p=>p.client_id!==clientId));}catch(e){state.chatFailed=state.chatFailed||{};state.chatFailed[clientId]=true;paintChat($('#chat-log'));scrollChat();throw e;}
}

/* 点赞爆点：粒子从按钮中心喷出，带重力、逐粒淡出（动效库：粒子有来源有退场，
   全站只此一处、画在同一个 canvas 上）。尊重系统减动效设置。 */
let likeBurstCv=null;
function likeBurst(x,y){
 if(matchMedia('(prefers-reduced-motion: reduce)').matches||document.hidden)return;
 if(!likeBurstCv){likeBurstCv=document.createElement('canvas');likeBurstCv.className='like-burst';document.body.append(likeBurstCv);}
 const cv=likeBurstCv,dpr=Math.min(2,window.devicePixelRatio||1);
 cv.width=innerWidth*dpr;cv.height=innerHeight*dpr;
 cv.style.cssText='position:fixed;inset:0;z-index:300;pointer-events:none';
 const ctx=cv.getContext('2d');ctx.scale(dpr,dpr);
 const col=getComputedStyle(document.documentElement).getPropertyValue('--primary').trim()||'#e56b8c';
 const parts=[];for(let i=0;i<9;i++){const a=-Math.PI/2+(i-4)*.3;const sp=110+Math.random()*80;
  parts.push({x:x,y:y,vx:Math.cos(a)*sp,vy:Math.sin(a)*sp-50,r:2+Math.random()*2.5,life:1});}
 let last=performance.now();
 (function tick(now){
  const dt=Math.min(.05,(now-last)/1000);last=now;
  ctx.clearRect(0,0,innerWidth,innerHeight);
  let alive=0;
  for(const p of parts){p.life-=dt*1.7;if(p.life<=0)continue;alive++;
   p.vy+=300*dt;p.x+=p.vx*dt;p.y+=p.vy*dt;
   ctx.globalAlpha=Math.max(0,p.life);ctx.fillStyle=col;
   ctx.beginPath();ctx.arc(p.x,p.y,p.r*(0.4+p.life*0.6)+0.4,0,7);ctx.fill();}
  if(alive)requestAnimationFrame(tick);else{cv.remove();likeBurstCv=null;}
 })(last);
}
async function act(action,id,el) {
 const r=state.records.find(x=>x.id===id);
 if(action==='reload')return boot();
 if(action==='load-more-timeline'){await loadTimeline(false);return renderPage();}
 if(action==='week-prev'||action==='week-next'){const next=(state.weekOffset||0)+(action==='week-prev'?-1:1);if(next>0)return;state.weekOffset=next;state.weekly=null;renderPage();await loadSpecial();return renderPage();}
 if(action==='week-copy'){const w=state.weekly;if(!w)return;const text=[`${w.label}的回忆周报（${w.start} 至 ${w.end}）`,w.message,`记录 ${w.total} 条 · 照片 ${w.photos} 张 · 有记录 ${w.days_active} 天`,`喜欢 ${w.likes} 次 · 留言与评论 ${w.comments} 条`].join('\n');try{await navigator.clipboard.writeText(text);toast('周报文字已复制');}catch{toast('复制失败，请手动选择文字');}return;}
 if(action==='toggle-dark'){const pref=localStorage.getItem(DARK_KEY)||'auto';const isDark=document.documentElement.classList.contains('dark');localStorage.setItem(DARK_KEY,isDark?'off':'on');applyDarkMode();const btn=el||$('#dark-toggle');if(btn)btn.innerHTML=icon(document.documentElement.classList.contains('dark')?'sun':'moon');return;}
 if(action==='open-search'){openSearchPanel();return;}
 if(action==='close-modal')return closePhotoViewer();
 if(action==='record-audio')return;
 if(action==='quick-drawer'){openQuickDrawer();return;}
 if(action==='quick-drawer-toggle'){setQuickDrawer(!quickDrawerOpen);return;}
 if(action==='quick-drawer-close'){closeQuickDrawer();return;}
 if(action==='quick-pick'){onQuickDrawerPick(id);return;}
 if(action==='compose')return composer();
 if(action==='upload-album')return composer('post',null,{album:state.album||''});
 // 点日历某一天：切到那天去记录（记录项在记录卡里改，日历只负责选日期）
 if(action==='period-day'||action==='period-pick'){
  if(Date.now()-periodSwipeAt<450)return; // 刚划过月，别把松手时补的那次点击当成选了这天
  state.periodDay=el.dataset.day||today();
  renderPage();
  $('.period-log')?.scrollIntoView({block:'center',behavior:'smooth'});
  return;
 }
 // 周条左右翻一周，只挪选中日期
 // 顶部日历按整月翻；选中日期跟着挪到下月同一天（月末自动夹到该月最后一天）
 if(action==='period-month'){
  state.periodDay=shiftMonth(state.periodDay||today(),Number(el.dataset.delta||0));
  return renderPage();
 }
 if(action==='period-log')return periodLogSheet(el.dataset.field||'',el.dataset.day||today());
 if(action==='period-start')return periodStart(el.dataset.day||today());
 if(action==='period-end')return periodEnd(el.dataset.day||today());
 if(action==='period-more')return periodMore(el.dataset.day||today());
 // 分析页是 together 下的一个 tab，返回就是回到生理期页
 if(action==='period-analysis')return navigate('together','period-analysis');
 if(action==='period-back')return navigate('together','period');
 if(action==='period-del-episode'){
  const ids=String(el.dataset.ids||'').split(',').filter(Boolean);
  return confirmAction('删掉这次经期？',`这次经期被拆成了 ${ids.length} 段记录，会一起进回收站，回收站不会自动删除，可随时恢复。`,async()=>{for(const one of ids)await del('/records/'+one);await refresh();});
 }
 if(action.startsWith('new-')){const kind=action.slice(4);return kind==='channel'?channelForm():kind==='personal-wish'?personalWishForm():recordForm(kind);}
 if(action==='unlock-personal-wish')return unlockPersonalWish(id);
 if(action.startsWith('tool-'))return navigate('together',action.slice(5));
 // 分析页是从生理期页进去的，顶栏返回就退回生理期，而不是跳回工具宫格
 if(action==='tools-back'){
  if(state.page==='together'&&state.tab==='period-analysis')return goBack('together','period');
  if(state.page==='together'&&state.tab==='trips'&&state.routeParam)return goBack('together','trips');
  if(state.page==='watch'&&state.tab&&state.tab!=='room')return goBack('watch','room');
  if(state.page==='memories'&&state.tab&&state.tab!=='list')return goBack('memories','list');
  if(state.page==='settings'&&state.tab)return goBack('settings','');
  if(state.page==='albums'&&state.tab==='map')return goBack('albums','');
  if(state.page==='on-this-day'||state.page==='yearbook')return goBack('home','');
  if(state.page==='profile')return goBack('home','');
  return goBack('together','');
 }
 if(action==='mood')return recordForm('mood');
 if(action==='mood-quick')return quickMoodForm();
 if(action==='mood-history')return navigate('together','mood');
 if(action==='personal-tab')return id==='settings'?navigate('settings'):navigate('personal',id);
 if(action==='album-filter'){state.album=id;state.albumPhotos=null;state.albumNextCursor=null;return renderPage();}
 if(action.startsWith('peer-')&&typeof handlePeerAction==='function'){await handlePeerAction(action,id,el);return;}
 if(action.startsWith('trip-')&&typeof handleTripAction==='function'){await handleTripAction(action,id,el);return;}
 if(action.startsWith('watch-')&&typeof handleWatchAction==='function'){await handleWatchAction(action,id,el);return;}
 if(action==='album-density'){state.albumCols=state.albumCols===4?3:4;return renderPage();}
 if(action==='album-month-jump'){
  const heads=[...document.querySelectorAll('.album-group[data-month-key]')].map(sec=>({key:sec.dataset.monthKey,label:sec.querySelector('h3')?.textContent||sec.dataset.monthKey}));
  if(!heads.length)return toast('暂无可跳转的月份');
  openModal('跳转到月份',`<div class="chip-row">${heads.map(h=>`<button type="button" class="chip-btn" data-action="album-month-go" data-id="${esc(h.key)}">${esc(h.label)}</button>`).join('')}</div>`);
  return;
 }
 if(action==='album-month-go'){closeModal();const sec=document.querySelector(`.album-group[data-month-key="${CSS.escape(id)}"]`);if(sec)sec.scrollIntoView({behavior:'smooth',block:'start'});return;}
 if(action==='album-lock-unlock')return openAlbumLockUnlock(el?.dataset?.scope||'shared');
 if(action==='album-lock-setup')return openAlbumLockPassword(el?.dataset?.scope||'shared');
 if(action==='album-lock-clear'){state.unlockedAlbumScopes={shared:false,personal:false};state.albumPhotos=null;toast('加密相册已重新上锁');return renderPage();}
 if(action==='album-trips-toggle'){state.mapShowTrips=!state.mapShowTrips;state.routeParam=state.mapShowTrips?'trips':'';return renderPage();}
 if(action==='album-dup-check'){
  const inp=document.createElement('input');inp.type='file';inp.multiple=true;inp.accept='image/*';inp.style.display='none';document.body.appendChild(inp);
  inp.onchange=async()=>{
   const fs=[...(inp.files||[])].slice(0,100);inp.remove();if(!fs.length)return;
   try{
    toast('正在计算指纹查重…');
    const files=await Promise.all(fs.map(async f=>{const buf=await f.arrayBuffer();const digest=[...new Uint8Array(await crypto.subtle.digest('SHA-256',buf))].map(b=>b.toString(16).padStart(2,'0')).join('');return {size:f.size,digest};}));
    const res=await post('/photos/duplicates',{files});
    const dupCount=(res.duplicates||[]).length;
    toast(dupCount?`发现 ${dupCount} 张重复照片${res.complete?'':'（部分大文件未完整扫描）'}`:'未发现重复照片');
   }catch(e){toast(e.message||'查重失败');}
  };
  inp.click();return;
 }
 if(action==='album-map'){state.albumView='map';state.albumPhotos=null;return navigate('albums','map',state.mapShowTrips?'trips':'');}
 if(action==='photo-map-close'){window.PhotoMap&&PhotoMap.closeDrawer();return;}
 if(action==='photo-map-open'){
  const drawer=el.closest('#photo-map-drawer');
  let ids=[];try{ids=JSON.parse(drawer?.dataset.photos||'[]');}catch{}
  const idx=Number(el.dataset.index||0);
  if(!ids.length)return;
  /* 查看器翻页集合临时切到本簇照片（关闭后由 photo-map 恢复），复用现有 photoModal */
  state.mapPhotosBackup=state.mapPhotosBackup||state.photos;
  state.photos=ids.map(mid=>({id:mid}));
  photoModal(ids[idx]);
  return;
 }
 if(action==='album-view'){const next=el.dataset.view==='date'?'date':'album';state.albumView=next;if(state.tab==='map'){state.tab='';state.routeParam='';history.replaceState(null,'',location.pathname+'#albums');}state.albumPhotos=null;state.albumNextCursor=null;state.albumHasMore=false;return renderPage();}
 if(action==='edit-record')return recordForm(r.kind,r);
 if(action==='delete-record')return confirmAction('暂时收起这份回忆？',r.kind==='album'?'只删除相册分类，里面的照片仍会保留在全部照片中。':'记录会进入作者的回收站，回收站不会自动删除，可随时恢复。',async()=>{await del('/records/'+id);if(state.album===id)state.album='';});
 if(action==='restore'){await post('/records/'+id+'/restore');await refresh();return toast('回忆已恢复');}
 if(action==='purge')return confirmAction('彻底删除这份回忆？','删除后无法恢复，这条记录及其独占的附件会被永久删除。',async()=>{await post('/records/'+id+'/purge');await refresh();return toast('已彻底删除');});
 if(action==='like'){
  const liked=r&&r.likes.includes(state.me.user.id);
  await post('/records/'+id+'/like');
  /* 点赞（非取消）才有反馈：按钮本体弹性放大 + 一次粒子从按钮中心喷出 */
  if(!liked&&el){try{el.animate([{transform:'scale(1)'},{transform:'scale(1.3)',offset:.35},{transform:'scale(1)'}],{duration:220,easing:'cubic-bezier(.34,1.4,.64,1)'});}catch{}const rc=el.getBoundingClientRect();likeBurst(rc.left+rc.width/2,rc.top+rc.height/2);}
  return refresh();
 }
 if(action==='comment')return simpleForm('留一句温柔的回应','<label>你的回复<textarea name="content" required maxlength="5000"></textarea></label>',data=>post('/records/'+id+'/comments',data),'发送回复');
 if(action==='delete-comment')return confirmAction('删除这条回复？','删除后无法恢复。',()=>del('/comments/'+id));
 if(action==='answer'){const old=(r.answers||[]).find(a=>a.author===state.me.user.id);return simpleForm(r.body.title,`<label>我的答案<textarea name="content" required maxlength="5000">${esc(old?.content||'')}</textarea></label>`,data=>post('/records/'+id+'/answer',data));}
 if(action==='check'){await post('/records/'+id+'/check');await refresh();return toast('今天也一起向前了一小步');}
 if(action==='toggle-wish'){await put('/records/'+id,{base_body:r.body,kind:'wish',body:{...r.body,done:!r.body.done}});return refresh();}
 if(action==='toggle-quest'){await put('/records/'+id,{base_body:r.body,kind:'quest',body:{...r.body,done:!r.body.done}});return refresh();}
 if(action==='add-quest'){await post('/records',{kind:'quest',body:{title:el.dataset.title,category:el.dataset.cat,done:false},client_id:uuid()});return refresh();}
 /* 整页批量：默认双人可见，但健康数据必须能一键收回 */
 if(action==='love-card')return loveCardImage();
 if(action==='wish-memory')return composer('post',null,{title:'一起实现：'+r.body.title,content:r.body.content||'',completion_post:r.id});
 if(action==='anniversary-memories'){state.filters={date:el.dataset.date};return navigate('timeline');}
 if(action==='photo')return photoModal(id);
 if(action==='video')return videoModal(id);
 if(action==='photo-prev')return lbGo(-1);
 if(action==='photo-next')return lbGo(1);
 if(action==='mv-prev')return lbGo(-1);
 if(action==='mv-next')return lbGo(1);
 if(action==='lb-in')return lbStep(1.6);
 if(action==='lb-out')return lbStep(1/1.6);
 if(action==='lb-fit')return lbReset();
 if(action==='space')return spaceForm();
 if(action==='theme-form')return themeForm();
 if(action==='home-bg')return homeBgForm();
 if(action==='chat-bubble')return bubblePicker();
 if(action==='cover-pick')return pickCover();
 if(action==='cover-album')return albumInline($('#cover-album-list'),mid=>{const h=$('#cover-album');if(h)h.value=mid;const n=$('#cover-file-name');if(n)n.textContent='已从相册选好，保存后生效';});
 if(action==='bg-album')return albumInline($('#bg-album-list'),mid=>{
  const f=$('#simple-form');
  const m=f&&f.querySelector('[name=chat_bg_media]');if(m)m.value=mid;
  const k=f&&f.querySelector('[name=chat_bg]');if(k)k.value='photo';
  const n=$('#wallpaper-file-name');if(n)n.textContent='已从相册选好，保存后生效';
 });
 if(action==='cover-crop')return coverCropModal();
 if(action==='profile')return profileForm();
 if(action==='invite')return inviteModal();
 if(action==='copy-invite'){const input=$('#invite-url');input.select();try{await navigator.clipboard.writeText(input.value);toast('邀请链接已复制');}catch{toast('请长按或按 Ctrl+C 复制链接');}return;}
 /* 对方手机还装着旧版、或根本进不来时，直接把安卓包地址发给他最省事 */
 if(action==='copy-apk-link'){let u;try{u=new URL(state.apkMirror||'/apk/download',location.origin).href;}catch{u=state.apkMirror||'';}try{await navigator.clipboard.writeText(u);toast('下载链接已复制，可以直接发给对方');}catch{toast('复制失败，地址是：'+u);}return;}
 if(action==='logout'){const userId=state.me?.user.id;if(browserPushSupported()&&!isNativeApp()){try{await disableBrowserPush({silent:true});}catch{}}if(isNativeApp()){try{const push=nativePushBridge();if(push?.clearTopic)await push.clearTopic();nativePushTopic=null;}catch{}}await post('/logout');state.me=null;await clearPrivateSession(userId);closeModal();return boot();}
 if(action==='read-notices'){await post('/notices/read');return refresh();}
 if(action==='delete-read-notices'){const count=state.notices.filter(n=>n.event!=='chat'&&n.seen).length;if(!count)return toast('没有可删除的已读提醒');return confirmAction('删除已读提醒？',`将删除 ${count} 条已读提醒，不会影响未读提醒、动态或聊天记录。`,async()=>{const result=await api('/notices/read',{method:'DELETE'});toast(`已删除 ${result.deleted||0} 条已读提醒`);});}
 /* 账本往前/往后翻月：往后不允许超过当前月（未来没有账可看） */
 if(action==='ledger-month'){
  const cur=state.ledgerMonth||today().slice(0,7);
  const d=new Date(cur+'-01T00:00:00');
  d.setMonth(d.getMonth()+Number(el.dataset.delta||0));
  const next=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');
  state.ledgerMonth=next>today().slice(0,7)?today().slice(0,7):next;
  return renderPage();
 }
 if(action==='link-probe'){await runLinkProbe();return;}
 if(action==='link-use'){await useLinkRoute(id);return;}
 if(action==='kb-diag'){
  /* 键盘诊断导出：把 chat.js 键盘记录器（__kbRing）的原始数字放进弹窗，
     全选复制发给开发侧据实分析跳动。无内联脚本（CSP），复制靠手动全选。 */
  const log=(window.__kbRing&&window.__kbRing.length)
    ?window.__kbRing.map(r=>JSON.stringify(r)).join('\n')
    :'暂无记录：先去聊天页点一次输入框（键盘弹出再收起），回这里导出。';
  openModal('键盘诊断数据',`<p class="meta" style="margin:0 0 8px">共 ${window.__kbRing?window.__kbRing.length:0} 条记录。长按文本框全选复制，发给啊奴。</p><textarea readonly style="width:100%;height:46vh;font-size:var(--fs-xs);line-height:1.5;border:1px solid var(--line);border-radius:10px;padding:10px;background:var(--soft);color:var(--ink)">${esc(log)}</textarea><div class="form-actions" style="margin-top:12px"><button class="button primary" data-action="close-modal">关闭</button></div>`,{cleanup:null});
  return;
 }
 if(action==='check-update'){try{const s=await api('/status');state.appVersion={version:s.version,build:s.build};renderShell();
  if(isNativeApp()){
   /* App 内只比 App 版本：网页是随服务器一起更新的，与本机判断无关。 */
   let nv=await detectAppVersion();
   state.apkVersion=nv;
   const latest=String(s.apk_version||'').trim();
   const ignored=localStorage.getItem('love_ignore_apk')||'';
   if(!latest)toast('服务器暂未提供 APK 版本信息，请稍后再试');
   else if(nv==='unknown')showUpdateModal(latest,'',s);
   else if(!newerVer(latest,nv))toast('已是最新版本 v'+nv);
   else if(ignored===latest)toast('已是最新（v'+latest+'，你已忽略过此更新）');
   else showUpdateModal(latest,nv,s);
  } else {
   /* 浏览器：页面靠 Service Worker 自动更新，用构建号（sha-日期）判断本页是否最新，
      版本号相同也能发现新构建，不必再靠字母后缀区分。 */
   const latestBuild=String(s.build||''),mine=String(state.localBuild||'');
   if(latestBuild&&mine&&latestBuild!==mine)toast('网页已更新到 v'+s.version+'，刷新页面即可加载新版');
   else toast('已是最新版本 v'+s.version);
  }
 }catch{openModal('检查更新失败','<p class="meta" style="margin:0">网络好像不太顺畅，点下方重试。</p><div class="form-actions" style="margin-top:12px"><button class="button primary" data-action="check-update">重试</button><button class="button soft" data-action="close-modal">取消</button></div>',{cleanup:null});}return;}
 if(action==='chat-asr'&&r){
  const audio=(r.media||[]).find(m=>String(m.mime||'').startsWith('audio/'));
  if(!audio)return toast('没有找到可转写的语音');
  toast('正在识别语音文字…');
  try{
   const res=await post('/asr',{media_id:audio.id});
   openModal('语音转文字',`<p class="answer-box">${esc(res.text||'未能识别出文字')}</p>${res.cached?'<p class="small-note" style="margin-top:8px">来自缓存结果</p>':''}`);
  }catch(e){toast(e.message||'转文字失败');}
  return;
 }
 if(action==='notice-detail'){closeModal();const nid=el?.dataset?.nid;if(nid){try{await post('/notices/'+encodeURIComponent(nid)+'/read',{});}catch{}}const detail=await api('/records/'+id);const unread=state.notices.filter(n=>n.record_id===id&&!n.seen);if(unread.length){try{await post('/notices/read?record_id='+encodeURIComponent(id));await refresh();}catch{}}if(detail.kind==='chat')return navigate('messages');openModal('这一刻的故事',recordCard(detail),{wide:true});return;}
 if(action==='chat-attachment')return composer('chat');
 /* ── 输入栏「更多功能」面板 ───────────────────────────────── */
if(action==='chat-fn'){const p=$('#chat-fn');if(!p)return;
 const d=$('#sticker-dock');if(d)d.hidden=true;
 /* 功能面板与键盘是「同高互斥」的两块区域（面板高度 = 该机键盘实际高度，
    由 chat.js:noteKbPanel 记录）。
   两件事必须分开做，否则就是主人说的「点加号先降高度再弹面板」：
     · 键盘没开 → fnOpen()：面板 170ms 从底部滑出，输入栏跟着上移
     · 键盘开着 → 先 blur 收键盘，再 fnTakeover()：面板**从键盘剩余的高度接管**，
       键盘落多少面板长多少，两者之和恒定，输入栏一下都不动
   曾经写成「先等键盘收干净再开面板」（轮询 --kb-h + 800ms 兜底），凭空多出
   200~800ms 延迟；后来改成同帧硬切，面板瞬间出现、输入栏瞬移——都不是要的手感。 */
 const wasOpen=!p.hidden;
 if(wasOpen){fnClose();}
 else{
  if(document.activeElement&&document.activeElement.blur)document.activeElement.blur();
  fnTakeover();
 }
 return;}
 if(action==='chat-fn-close'){fnCloseNow();return;}
 if(action==='chat-pick'){fnCloseNow();return id==='camera'?$('#chat-shot')?.click():chatAlbumPick();}
 if(action==='chat-voice'){fnCloseNow();return chatVoiceToggle();}
 if(action==='chat-locate')return chatLocate();
 if(action==='chat-open-map'){
  const lat=parseFloat(el.dataset.lat||''),lng=parseFloat(el.dataset.lng||'');
  if(!isFinite(lat)||!isFinite(lng))return toast('这条位置信息不完整');
  return openMap(lat,lng,'我们的位置');
 }
 if(action==='chat-song'){fnCloseNow();return songPicker();}
 if(action==='song-tab'){state.songTab=id;$$('.ss-tab').forEach(b=>b.classList.toggle('active',b.dataset.id===id));return renderSongPane();}
 if(action.startsWith('music-')&&typeof handleMusicExtraAction==='function'&&await handleMusicExtraAction(action,id,el))return;
 if(action.startsWith('music-'))return musicAction(action,el);
 if(action==='song-toggle')return songToggle(el);
 if(action==='song-try')return songTry(el);
 if(action==='chat-song-online')return sendOnlineSong(Number(el.dataset.idx||0));
 if(action==='chat-song-send')return sendSong(id);
 if(action==='chat-song-golist'){closeModal();return navigate('together','music');}
 /* 实时通话需要 WebRTC + 信令，属于独立一轮的量，这里明说而不是假装点了没反应 */
 if(action==='chat-call')return toast('实时通话还没接（要 WebRTC + 信令服务），先用语音说两句');
 if(action==='chat-bg'){fnCloseNow();return chatBgForm();}
 if(action==='chat-to-draft')return composer('post',null,{...r.body,mediaObjects:r.media});
 if(action==='retry-chat'){const p=pendingChats().find(p=>p.client_id===id);if(p){await sendChat(p.body,p.client_id);await refresh();}return;}
 if(action==='recall-chat')return confirmAction('撤回这条悄悄话？','撤回后双方都不会再看到这条消息。',async()=>{await post('/records/'+id+'/recall');await refresh();return toast('已撤回');});
 /* 引用：只记 id + 摘要，落在 body.reply_to 里；取消或发送后清空 */
 if(action==='chat-reply'){const rec=recordsOf('chat').find(x=>x.id===id);if(!rec)return;
  /* 纯附件/表情包的消息 content 是空的，摘要要自己编一句，否则引用条上只有一个 ✕ */
  const quote=((rec.body.content||'').trim()||(rec.body.sticker?'[表情包]':((rec.body.media||[]).length?'[图片或附件]':'一条消息')));
  state.chatReply={id:rec.id,text:quote.slice(0,60)};renderPage();setTimeout(()=>{$('#chat-text')?.focus();scrollChat();},30);return;}
 if(action==='chat-reply-cancel'){state.chatReply=null;return renderPage();}
 /* 置顶走独立端点：整体 PUT 会经过 clean_body 白名单，把 recalled 这类字段洗掉（等于偷偷取消撤回） */
 if(action==='chat-pin'){try{const r=await post('/records/'+id+'/pin');await refresh();toast(r.pinned?'已置顶这条消息':'已取消置顶');}catch(err){toast(err.message);}return;}
 if(action==='chat-jump'){const node=$('#msg-'+id);if(!node)return toast('这条消息不在最近加载的范围里');node.scrollIntoView({block:'center'});node.classList.add('flash');setTimeout(()=>node.classList.remove('flash'),1400);return;}
 if(action==='chat-search'){fnCloseNow();return openSearchPanel('chat');}
 if(action==='chat-search-clear'){state.chatSearch='';renderPage();setTimeout(scrollChat,20);return;}
 if(action==='sticker-panel')return stickerPanel();
 if(action==='sticker-tab'){state.stickerTab=id;return renderStickerTabs();}
 if(action==='sticker-emoji')return insertStickerText(id);
 if(action==='sticker-del'){setStickers(myStickers().filter(s=>s.mid!==id));return renderStickerTabs();}
 if(action==='sticker-send'){const dock=$('#sticker-dock');if(dock)dock.hidden=true;await sendChat({content:'',media:[id]});await refresh();scrollChat();return;}
 if(action==='sticker-pack-send'){const dock=$('#sticker-dock');if(dock)dock.hidden=true;await sendChat({content:'',sticker:id});await refresh();scrollChat();return;}
 if(action==='chat-back'){const ret=state.chatReturn||{page:'home',tab:'',param:''};return goBack(ret.page,ret.tab||'',ret.param||'');}
 if(action==='test-channel'){await post('/channels/'+id+'/test');toast('测试已加入发送队列，请稍后刷新日志');return;}
 if(action==='delete-channel')return confirmAction('移除这个通知渠道？','该渠道的配置和发送日志会一并移除。',()=>del('/channels/'+id));
 if(action==='retry-delivery'){await post('/deliveries/'+id+'/retry');return refresh();}
 if(action==='enable-webpush')return enableBrowserPush();
 if(action==='disable-webpush')return disableBrowserPush();
 if(action==='test-webpush'){await post('/webpush/test');toast('测试提醒已加入发送队列，请稍等片刻');return;}
 if(action.startsWith('native-push-')){
  if(!isNativeApp())return toast('此项仅适用于安卓 App');
  const PB=nativePushBridge();
  if(!PB)return toast('安卓原生提醒组件未就绪，请重新打开 App');
  try{
   if(action==='native-push-battery'){await PB.openBatterySettings();return;}
   if(action==='native-push-notif-settings'){await PB.openNotificationSettings();return;}
   if(action==='native-push-test'){await initNotify();await PB.testNotification();return toast('测试提醒已发出，请查看系统通知栏');}
   if(action==='native-push-network-test'){await post('/native-push/test');return toast('测试提醒已加入后台队列，请将 App 切到后台验证系统通知');}
   if(action==='native-push-browser'){await PB.openWebPushBrowser({url:location.origin+'/#channels'});return;}
   if(action==='native-push-restart'){
    if(state.me?.ntfy_topic)await PB.setTopic({topic:state.me.ntfy_topic,server:state.me.ntfy_server});
    await PB.restart();state.nativePush=await PB.status();renderPage();return toast('后台提醒已重连');
   }
   if(action==='native-push-refresh'){await syncNativePush();state.nativePush=await PB.status();renderPage();return;}
  }catch(e){return toast(e.message||'操作失败，请稍后重试');}
 }
 if(action==='clear-partials'){
  confirmAction('清理未完成的上传？','会移除服务器上过期的分片临时文件，不影响已保存的媒体。',async()=>{
   await post('/storage/clear-partials',{});
   state.storage=await api('/storage');
   renderPage();toast('已清理未完成的上传');
  });return;
 }
 if(action==='notice-read-one'){
  await post('/notices/'+encodeURIComponent(id)+'/read',{});
  await refresh();return;
 }
 if(action==='otd-today'){state.otdDate=today().slice(5);await loadSpecial();return renderPage();}
 if(action==='ledger-scope'){state.ledgerScope=id==='mine'?'mine':'shared';return renderPage();}
 if(action==='ledger-auto-parse'){
  openModal('自动记账文本解析',`<div class="platform-note">${icon('info')}<span>Android 无障碍截屏自动识别为原生 App 能力；网页端可粘贴支付短信或账单文本，由服务端自动解析预填。</span></div>
   <form id="ledger-parse-form" class="modal-form">
    <label>支付文本<textarea name="text" rows="4" placeholder="例如：您在星巴克消费 38.50 元…" required></textarea></label>
    <div id="ledger-parse-preview"></div>
    <div class="form-actions"><button type="submit" class="button primary">解析并入账</button></div>
   </form>`);
  const f=$('#ledger-parse-form');
  if(f)f.onsubmit=async e=>{
   e.preventDefault();
   const text=String(new FormData(f).get('text')||'').trim();
   try{
    const parsed=await post('/ledger/parse',{text});
    const amt=Number(parsed.amount||0);
    if(!(amt>0))throw new Error('未能从文本中识别出金额，请手动记账');
    const res=await post('/ledger/auto',{amount:amt,category:parsed.category||'其他',date:parsed.date||today(),content:parsed.content||text.slice(0,120),merchant:parsed.merchant||'',item_name:parsed.item_name||'',order_no:parsed.order_no||'',source_app:parsed.source_app||'web',scope:state.ledgerScope||'shared',client_id:uuid()});
    closeModal();await refresh();
    toast(res.duplicate?'检测到重复账单，已合并/跳过':'已自动识别并记入账本 ¥'+amt.toFixed(2));
   }catch(err){toast(err.message);}
  };return;
 }
 if(action==='draft-publish'&&r){
  const body={...r.body,date:r.body.date||today()};
  await put('/records/'+r.id,{kind:'post',body,base_body:r.body});
  await refresh();toast('草稿已发布到时光');return navigate('timeline');
 }
 if(action==='backup'){el.disabled=true;try{await post('/backups');await refresh();toast('完整备份已生成');}finally{el.disabled=false;}return;}
 if(action==='refresh')return refresh();
 if(action==='expand-yearbook'||action==='collapse-yearbook'){
  const box=$('#yearbook');if(!box)return;
  if(!state.yearbookData){try{state.yearbookData=await api('/yearbook');}catch(e){return toast(e.message);}}
  const data=state.yearbookData,open=action==='expand-yearbook';
  box.innerHTML=`<h2>📖 ${data.is_current?'今年':' '+data.year+' 年'}的我们</h2>${open?yearbookBody(data)+`<div class="yearbook-toggle-row">${button('收起年报','collapse-yearbook','secondary small','arrow')}</div>`:`<div class="yearbook-summary"><p>${data.total} 条记录 · ${data.photos} 张照片 · ${data.moods} 次心情</p><span class="yearbook-toggle-row">${button('展开小年报','expand-yearbook','soft small','arrow')}</span></div>`}`;
  return;
 }
 if(action==='clear-filters'){state.filters={};state.timelineCursor=null;await loadTimeline(true);return renderPage();}
 if(action==='otd-detail'){const detail=await api('/records/'+id);if(detail.kind==='chat')return navigate('messages');openModal('这一刻的故事',recordCard(detail),{wide:true});return;}
 if(action==='cal-day'){
  state.calSelected=state.calSelected===id?'':id;
  $$('.cal-day',$('#page')).forEach(b=>b.classList.toggle('selected',b.dataset.id===state.calSelected));
  const detail=$('#cal-detail');if(detail)detail.innerHTML=calDetailHTML();
  return;}
 if(action==='cal-today'){state.calMonth=today().slice(0,7);state.calSelected='';return loadCalendar(true);}
 if(action==='cal-prev'||action==='cal-next'){if(!state.calMonth){const d=new Date();state.calMonth=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');}const [y,m]=state.calMonth.split('-').map(Number);const d=new Date(y,m-1+(action==='cal-next'?1:-1),1);state.calMonth=d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0');state.calSelected='';return loadCalendar(true);}
 if(action==='import-to-draft')return composer('post',null,{content:el.dataset.content,date:el.dataset.day||today()});
 if(action==='import-chat')return importChatModal();
 if(action==='open-import'){state.importId=id;return navigate('importdetail');}
 if(action==='imports-back')return navigate('imports');
 if(action==='delete-import')return confirmAction('删除这份聊天记录？','这是我们两人共用的记录，删除后双方都看不到，无法恢复。',async()=>{await del('/imports/'+id);state.importId='';navigate('imports');return toast('已删除这份聊天记录');});
}

/* 生理期月历左右滑动换月。「共同年历」用的是同一个 .calendar-grid，所以只认 .period-cal；
   滑动结束后浏览器还会补一次 click，用 periodSwipeAt 把那次「顺手选中某天」压掉。 */
const periodSwipe={on:false,x:0,y:0};
let periodSwipeAt=0;
document.addEventListener('touchstart',e=>{
 const g=e.target.closest&&e.target.closest('.period-cal');if(!g)return;
 const t=e.touches[0];periodSwipe.on=true;periodSwipe.x=t.clientX;periodSwipe.y=t.clientY;
},{passive:true});
document.addEventListener('touchend',e=>{
 if(!periodSwipe.on)return;
 periodSwipe.on=false;
 const t=e.changedTouches&&e.changedTouches[0];if(!t)return;
 const dx=t.clientX-periodSwipe.x,dy=t.clientY-periodSwipe.y;
 // 横向位移够大、且明显比纵向大，才算翻月；否则是页面上下滚动
 if(Math.abs(dx)<44||Math.abs(dx)<Math.abs(dy)*1.5)return;
 periodSwipeAt=Date.now();
 state.periodDay=shiftMonth(state.periodDay||today(),dx<0?1:-1);
 renderPage();
},{passive:true});
document.addEventListener('click',async e=>{$$('.more-menu[open]').forEach(d=>{if(!d.contains(e.target))d.removeAttribute('open');});const nav=e.target.closest('[data-nav]'),el=e.target.closest('[data-action]');try{if(nav||el)e.target.closest('.account-menu')?.removeAttribute('open');if(nav){const pr=parseHashRoute('#'+nav.dataset.nav);return await navigate(pr.page,pr.tab,pr.param);}if(el)await act(el.dataset.action,el.dataset.id||'',el);}catch(err){toast(err.message);}});
document.addEventListener('submit',async e=>{if(e.target.id!=='chat-form')return;e.preventDefault();const input=$('#chat-text'),content=input.value.trim();if(!content)return;const btn=$('button[type=submit]',e.target);btn.disabled=true;try{const body={content,date:today(),media:[]};if(state.chatReply)body.reply_to=state.chatReply;await sendChat(body);state.chatReply=null;input.value='';localStorage.removeItem('chat-text:'+state.me.user.id);
 await refresh();syncCompose();
 }catch(err){toast(err.message);}finally{btn.disabled=false;}});
let lastTypingPing=0,typingHideTimer=null;
window.onTypingEvent=(isTyping)=>{
 const sub=$('#chat-peer-sub');
 if(!sub||state.page!=='messages')return;
 clearTimeout(typingHideTimer);
 if(isTyping){
  sub.textContent='对方正在输入…';
  typingHideTimer=setTimeout(()=>{const s=$('#chat-peer-sub');if(s)s.textContent='我们的悄悄话 · 仅彼此可见';},4500);
 }else{sub.textContent='我们的悄悄话 · 仅彼此可见';}
};
document.addEventListener('input',e=>{if(e.target.id==='chat-text'){localStorage.setItem('chat-text:'+state.me.user.id,e.target.value);syncCompose();if(e.target.value.trim()&&Date.now()-lastTypingPing>3000){lastTypingPing=Date.now();post('/typing',{typing:true}).catch(()=>{});}}if(e.target.id==='filter-q'){state.filters={...(state.filters||{}),q:e.target.value};clearTimeout(state.filterTimer);state.filterTimer=setTimeout(async()=>{const pos=$('#filter-q')?.selectionStart;try{await loadTimeline(true);renderPage();$('#filter-q')?.focus();$('#filter-q')?.setSelectionRange(pos,pos);}catch(err){toast(err.message);}},250);}});
document.addEventListener('change',e=>{const map={'filter-author':'author','filter-date':'date','filter-media':'media'};if(map[e.target.id]){state.filters={...(state.filters||{}),[map[e.target.id]]:e.target.value};state.timelineCursor=null;loadTimeline(true).then(renderPage).catch(err=>toast(err.message));}});
document.addEventListener('keydown',e=>{if(e.key==='Escape'&&quickDrawerOpen){closeQuickDrawer();return;}if(e.key==='Escape'){const menu=$('.more-menu[open]');if(menu){menu.removeAttribute('open');$('summary',menu)?.focus();}}if(e.key==='Escape'&&$('.modal'))closePhotoViewer();if((e.key==='ArrowLeft'||e.key==='ArrowRight')&&$('.lightbox-body')){e.preventDefault();lbGo(e.key==='ArrowRight'?1:-1);return;}if(e.key==='Enter'&&!e.shiftKey&&!e.isComposing&&e.target?.id==='chat-text'){e.preventDefault();const form=e.target.form||$('#chat-form'),btn=form&&$('button[type=submit]',form);if(form&&btn&&!btn.disabled)form.requestSubmit();}if(e.key==='Tab'&&$('.modal')){const els=$$('button,input,textarea,select,a[href]',$('.modal')).filter(el=>!el.disabled),first=els[0],last=els.at(-1);if(e.shiftKey&&document.activeElement===first){e.preventDefault();last.focus();}else if(!e.shiftKey&&document.activeElement===last){e.preventDefault();first.focus();}}});
// —— Android APK 系统通知桥（浏览器/PWA 无 Capacitor 时自动跳过，零影响）——
/* 原生环境识别不能只赌 window.Capacitor：APK 是「远程加载模式」（server.url 指向线上站），
   Capacitor 的桥接脚本只注入由它本地服务器提供的页面，远程页面里 window.Capacitor 常常是空的，
   于是以前「检查更新」永远走浏览器分支、拿网页版本去比，装 1.2.9 却说已是最新 1.2.7。
   现在 APK 在 capacitor.config.json 里配了 appendUserAgent，UA 里带 LoveSpaceApp/<版本>，
   这条信息不依赖任何注入，任何页面、任何请求都在，既当原生标记又当版本号来源。 */
const NATIVE_UA=/LoveSpaceApp\/([0-9][0-9.]*)/i;
function nativeUaVersion(){const m=NATIVE_UA.exec(navigator.userAgent||'');return m?m[1].replace(/\.+$/,''):'';}
function isNativeApp(){return Boolean(linkBridge())||Boolean(window.Capacitor&&Capacitor.isNativePlatform&&Capacitor.isNativePlatform())||Boolean(nativeUaVersion())||Boolean(window.LoveNative);}
/* 原生 App 里网页会铺到状态栏下面（Android 15 起强制 edge-to-edge），
   这里给 <html> 打标记，让 CSS 用 --safe-top 给顶栏让出状态栏高度。
   浏览器不加这个类，排版完全不变。脚本是 defer 的，此时 <html> 已存在，
   首屏绘制前就生效，不会出现「先顶上去再跳下来」的闪动。 */
if(isNativeApp())document.documentElement.classList.add('is-native-app');
/* 本机 App 版本：原生桥 > UA 标记，都拿不到才认输（返回 unknown）。 */
async function detectAppVersion(){
 let nv='unknown';
 try{const version=await nativePushBridge()?.version?.();const raw=typeof version?.version==='string'?version.version.trim():'';const m=raw.match(/\d+(?:\.\d+){1,2}/);if(m)nv=m[0];}catch{}
 if(nv==='unknown'&&nativeUaVersion())nv=nativeUaVersion();
 return nv;
}
function nativePushBridge(){return window.Capacitor?.Plugins?.PushBridge||null;}
function browserPushSupported(){return 'serviceWorker' in navigator&&'PushManager' in window&&'Notification' in window;}
function fromBase64Url(value){const padded=value.replace(/-/g,'+').replace(/_/g,'/')+'='.repeat((4-value.length%4)%4);return Uint8Array.from(atob(padded),c=>c.charCodeAt(0));}
async function enableBrowserPush(){
 if(!browserPushSupported())throw new Error('当前浏览器不支持系统通知');
 const ios=/iphone|ipad|ipod/i.test(navigator.userAgent),standalone=navigator.standalone||matchMedia('(display-mode: standalone)').matches;
 if(ios&&!standalone)throw new Error('请先将恋爱空间添加到 iPhone/iPad 主屏幕，再从主屏幕打开并开启通知');
 const permission=await Notification.requestPermission();if(permission!=='granted')throw new Error('通知权限未开启，请在浏览器或系统设置中允许通知');
 const config=await api('/webpush'),registration=await navigator.serviceWorker.ready;
 let subscription=await registration.pushManager.getSubscription();
 if(!subscription)subscription=await registration.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:fromBase64Url(config.public_key)});
 const result=await put('/webpush/subscription',subscription.toJSON());
 state.webpush={...config,devices:result.devices,local:true};renderPage();toast('本设备的系统通知已开启');
}
async function disableBrowserPush({silent=false}={}){
 const registration=await navigator.serviceWorker.ready,subscription=await registration.pushManager.getSubscription();
 if(subscription){await post('/webpush/unsubscribe',{endpoint:subscription.endpoint});await subscription.unsubscribe();}
 if(state.webpush){state.webpush.local=false;state.webpush.devices=Math.max(0,(state.webpush.devices||0)-(subscription?1:0));renderPage();}
 if(!silent)toast('已关闭本设备通知');
}
const _LN=(window.Capacitor&&window.Capacitor.Plugins)?window.Capacitor.Plugins.LocalNotifications:null;let _notifySeq=Date.now()%100000;
const NOTIFY_CHANNEL={id:'love-v2',name:'恋爱空间',description:'新消息与提醒',importance:'HIGH',visibility:'PUBLIC'};
/* 启动即建高优先级渠道并请求通知权限：Android 13+ 需运行时授权；渠道 importance 创建后不可改，故换新 id love-v2 确保横幅+锁屏生效 */
async function initNotify(){if(!_LN)return;try{await _LN.createChannel(NOTIFY_CHANNEL);const p=await _LN.checkPermissions();if(p.display!=='granted')await _LN.requestPermissions();}catch{}}
async function nativeNotify(title,body){if(!_LN)return;try{const perm=await _LN.checkPermissions();if(perm.display!=='granted'){const req=await _LN.requestPermissions();if(req.display!=='granted')return;}await _LN.createChannel(NOTIFY_CHANNEL);_notifySeq+=1;await _LN.schedule({notifications:[{id:_notifySeq,title:String(title||'恋爱空间').slice(0,60),body:String(body||'').slice(0,120),channelId:'love-v2'}]});}catch{}}
/* 首次打开权限引导：仅在 Capacitor APK 中弹一次（localStorage 标记），通知和后台权限由用户主动选择 */
function requestFirstLaunchPermissions(){if(!window.Capacitor||!window.Capacitor.Plugins)return;const done=localStorage.getItem('perm_guide_done');if(done)return;openModal('开启通知提醒',`<div style="text-align:center;padding:10px 0"><div style="font-size:calc(48px * var(--fs-scale));margin-bottom:12px">🔔</div><p>为了不错过对方的消息，请允许以下权限：</p><div class="setting-list" style="text-align:left;margin:16px 0"><button data-action="perm-notify">${icon('bell')} 通知权限<span class="meta">接收消息提醒</span></button><button data-action="perm-battery">${icon('gear')} 后台运行权限<span class="meta">允许 App 在后台保持提醒</span></button></div><div class="form-actions">${button('稍后再说','close-modal')}<button class="button primary" id="perm-done">我知道了</button></div></div>`);
 $('#perm-done').onclick=()=>{localStorage.setItem('perm_guide_done','1');closeModal();};
 /* 权限由用户主动选择；电池设置页在返回后可于提醒设置中查看状态 */
 setTimeout(()=>{const nb=$('[data-action="perm-notify"]');if(nb)nb.onclick=async e=>{e.preventDefault();await initNotify();toast('请确认系统通知权限');};const bb=$('[data-action="perm-battery"]');if(bb)bb.onclick=async e=>{e.preventDefault();try{await nativePushBridge()?.openBatterySettings?.();}catch{toast('请在系统设置中为恋爱空间开启后台运行');}};},100);}
/* 内置 ntfy 备份通道：服务端发消息时同时 POST 到 ntfy.sh，WebView 里 WebSocket 监听。
   作为 SSE 的第二条独立通道——两条同时断的概率远低于一条。用户零配置（topic 服务端自动生成）。 */
/* 把 ntfy topic 交给原生层：APK 后台时 WebView 可能被冻结，由原生长连接接收并弹系统通知 */
let nativePushSync=null,nativePushTopic=null;
/* topic 由服务端下发；服务端停用内置 ntfy 后会变成 null —— 此时调 clearTopic 停掉原生前台服务并清掉常驻通知 */
function syncNativePush(){
 if(state.me&&!state.me.ntfy_topic&&nativePushTopic){try{nativePushBridge()?.clearTopic?.();}catch{}nativePushTopic=null;}
 if(!window.Capacitor||!Capacitor.isNativePlatform||!Capacitor.isNativePlatform()||!state.me)return;
 if(nativePushSync)return nativePushSync;
 const PB=nativePushBridge(),topic=state.me.ntfy_topic;
 if(!PB){state.nativePush={available:false,error:'未找到安卓原生提醒插件'};return null;}
 nativePushSync=(async()=>{
  try{
   if(topic!==nativePushTopic){if(topic)await PB.setTopic({topic,server:state.me.ntfy_server});else await PB.clearTopic();nativePushTopic=topic;}
   state.nativePush=await PB.status();
   if(state.page==='channels')renderPage();
  }catch(e){state.nativePush={available:false,error:e.message||'无法连接原生提醒服务'};}
 })().finally(()=>{nativePushSync=null;});
 return nativePushSync;
}
/* 原生流健康判断：服务在跑且流已连上时，后台消息交给原生系统通知，避免与 WebView 弹窗重复 */
function nativeStreamHealthy(){const np=state.nativePush;return Boolean(np&&np.service_running&&np.stream_connected);}
/* 后台保活 + 自愈看门狗（仅 APK）：
   ① BackgroundMode 让 WebView 的 SSE/ntfy WS 退到后台后继续运行，新消息到达即由 handleServerEvent 弹系统通知；
   ② 每 60s 检查一次连接：SSE/WS 死了立即重建；syncNativePush 会经 PushBridge.setTopic 检测原生服务——
      服务被系统杀死（serviceActive=false）时 setTopic 会自动把它重启拉起，覆盖「通知链容易断、只有重开 App 才恢复」的根因场景。 */
let keepAliveTimer=null;
function startKeepAlive(){
 if(!window.Capacitor||!Capacitor.isNativePlatform||!Capacitor.isNativePlatform||!state.me)return;
 if(keepAliveTimer)return;
 try{
  const bg=Capacitor.Plugins?.BackgroundMode;
  if(bg?.enable){
   const p=bg.enable({title:'恋爱空间',text:'正在守护你们的小空间，保持消息及时送达'});
   if(p&&typeof p.catch==='function')p.catch(()=>{});
  }
 }catch{}
 keepAliveTimer=setInterval(()=>{
  if(!state.me)return;
  if(!state.stream||state.stream.readyState===EventSource.CLOSED)connectEvents();
  if(!ntfyWs||ntfyWs.readyState!==WebSocket.OPEN)connectNtfy();
  syncNativePush();
 },60000);
}
/* 语义化版本比较：a > b 返回 true（如 1.2.0 > 1.1.9） */
function newerVer(a,b){const x=a.split('.').map(Number),y=b.split('.').map(Number);for(let i=0;i<Math.max(x.length,y.length);i++){const d=(x[i]||0)-(y[i]||0);if(d>0)return true;if(d<0)return false;}return false;}
/* 更新弹窗：下载（同源 /apk/download → 服务端 302 到站内 static 副本）、复制地址、忽略此版本、更新说明。 */
function showUpdateModal(latest,cur,s){
 const notes=String(s&&s.apk_notes||'').trim();
 const safeLatest=esc(latest);
 const installed=cur?`当前已装 v${esc(cur)}`:'当前版本未知';
 const body=`<div style="text-align:center;padding:6px 0 2px"><div style="font-size:calc(44px * var(--fs-scale));margin-bottom:8px">⬇️</div><p style="margin:0 0 4px">发现新版本 <strong>v${safeLatest}</strong></p><p class="meta" style="margin:0">${installed}</p></div>`+(notes?`<details style="margin:10px 0"><summary style="cursor:pointer">更新说明</summary><pre style="white-space:pre-wrap;font-family:inherit;font-size:var(--fs-sm);margin:8px 0 0">${esc(notes)}</pre></details>`:'')+`<div class="form-actions" style="flex-direction:column;gap:8px;margin-top:12px"><button class="button primary" id="apk-dl">下载新版本 v${safeLatest}</button><button class="button secondary" id="apk-copy">复制下载地址</button><div style="display:flex;gap:8px"><button class="button soft" data-action="close-modal" style="flex:1">稍后</button><button class="button soft" id="apk-ignore" style="flex:1">忽略此版本</button></div></div>`;
 openModal('发现新版本',body,{cleanup:null});
 setTimeout(()=>{
  const dl=$('#apk-dl');if(dl)dl.onclick=()=>{closeModal();toast('正在唤起下载…');try{location.href=new URL((s&&s.apk_url)||'/apk/download',location.origin).href;}catch{location.href=s&&s.apk_url;}};
  /* 复制的是站内副本直链（apk_mirror）：仓库私有，GitHub 直连要登录才能下，不如给同源地址 */
  const cp=$('#apk-copy');if(cp)cp.onclick=async()=>{const u=(s&&s.apk_mirror)?new URL(s.apk_mirror,location.origin).href:new URL('/apk/download',location.origin).href;try{await navigator.clipboard.writeText(u);toast('已复制下载地址，可粘贴到手机浏览器');}catch{toast('复制失败，请直接点「下载新版本」');}};
  const ig=$('#apk-ignore');if(ig)ig.onclick=()=>{localStorage.setItem('love_ignore_apk',latest);closeModal();toast('已忽略 v'+latest+'；有新版本再提醒');};
 },50);
}
let ntfyWs=null,ntfyRetry=0;
function connectNtfy(){const topic=state.me?.ntfy_topic;
 /* 服务端已停用内置 ntfy（NTFY_ENABLED=0）时不再下发 topic：关掉残留连接，避免空转的 wss */
 if(!topic){clearTimeout(state.ntfyTimer);try{ntfyWs?.close();}catch{}ntfyWs=null;return;}
 /* 关键：握手途中的连接不能重复建也不能关。旧写法无条件 close()，60s 巡检又会在 CONNECTING 状态下
    再建一次，于是控制台反复刷 "WebSocket is closed before the connection is established"。 */
 if(ntfyWs&&(ntfyWs.readyState===WebSocket.CONNECTING||ntfyWs.readyState===WebSocket.OPEN))return;
 clearTimeout(state.ntfyTimer);
 try{if(ntfyWs&&(ntfyWs.readyState===WebSocket.OPEN||ntfyWs.readyState===WebSocket.CLOSING))ntfyWs.close();}catch{}
 ntfyWs=null;try{const endpoint=new URL(state.me.ntfy_server||'https://ntfy.350921.xyz');if(endpoint.protocol!=='https:')return;endpoint.protocol='wss:';endpoint.pathname=endpoint.pathname.replace(/\/+$/,'')+'/'+encodeURIComponent(topic)+'/ws';endpoint.search='';endpoint.hash='';const ws=new WebSocket(endpoint);ntfyWs=ws;ws.onopen=()=>{ntfyRetry=0;};ws.onmessage=()=>scheduleServerEvent('');ws.onerror=()=>{};ws.onclose=()=>{if(ntfyWs!==ws||!state.me)return;ntfyWs=null;clearTimeout(state.ntfyTimer);ntfyRetry=ntfyRetry?Math.min(ntfyRetry*2,60):2;state.ntfyTimer=setTimeout(()=>{if(state.me)connectNtfy();},ntfyRetry*1000);};}catch{}}
/* 服务端事件合并：SSE 每 5s 一条心跳、ntfy 与 SSE 又是两条独立通道，
   点赞+评论+通知常常在同一瞬间到达。不做合并会把一轮变化放大成三四次
   「拉 4 个全量接口 + 整页 innerHTML 替换」，滚动位置和视频贴纸全被冲掉。 */
let lastRev=null,eventTimer=null,pendingRev='',pendingFlags={refresh:false,chat:false,other:false};
/* flags.refresh —— 整站数据变了，要重拉记录/聊天/照片；
   flags.chat / flags.other —— 变化落在哪一类，决定要不要走"只重拉聊天"的快速路径。
   没有 revision 信息的通道（ntfy）不传 flags，按"强制整站刷新"处理。 */
function scheduleServerEvent(rev,flags){
 pendingRev=(typeof rev==='string')?rev:'';  // ntfy 那条通道不带 revision，留空即强制刷新
 if(flags){/* 逐项或：短窗口里排队的多条事件合并成一条。
              other 用或方向是对的——只要有一条说"别的也变了"，就必须整站刷新，
              宁可多拉一次也不能漏掉纪念日/相册的改动。 */
           pendingFlags.refresh=pendingFlags.refresh||!!flags.refresh;
           pendingFlags.chat=pendingFlags.chat||!!flags.chat;
           pendingFlags.other=pendingFlags.other||!!flags.other;}
 else pendingFlags.refresh=pendingFlags.chat=pendingFlags.other=true;
 clearTimeout(eventTimer);
 eventTimer=setTimeout(async()=>{
  const rev=pendingRev;pendingRev='';
  const flags=pendingFlags;pendingFlags={refresh:false,chat:false,other:false};
  if(rev&&rev===lastRev)return;  // 数据没变，这一轮可以直接跳过
  // 无论 handleServerEvent 成功与否都要记下 rev：以前写在 try 里，一旦 refreshData 抛错
  // lastRev 就永远停在旧值，于是每次心跳都被当成"数据变了"，整页 5 秒重绘一次。
  try{await handleServerEvent(flags,rev);}catch{}finally{if(rev)lastRev=rev;}
 },500);
}
/* 只有聊天变了时的快速刷新：只拉聊天窗口 + 通知。
   对方每发一条消息都会触发一轮刷新，而聊天占全部记录的 88%。走整站刷新的话，
   每句话都要搬 1000 条非聊天记录 + 整本相册 + /me；这里压成两个小请求。
   其它类型（纪念日、账本、相册、空间设置）一个字节都不用重拉。 */
async function refreshChatOnly(){
 const [chats,notices]=await Promise.all([api('/records?kind=chat&limit=200'),api('/notices')]);
 state.records=[...state.records.filter(r=>r.kind!=='chat'),...chats];
 state.notices=notices;
 syncNativePush();
}
// 已读回执也会改变 SSE 签名。只有两次签名都完整、记录版本均未变时才走轻量刷新。
function onlyUnreadChanged(previous,revision){
 const a=(previous||'').split(':'),b=(revision||'').split(':');
 return a.length===8&&b.length===8&&a[2]!==b[2]
  &&[0,1,3,4].every(i=>a[i]===b[i]);
}
async function handleServerEvent(flags,revision){
 if(!state.me)return;
 if(refreshing){state.pendingRefresh=true;return;}
 flags=flags||{refresh:true,chat:true,other:true};
 try{
  if(!flags.refresh)return;   // 整站数据没动，不必重拉也不必重绘
  const oldNotice=state.notices[0]?.id||null;
  const focused=document.activeElement,canRender=!$('.modal')&&!$('.more-menu[open]')&&!['INPUT','TEXTAREA','SELECT'].includes(focused?.tagName);
  /* 变化只落在聊天上才走快速路径；只要"其它"也变了（哪怕同时还有聊天），
     一律退回整站刷新——宁可多拉一次，也不能漏掉纪念日/相册的改动。 */
  if(!flags.chat&&flags.other===false&&onlyUnreadChanged(lastRev,revision)){
   const [me,notices]=await Promise.all([api('/me'),api('/notices')]);
   if(!state.me||state.me.user.id!==me.user.id)return;
   state.me=me;
   state.notices=notices;
   if(state.page!=='messages'&&canRender)renderShell();
   return;
  }
  const oldUnread=state.me.chat_unread||0;
  const chatOnly=flags.chat&&flags.other===false;
  if(chatOnly)await refreshChatOnly();else await refresh(false);
  if(state.page==='messages'&&$('#chat-log')){const log=$('#chat-log'),atBottom=log.scrollHeight-log.scrollTop-log.clientHeight<100;paintChat(log);if(atBottom)scrollChat();state.me.chat_unread=0;post('/notices/read?event=chat').catch(()=>{});}
  else {
   if(chatOnly&&state.me.chat_unread>oldUnread){toast('收到一条新悄悄话');}
   if(canRender)renderShell();
  }
  /* 系统弹窗/锁屏通知已停用：手机端通知改由第三方渠道（企业微信等）+ 浏览器 Web Push 送达；在聊天页停留时消息即时标记已读，后端不再推送 */
 }catch{}
}
let sseRetry=0;
function connectEvents(){clearTimeout(state.sseTimer);state.stream?.close();const es=new EventSource('/api/events');state.stream=es;es.onopen=()=>{sseRetry=0;};es.onmessage=e=>{let rev='',flags={refresh:true,chat:true,other:true};try{const d=JSON.parse(e.data||'{}');rev=d.rev||'';flags={refresh:d.refresh===undefined?true:!!d.refresh,chat:d.chat===undefined?true:!!d.chat,other:d.other===undefined?true:!!d.other,peer:!!d.peer,watch:!!d.watch,typing:!!d.typing};if(d.typing&&typeof window.onTypingEvent==='function')window.onTypingEvent(d.typing);if(d.peer&&typeof window.onPeerEvent==='function')window.onPeerEvent(d);if(d.watch&&typeof window.onWatchEvent==='function')window.onWatchEvent(d);}catch{}scheduleServerEvent(rev,flags);};/* 断线兜底：浏览器只自动重连“可恢复”断线（readyState=CONNECTING）；致命断流（401/代理掐断）进 CLOSED 后永不自愈 → 指数退避手动重建，1s 起步、30s 封顶，连上即清零 */
es.onerror=()=>{if(es.readyState!==EventSource.CLOSED)return;state.stream=null;clearTimeout(state.sseTimer);sseRetry=sseRetry?Math.min(sseRetry*2,30):1;state.sseTimer=setTimeout(()=>{if(state.me)connectEvents();},sseRetry*1000);};}
/* 回前台：SSE 可能已被系统挂死（尤其安卓 WebView 后台冻结）→ 死流重建 + 立即补刷一轮，兜住后台错过的消息 */
document.addEventListener('visibilitychange',()=>{if(document.hidden||!state.me)return;syncNativePush();if(!state.stream||state.stream.readyState===EventSource.CLOSED)connectEvents();if(!ntfyWs||ntfyWs.readyState!==WebSocket.OPEN)connectNtfy();handleServerEvent();});
window.addEventListener('focus',()=>{if(document.hidden||!state.me)return;if(!state.stream||state.stream.readyState===EventSource.CLOSED){connectEvents();handleServerEvent();}});
window.addEventListener('online',async()=>{state.online=true;try{await refresh();connectEvents();syncNativePush();}catch{}});
window.addEventListener('offline',()=>{state.online=false;toast('网络断开，未发送内容会保留');});
window.addEventListener('hashchange',()=>{
 const raw=location.hash;
 if(!raw||raw==='#'){
  if(state.page!=='home'||state.tab||state.routeParam){
   history.replaceState(null,'',location.pathname+'#home');
   navigate('home','','',{fromHash:true,restoreScroll:true});
  }
  return;
 }
 const r=parseHashRoute(raw);
 if(r.page!==state.page||r.tab!==state.tab||r.param!==(state.routeParam||'')){
  navigate(r.page,r.tab,r.param,{fromHash:true,restoreScroll:true});
 }
});
boot();
