'use strict';

/* ── 音乐 / 歌曲分享（自 app.js 拆出）────────────────────────────────
   两条线：
   · 聊天里分享歌（songCardMarkup / songPicker / sendSong / sendOnlineSong）——
     气泡里只存摘要（歌名/歌手/媒体 id 或在线试听地址），不复制音频文件；
   · 音乐页复用同一播放器，切歌、歌词、进度和聊天试听共享播放状态。

   播放器是手画的，没用原生 <audio controls>：原生控件在深色气泡里会带一条
   系统菜单，老 WebView 上还会多画一层边框。

   ⚠️ 和 app.js 共享全局作用域（classic script），不用 module 的原因见 app.js 首部。
   ⚠️ 必须排在 app.js 之前加载：boot() 会调 songReset()/paintSong()。

/* ── 分享一首歌 ────────────────────────────────────────────────────────
   一条聊天消息里只存摘要（歌名 / 歌手 / 媒体 id 或在线试听地址），不复制音频文件。
   播放器是自己画的：原生 <audio controls> 在深色气泡里会带一条系统菜单（右下角三点），
   既和整体风格不搭，老 WebView 上还会多画一层边框。 */
let songAudio=null,songCur=null;   // songCur={node,kind:'bubble'|'preview'}
function songSrcOf(s){
 if(!s)return '';
 if(s.mid)return '/media/'+encodeURIComponent(s.mid)+'?preview=true';
 if(s.src||s.song_id||s.id){
  const qs=new URLSearchParams({u:s.src||'',id:s.song_id||s.id||'',provider:s.provider||''});
  if(s.title)qs.set('title',s.title);
  if(s.artist)qs.set('artist',s.artist);
  return '/api/music/stream?'+qs;
 }
 return '';
}
/* 封面同样走同源转发：Apple 的图床不在 CSP 的 img-src 里，直连会被拦成空白 */
function artSrcOf(u){return u?'/api/music/stream?u='+encodeURIComponent(u):'';}
function fmtDur(sec){const s=Math.max(0,Math.round(sec||0));return Math.floor(s/60)+':'+String(s%60).padStart(2,'0');}
function audioCtl(){
 if(!songAudio){
  songAudio=new Audio();
  songAudio.preload='none';
  ['timeupdate','loadedmetadata','play','pause','durationchange'].forEach(ev=>songAudio.addEventListener(ev,()=>paintSong()));
  songAudio.addEventListener('ended',()=>{if(songCur?.kind==='library')return stepMusic(1,true);paintSong(true);songReset();});
 }
 return songAudio;
}
function paintSong(idle){
 if(!songCur)return;
 if(songCur.kind==='library')return paintMusicProgress();
 const a=audioCtl(),paused=idle||a.paused;
 let node=songCur.node;
 if(songCur.kind==='bubble'&&node&&!node.isConnected){
  /* 聊天日志被整块重绘（对方发来新消息就会重绘）后，旧节点已经不在文档里：
     按 data-src 找回同一首歌的那个卡片，接着显示进度，别让"正在播"变回"未播"。 */
  const again=$$('.chat-song').find(n=>n.dataset.src&&n.dataset.src===songCur.src);
  if(!again){songCur=null;return;}
  songCur.node=again;node=again;
 }
 if(songCur.kind==='bubble'){
  const total=isFinite(a.duration)&&a.duration>0?a.duration:0;
  const bar=node.querySelector('.cs-track i'),cur=node.querySelector('[data-role=cur]'),dur=node.querySelector('[data-role=dur]'),btn=node.querySelector('.cs-play');
  if(bar)bar.style.width=(total?(a.currentTime/total*100):0)+'%';
  if(cur)cur.textContent=fmtDur(a.currentTime);
  if(dur&&total)dur.textContent=fmtDur(total);
  if(btn)btn.innerHTML=icon(paused?'play':'pause');
  node.classList.toggle('playing',!paused);
 }else if(node.innerHTML!==icon(paused?'play':'pause'))node.innerHTML=icon(paused?'play':'pause');
}
function songReset(){
 const cur=songCur;if(!cur)return;
 songCur=null;
 if(cur.kind==='library'){
  Object.assign(libraryPlayer,{lines:[],error:false,loading:false});
  refreshMusicPanel();
  return;
 }
 if(cur.kind==='bubble'){
  const bar=cur.node.querySelector('.cs-track i'),c=cur.node.querySelector('[data-role=cur]'),btn=cur.node.querySelector('.cs-play');
  if(bar)bar.style.width='0%';if(c)c.textContent='0:00';if(btn)btn.innerHTML=icon('play');
  cur.node.classList.remove('playing');
 }else cur.node.innerHTML=icon('play');
}
/* 气泡里播放：同一时刻只有一首在响，换歌自动掐掉上一首 */
async function songToggle(btn){
 const card=btn.closest('.chat-song');if(!card)return;
 const src=card.dataset.src;
 if(!src)return toast('这首歌没有音频文件');
 return playSongNode(card,'bubble',src,'放不出来，可能是网络问题');
}
/* 选择面板里的试听：不发送，只在弹窗里听一段 */
async function songTry(btn){
 const src=btn.dataset.src;if(!src)return;
 return playSongNode(btn,'preview',src,'试听打不开，换一首试试');
}
async function playSongNode(node,kind,src,message){
 const a=audioCtl(),current=songCur;
 if(current&&current.node===node){
  if(!a.paused){a.pause();return;}
  try{await a.play();}catch{if(songCur===current)toast(message);}
  return;
 }
 if(current){a.pause();songReset();}
 const next={node,kind,src};
 songCur=next;
 a.src=src;
 try{await a.play();}catch{
  // 切歌会中断上一次 play()，迟到的失败只属于原播放请求。
  if(songCur===next){toast(message);songReset();}
 }
}
function songCardMarkup(song){
 const src=songSrcOf(song);
 const tip=song.mid?'本地音频':(song.src?'在线试听 · 30 秒':'');
 const cover=song.art?`<img src="${esc(artSrcOf(song.art))}" alt="" loading="lazy" decoding="async">`:'';
 return `<div class="chat-song" data-src="${esc(src)}">
  <div class="cs-main">
   <span class="cs-cover">${cover||icon('music')}</span>
   <span class="cs-body"><b>${esc(song.title)}</b><small>${esc(song.artist||tip||'一首歌')}</small></span>
   ${src?`<button type="button" class="cs-play" data-action="song-toggle" aria-label="播放">${icon('play')}</button>`:''}
  </div>
  ${src?`<div class="cs-foot"><span class="cs-time" data-role="cur">0:00</span><div class="cs-track"><i></i></div><span class="cs-time" data-role="dur">--:--</span></div>`
        :'<small class="cs-warn">这首歌没有音频文件</small>'}
 </div>`;
}
/* ── 选歌弹窗：音乐 + 在线搜歌两个面板 ─────────────────────────── */
let songSearchSeq=0;
function songPicker(){
 state.songTab=state.songTab||'list';
 openModal('发一首歌',`<div class="song-sheet">
  <div class="ss-tabs">
   <button type="button" class="ss-tab${state.songTab==='list'?' active':''}" data-action="song-tab" data-id="list">音乐</button>
   <button type="button" class="ss-tab${state.songTab==='online'?' active':''}" data-action="song-tab" data-id="online">在线搜歌</button>
  </div>
  <div id="song-pane"></div>
 </div>`,{wide:true});
 renderSongPane();
}
function songListRow(r){
 const b=r.body||{},m=songMedia(r),src=musicSource(r);
 return `<div class="song-pick" role="button" tabindex="0" data-action="chat-song-send" data-id="${r.id}">
  <span class="sp-cover">${icon('music')}</span>
  <span class="sp-body"><b>${esc(b.title||'未命名')}</b><small>${esc(b.content||(m?'你们放进来的音频':'没配音频文件'))}</small></span>
  ${src?`<button type="button" class="sp-btn" data-action="song-try" data-src="${esc(src)}" aria-label="试听">${icon('play')}</button>`:'<i class="sp-warn">无音频</i>'}
 </div>`;
}
function onlineSongRow(it,i){
 const sub=[it.artist,it.album].filter(Boolean).join(' · ');
 const qs=new URLSearchParams({u:it.preview||'',id:it.id||'',provider:it.provider||''});
 if(it.title)qs.set('title',it.title);
 if(it.artist)qs.set('artist',it.artist);
 return `<div class="song-pick" role="button" tabindex="0" data-action="chat-song-online" data-idx="${i}">
  <span class="sp-cover">${it.art?`<img src="${esc(artSrcOf(it.art))}" alt="" loading="lazy" decoding="async">`:icon('music')}</span>
  <span class="sp-body"><b>${esc(it.title||'未命名')}</b><small>${esc(sub||'在线试听')}</small></span>
  <button type="button" class="sp-btn" data-action="song-try" data-src="/api/music/stream?${esc(qs.toString())}" aria-label="试听">${icon('play')}</button>
 </div>`;
}
function renderSongPane(){
 clearTimeout(renderSongPane.timer);
 ++songSearchSeq;
 const pane=$('#song-pane');if(!pane)return;
 if(state.songTab==='online'){
  pane.innerHTML=`<div class="ss-search"><span class="ss-lens">${icon('search')}</span><input id="song-q" type="search" placeholder="搜歌名或歌手，例如：晚安" autocomplete="off" enterkeyhint="search" value="${esc(state.songQuery||'')}"></div>
   <div id="song-results" class="song-picks"><p class="meta ss-tip">已对接网易云/开源曲库，选用后会自动下载保存到音乐库。</p></div>`;
  const inp=$('#song-q');if(!inp)return;
  inp.addEventListener('input',()=>{
   state.songQuery=inp.value;
   ++songSearchSeq;
   clearTimeout(renderSongPane.timer);
   if(!inp.value.trim()){runSongSearch();return;}
   renderSongPane.timer=setTimeout(()=>runSongSearch(),480);
  });
  inp.addEventListener('keydown',e=>{if(e.key==='Enter'){e.preventDefault();runSongSearch();}});
  if((state.songQuery||'').trim())runSongSearch();
  setTimeout(()=>{try{inp.focus();}catch{}},60);
  return;
 }
 const songs=recordsOf('music').slice().sort((a,b)=>b.created-a.created);
 if(!songs.length){
  pane.innerHTML='<p class="meta ss-tip">音乐库还空着。换成「在线搜歌」直接搜一首发出去，或者去「音乐」页添加你们自己的音频文件。</p><div class="form-actions"><button type="button" class="button soft" data-action="chat-song-golist">去音乐页添加</button></div>';
  return;
 }
 pane.innerHTML=`<div class="song-picks">${songs.map(songListRow).join('')}</div><p class="small-note ss-note">点一首直接发出去，右边的小按钮只在本机试听。</p>`;
}
async function runSongSearch(){
 clearTimeout(renderSongPane.timer);
 const seq=++songSearchSeq;
 state.songResults=[];
 const q=(state.songQuery||'').trim(),box=$('#song-results');if(!box)return;
 if(!q){box.innerHTML='<p class="meta ss-tip">输入歌名或歌手，开始搜。</p>';return;}
 box.innerHTML='<p class="meta ss-tip">正在搜…</p>';
 try{
  const r=await api('/music/search?q='+encodeURIComponent(q)+'&limit=20');
  if(seq!==songSearchSeq||box!==$('#song-results'))return;
  state.songResults=r.items||[];
  box.innerHTML=state.songResults.length
   ?state.songResults.map(onlineSongRow).join('')
   :`<p class="meta ss-tip">${esc(r.error||'没搜到，换个关键词试试。')}</p>`;
 }catch(e){
  if(seq===songSearchSeq&&box===$('#song-results'))box.innerHTML=`<p class="meta ss-tip">${esc(e.message||'搜索失败，稍后再试')}</p>`;
 }
}
async function sendSong(rid){
 const r=recordsOf('music').find(x=>x.id===rid);
 if(!r)return;
 const m=songMedia(r);
 if(!musicSource(r))return toast('这首歌没有音频文件');
 closeModal();
 try{
  await sendChat({content:'',date:today(),media:[],song:{
   ...r.body?.song,
   title:String(r.body?.title||r.body?.song?.title||'未命名').slice(0,120),
   artist:String(r.body?.song?.artist||r.body?.content||'').slice(0,120),
   mid:m?.id||r.body?.song?.mid||''}});
  await refresh();scrollChat();toast('已分享这首');
 }catch(e){toast(e.message||'分享失败');}
}
async function sendOnlineSong(idx){
 const it=(state.songResults||[])[idx];
 if(!it||(!it.preview&&!it.id))return;
 closeModal();
 try{
  let mid='',dur=it.dur||0;
  try{
   toast('正在下载并加入音乐库…');
   const imp=await post('/music/import',{
    title:String(it.title||'未命名').slice(0,120),
    artist:String(it.artist||'').slice(0,200),
    album:String(it.album||'').slice(0,200),
    provider:String(it.provider||'netease'),
    song_id:String(it.id||''),
    src:it.preview||'',
    art:it.art||'',
    dur:it.dur||0,
    add_to_playlist:true
   });
   if(imp&&imp.mid){mid=imp.mid;dur=imp.dur||dur;}
  }catch{}
  await sendChat({content:'',date:today(),media:[],song:{
   title:String(it.title||'未命名').slice(0,120),
   artist:String(it.artist||'').slice(0,200),
   provider:String(it.provider||'netease'),
   song_id:String(it.id||''),
   mid,src:it.preview||'',art:it.art||'',dur}});
  await refresh();scrollChat();toast(mid?'已分享并自动下载到音乐库':'已分享这首');
 }catch(e){toast(e.message||'分享失败');}
}


function musicSource(record){
 const media=songMedia(record);
 return media?'/media/'+encodeURIComponent(media.id)+'?preview=true':songSrcOf(record.body?.song);
}
function libraryQueue(){
 return recordsOf('music').filter(musicSource).sort((a,b)=>b.created-a.created);
}
const libraryPlayer={mode:0,lyrics:false,lines:[],order:[],loading:false,error:false};
const musicModes=['顺序播放','列表循环','单曲循环','随机播放'];

function musicPanel(){
 const current=songCur?.kind==='library'?songCur:null;
 const record=current?.record;
 const b=record?.body||{};
 const title=b.title||b.song?.title||'未命名';
 const artist=b.song?.artist||b.content||'';
 const art=artSrcOf(b.song?.art);
 if(!current)return !libraryQueue().length?'':'<button class="button" data-action="music-start">播放全部</button>';
 const lines=libraryPlayer.lines.map(({time,text})=>
   time==null?'<p class="music-line-plain">'+esc(text)+'</p>':
   '<button data-action="music-line" data-time="'+time+'">'+esc(text)+'</button>').join('');
 const lyricBody=libraryPlayer.loading?'正在获取歌词…':libraryPlayer.error?
   '<button data-action="music-retry">歌词加载失败，点击重试</button>':lines||'暂无歌词';
 return '<div class="music-meta">'+(art?'<img src="'+esc(art)+'" alt="">':icon('music'))+
   '<div><strong>'+esc(title)+'</strong><small>'+esc(artist)+'</small></div></div>'+
   '<div class="music-controls"><button data-action="music-prev">上一首</button>'+
   '<button class="button" data-action="music-toggle">'+(songAudio.paused?'播放':'暂停')+'</button>'+
   '<button data-action="music-next">下一首</button><button data-action="music-mode">'+musicModes[libraryPlayer.mode]+'</button>'+
   '<button data-action="music-lyrics">'+(libraryPlayer.lyrics?'收起歌词':'歌词')+'</button><button data-action="music-stop">停止</button></div>'+
   '<div class="music-seek"><small data-clock></small><input type="range" aria-label="播放进度" min="0" max="1" step="0.1" value="0" data-music-seek></div>'+
   (libraryPlayer.lyrics?'<div class="music-lyrics">'+lyricBody+'</div>':'');
}
function refreshMusicPanel(){
 const panel=document.querySelector('[data-music-library]');
 if(panel){panel.innerHTML=musicPanel();paintMusicProgress();}
}
function paintMusicProgress(){
 const panel=document.querySelector('[data-music-library]');
 if(!panel||songCur?.kind!=='library')return;
 const a=songAudio,range=panel.querySelector('input');
 if(!range)return;
 const duration=Number.isFinite(a.duration)?a.duration:0;
 range.disabled=duration<=0;
 range.max=duration||1;
 if(!range.matches(':active'))range.value=a.currentTime;
 panel.querySelector('[data-clock]').textContent=fmtDur(a.currentTime)+' / '+fmtDur(duration);
 panel.querySelector('[data-action="music-toggle"]').textContent=a.paused?'播放':'暂停';
 const box=panel.querySelector('.music-lyrics');
 if(!box)return;
 const lines=libraryPlayer.lines;
 if(!lines.length||lines[0].time==null)return;
 let i=lines.length-1;
 while(i>=0&&lines[i].time>a.currentTime)i--;
 if(box.dataset.active===String(i))return;
 box.dataset.active=String(i);
 box.querySelector('.current')?.classList.remove('current');
 const line=box.children[i];
 if(line){
  line.classList.add('current');
  box.scrollTop=line.offsetTop-(box.clientHeight-line.offsetHeight)/2;
 }
}
function parseMusicLyrics(raw,translation){
 const rows=new Map(),plain=[];
 for(const [i,text] of [raw,translation].entries()){
  const offset=Number(text?.match(/\[offset:\s*([+-]?\d+)\]/i)?.[1]||0);
  for(const line of (text||'').replace(/^\uFEFF/,'').split('\n')){
   const stamp=/\[(\d{1,4}):([0-5]\d)(?:[.:](\d{1,3}))?\]/g;
   const words=line.replace(stamp,'').trim();
   if(!words||/^\[[a-z]+:.*\]$/i.test(words))continue;
   const matches=[...line.matchAll(stamp)];
   if(!matches.length&&!i){plain.push({time:null,text:words});continue;}
   for(const match of matches){
    const ms=Math.max(0,Number(match[1])*60000+Number(match[2])*1000+Number((match[3]||'').padEnd(3,'0'))-offset);
    if(i){
     let key=rows.has(ms)?ms:null;
     if(key===null){
      let best=151;
      for(const k of rows.keys()){const d=Math.abs(k-ms);if(d<best){best=d;key=k;}}
     }
     if(key===null)continue;
     rows.get(key).add(words);
    }else{
     const row=rows.get(ms)||new Set();
     row.add(words);rows.set(ms,row);
    }
   }
  }
 }
 if(!rows.size)return plain;
 return [...rows].sort((a,b)=>a[0]-b[0]).map(([ms,row])=>({time:ms/1000,text:[...row].join('\n')}));
}
async function loadMusicLyrics(){
 const current=songCur;
 if(current?.kind!=='library'||libraryPlayer.loading)return;
 const b=current.record.body||{},song=b.song||{};
 if(typeof b.lyrics==='string'&&b.lyrics.trim()){
  libraryPlayer.lines=parseMusicLyrics(b.lyrics,'');
  libraryPlayer.error=false;
  refreshMusicPanel();
  return;
 }
 const id=song.song_id||song.id||song.src?.match(/^https?:\/\/music\.163\.com\/song\/media\/outer\/url\?id=(\d+)/)?.[1]||'';
 const title=(b.title||song.title||'').trim();
 const artist=(song.artist||b.content||'').trim();
 if(!id&&!title)return;
 libraryPlayer.loading=true;libraryPlayer.error=false;
 refreshMusicPanel();
 try{
  const qs=new URLSearchParams({provider:song.provider||'netease'});
  if(id)qs.set('id',id);
  if(title)qs.set('title',title);
  if(artist)qs.set('artist',artist);
  const data=await api('/music/lyrics?'+qs);
  if(songCur===current)libraryPlayer.lines=parseMusicLyrics(data.lrc,data.translation);
 }catch{
  if(songCur===current)libraryPlayer.error=true;
 }finally{
  if(songCur===current){libraryPlayer.loading=false;refreshMusicPanel();}
 }
}
async function playMusicRecord(record){
 if(!record)return;
 const a=audioCtl();
 a.pause();songReset();
 const current={kind:'library',record,src:musicSource(record)};
 songCur=current;
 Object.assign(libraryPlayer,{lines:[],loading:false,error:false});
 a.src=current.src;
 refreshMusicPanel();
 if(libraryPlayer.lyrics)loadMusicLyrics();
 try{await a.play();}catch{
  if(songCur===current){toast('播放失败，请检查音源后重试');refreshMusicPanel();}
 }
}
function stepMusic(delta,ended=false){
 if(songCur?.kind!=='library')return;
 const items=libraryQueue();
 if(!items.length)return songReset();
 const mode=libraryPlayer.mode;
 if(mode===3)items.sort((a,b)=>libraryPlayer.order.indexOf(a.id)-libraryPlayer.order.indexOf(b.id));
 const i=items.findIndex(r=>r.id===songCur.record.id);
 if(i<0)return songReset();
 let next=ended&&mode===2?i:i+delta;
 if(next<0||next>=items.length){
  if(mode===0){
   if(ended)songReset();
   else toast(next<0?'已经是第一首':'已经是最后一首');
   return;
  }
  next=(next+items.length)%items.length;
 }
 return playMusicRecord(items[next]);
}
function musicAction(action,el){
 const a=audioCtl();
 if(action==='music-start')return playMusicRecord(libraryQueue()[0]);
 if(action==='music-play')return playMusicRecord(libraryQueue().find(r=>r.id===el.dataset.id));
 if(songCur?.kind!=='library')return;
 switch(action){
  case 'music-toggle':return a.paused?a.play().catch(()=>toast('播放失败')):a.pause();
  case 'music-prev':return stepMusic(-1);
  case 'music-next':return stepMusic(1);
  case 'music-stop':a.pause();songReset();return;
  case 'music-mode':{
   libraryPlayer.mode=(libraryPlayer.mode+1)%musicModes.length;
   const order=libraryQueue().map(r=>r.id);
   for(let i=order.length-1;i>0;i--){
    const j=Math.floor(Math.random()*(i+1));
    [order[i],order[j]]=[order[j],order[i]];
   }
   libraryPlayer.order=order;
   return refreshMusicPanel();
  }
  case 'music-lyrics':
   libraryPlayer.lyrics=!libraryPlayer.lyrics;
   refreshMusicPanel();
   if(libraryPlayer.lyrics&&!libraryPlayer.lines.length)loadMusicLyrics();
   return;
  case 'music-retry':return loadMusicLyrics();
  case 'music-line':
   if(Number.isFinite(a.duration))a.currentTime=Math.max(0,Math.min(a.duration,Number(el.dataset.time)));
 }
}
document.addEventListener('input',event=>{
 if(event.target.matches('[data-music-seek]')&&songCur?.kind==='library')songAudio.currentTime=Number(event.target.value);
});
function songMedia(r){return (r.media||[]).find(m=>String(m.mime||'').startsWith('audio/'))||null;}
function musicCard(r){
 const b=r.body||{},own=r.author===state.me.user.id,fav=!!b.fav;
 return `<article class="card music-card kind-music"><div class="card-header">${avatar(r.author)}<div><strong>${esc(person(r.author).name)} 放进来的歌</strong><small>${esc(dateLabel(r.created))}</small></div><div class="card-menu"><button type="button" class="icon-btn" data-action="music-fav" data-id="${r.id}" aria-label="${fav?'取消收藏':'收藏'}" title="${fav?'取消收藏':'收藏'}">${fav?'❤️':'🤍'}</button><details class="more-menu"><summary aria-label="更多操作" title="更多操作">⋯</summary><div class="menu-pop"><button data-action="edit-record" data-id="${r.id}">${icon('edit')} 编辑</button><button data-action="music-repair" data-id="${r.id}">${icon('gear')} 修复音频</button>${own?`<button data-action="delete-record" data-id="${r.id}" class="danger">${icon('trash')} 删除</button>`:''}</div></details></div></div><h3 class="card-title">${esc(b.title||'未命名')}</h3>${b.content?`<p class="card-text">${esc(b.content)}</p>`:''}${musicSource(r)?`<button class="button soft" data-action="music-play" data-id="${esc(r.id)}">播放</button>`:'<p class="small-note">这首歌还没有音频文件。</p>'}</article>`;
}
function musicPage(){
 const q=(state.musicQuery||'').trim().toLowerCase(),favOnly=!!state.musicFavOnly;
 const allItems=recordsOf('music').slice().sort((a,b)=>b.created-a.created);
 const items=allItems.filter(r=>{
  if(favOnly&&!r.body?.fav)return false;
  if(q&&!`${r.body?.title||''} ${r.body?.content||''} ${r.body?.song?.artist||''}`.toLowerCase().includes(q))return false;
  return true;
 });
 const player=allItems.some(musicSource)?`<section class="card" data-music-library>${musicPanel()}</section>`:'<div data-music-library></div>';
 queueMicrotask(paintMusicProgress);
 return `${heading('音乐','一起听歌，收藏喜欢的旋律。','new-music','添加一首歌','heart')}
  <div class="inline-actions" style="margin:-6px 0 12px">
   <button type="button" class="chip-btn${favOnly?' active':''}" data-action="music-fav-filter">${favOnly?'❤️ 只看收藏':'🤍 只看收藏'}</button>
   <button type="button" class="chip-btn" data-action="music-settings">在线音乐设置</button>
   <button type="button" class="chip-btn" data-action="music-login">音乐账号登录</button>
   <button type="button" class="chip-btn" data-action="music-drop-scan">扫描投递箱</button>
  </div>
  ${allItems.length?`<div class="filters" style="margin-bottom:12px"><input id="music-q" placeholder="搜索歌单中的歌曲…" value="${esc(state.musicQuery||'')}" aria-label="搜索歌单"></div>`:''}
  ${player}
  ${items.length?items.map(musicCard).join(''):empty(favOnly||q?'没有匹配的歌曲':'音乐库还空着',favOnly||q?'试试清空筛选条件。':'那首一听就想起对方的歌，值得放进来。','new-music','添加第一首')}`;
}
async function openMusicSettings(){
 let cfg={};
 try{cfg=await api('/music/config');}catch(e){return toast(e.message);}
 simpleForm('在线音乐设置',
  `<label>默认音源<select name="provider">${['netease','kugou','qq','kuwo','migu','lx'].map(p=>`<option value="${p}" ${(cfg.provider||'netease')===p?'selected':''}>${p}</option>`).join('')}</select></label>
   <label>自定义接口地址（可选）<input name="api_base" type="url" value="${esc(cfg.api_base||'')}"></label>
   <label>音质偏好<select name="quality">${['standard','higher','exhigh','lossless'].map(q=>`<option value="${q}" ${(cfg.quality||'higher')===q?'selected':''}>${q}</option>`).join('')}</select></label>
   <label>LX 音源脚本地址（可选）<input name="lx_script" value="${esc(cfg.lx_script||'')}"></label>
   <label class="switch-row">分享时自动下载缓存<input type="checkbox" name="auto_download" ${cfg.auto_download!==false?'checked':''}></label>
   <div class="inline-actions"><button type="button" class="button soft small" id="music-test-btn">测试当前配置</button></div>`,
  async(data)=>{
   await put('/music/config',{provider:data.provider,api_base:data.api_base||'',quality:data.quality,lx_script:data.lx_script||'',auto_download:!!data.auto_download});
   toast('在线音乐设置已保存');
  });
 const tb=$('#music-test-btn');
 if(tb)tb.onclick=async()=>{try{const r=await post('/music/test',{});toast(r.ok?'测试成功：'+(r.sample_title||r.provider):('测试失败：'+(r.error||'')));}catch(e){toast(e.message);}};
}
async function openMusicLogin(){
 let st={};
 try{st=await api('/music/login/status');}catch{}
 const ne=st.netease||{};
 openModal('音乐账号登录',`<section class="card" style="box-shadow:none;margin:0;padding:8px 0">
  <p class="meta">网易云音乐：<strong>${ne.logged_in?`已登录（${esc(ne.nickname||'')} ${esc(ne.vip_label||'')}）`:'未登录'}</strong></p>
  <div class="inline-actions" style="margin-top:10px">
   <button type="button" class="button primary small" id="music-qr-btn">获取网易云扫码登录</button>
  </div>
  <div id="music-qr-box" style="margin-top:12px;text-align:center"></div>
 </section>`);
 const qb=$('#music-qr-btn');
 if(qb)qb.onclick=async()=>{
  const box=$('#music-qr-box');if(!box)return;
  try{
   const r=await post('/music/login',{platform:'netease',action:'qr'});
   box.innerHTML=r.image?`<img src="${esc(r.image)}" alt="登录二维码" style="width:180px;height:180px;border-radius:12px"><p class="meta">请使用网易云音乐 App 扫码确认</p>`:'<p class="meta">未获取到二维码</p>';
   if(r.ticket){
    const timer=setInterval(async()=>{
     if(!$('#music-qr-box')){clearInterval(timer);return;}
     try{
      const p=await post('/music/login',{platform:'netease',action:'poll',ticket:r.ticket});
      if(p.status==='success'||p.status==='ok'){clearInterval(timer);toast('网易云登录成功：'+(p.nickname||''));closeModal();}
     }catch{}
    },2500);
   }
  }catch(e){box.innerHTML=`<p class="meta">${esc(e.message)}</p>`;}
 };
}
async function handleMusicExtraAction(action,id,el){
 if(action==='music-fav-filter'){state.musicFavOnly=!state.musicFavOnly;renderPage();return true;}
 if(action==='music-settings'){await openMusicSettings();return true;}
 if(action==='music-login'){await openMusicLogin();return true;}
 if(action==='music-drop-scan'){
  try{const res=await post('/music-drop/scan',{});toast(`投递箱扫描完成：新增 ${res.added||res.imported||0} 首`);await refresh();}catch(e){toast(e.message);}
  return true;
 }
 if(action==='music-fav'){
  const r=recordsOf('music').find(x=>x.id===id);if(!r)return true;
  await put('/records/'+r.id,{kind:'music',body:{...r.body,fav:!r.body?.fav},base_body:r.body});
  await refresh();return true;
 }
 if(action==='music-repair'){
  const r=recordsOf('music').find(x=>x.id===id);if(!r)return true;
  toast('正在搜索可替换音源…');
  try{
   const q=await api('/music/search?q='+encodeURIComponent(r.body?.title||''));
   const items=q.items||q.results||[];
   if(!items.length)return toast('没有找到可替换的音源');
   openModal('修复音频：'+esc(r.body?.title||''),items.slice(0,8).map((it,i)=>`<div class="peer-usage-row"><div><strong>${esc(it.title||it.name||'')}</strong><small class="meta">${esc(it.artist||'')}</small></div><button type="button" class="button soft small" data-action="music-replace-pick" data-id="${esc(id)}" data-idx="${i}">替换</button></div>`).join(''));
   state._musicRepairList=items;
  }catch(e){toast(e.message);}
  return true;
 }
 if(action==='music-replace-pick'){
  const it=(state._musicRepairList||[])[Number(el?.dataset?.idx||0)];if(!it)return true;
  try{
   const aud=await post('/music/audition',{title:it.title||it.name||'',artist:it.artist||'',provider:it.provider||'netease',song_id:String(it.id||it.song_id||''),src:it.src||'',art:it.art||'',dur:it.dur||0});
   const mid=aud.mid||aud.id||aud.media_id;
   if(!mid)throw new Error('试听下载未返回媒体 ID');
   await post('/music/library/'+encodeURIComponent(id)+'/replace',{mid,updated:Date.now(),provider:it.provider||'netease',song_id:String(it.id||it.song_id||'')});
   closeModal();await refresh();toast('音频已修复替换');
  }catch(e){toast(e.message);}
  return true;
 }
 return false;
}
if(typeof window!=='undefined')window.handleMusicExtraAction=handleMusicExtraAction;
if(typeof document!=='undefined'&&document.addEventListener)document.addEventListener('input',e=>{if(e.target?.id==='music-q'){state.musicQuery=e.target.value;renderPage();const inp=$('#music-q');if(inp){inp.focus();inp.setSelectionRange(inp.value.length,inp.value.length);}}});
function musicForm(record=null){
 const b=record?.body||{};
 openModal(record?'编辑这首歌':'添加一首歌',`<form class="modal-form" id="music-form"><label>歌名<input name="title" required maxlength="120" value="${esc(b.title||'')}" placeholder="例如：晚安"></label><label>歌手，或者想说的话<input name="content" maxlength="200" value="${esc(b.content||'')}" placeholder="例如：陈奕迅 · 那年冬天一直循环"></label><label>音频文件${record?'（不换就留空）':''}<input name="file" type="file" accept="audio/*" ${record?'':'required'}></label><p class="small-note">建议 mp3，单曲控制在 10 MB 以内，手机流量也不会太心疼。</p>${formError()}${modalActions()}</form>`);
 $('#music-form').onsubmit=async e=>{
  e.preventDefault();const form=e.currentTarget,submit=$('button[type=submit]',form);submit.disabled=true;
  try{
   const data=Object.fromEntries(new FormData(form)),file=$('[name=file]',form).files[0];
   let media=record?(record.media||[]).map(m=>m.id):[];
   if(file&&file.size>20*1024*1024)throw new Error('音频超过 20 MB，换个小一点的吧');
   if(file)media=[(await uploadFile(file)).id];
   const prev=record?.body||{};
   const body={...prev,title:data.title,content:data.content||'',media};
   if(body.song&&typeof body.song==='object'){
    body.song={...body.song,title:data.title,artist:body.song.artist||data.content||'',...(file&&media[0]?{mid:media[0]}:{})};
   }
   if(record)await put('/records/'+record.id,{kind:'music',body});
   else await post('/records',{kind:'music',body,client_id:uuid()});
   closeModal();await refresh();toast('已经放进歌单了');
  }catch(err){$('.form-error',form).textContent=err.message;}
  finally{submit.disabled=false;}
 };
}
