'use strict';

// Browser permissions are verified on the server. No app credentials live in JS.
const $ = id => document.getElementById(id);
const root = document.documentElement;
const video = $('video');
const text = (id, value) => { $(id).textContent = value ?? '—'; };
function node(tag, className, value) {
  const e = document.createElement(tag);
  if (className) e.className = className;
  if (value != null) e.textContent = value;
  return e;
}
function icon(name) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg','svg');
  const use = document.createElementNS(svg.namespaceURI, 'use');
  svg.setAttribute('aria-hidden', 'true');
  use.setAttribute('href','#'+name);
  svg.append(use);
  return svg;
}
function theme(dark) {
  root.classList.toggle('dark', dark);
  $('theme').replaceChildren(icon(dark ? 'sun' : 'moon'));
  $('theme').title = dark ? 'Light mode' : 'Dark mode';
  $('theme').setAttribute('aria-label',$('theme').title);
}
let dark = matchMedia('(prefers-color-scheme:dark)').matches;
try { dark = ({dark:true, light:false})[localStorage.theme] ?? dark; } catch {}
theme(dark);
$('theme').onclick = () => {
  theme(!root.classList.contains('dark'));
  try { localStorage.theme = root.classList.contains('dark') ? 'dark' : 'light'; } catch {}
};
const time = (date, seconds=false) => date.toLocaleTimeString(undefined,
  {hour:'numeric',minute:'2-digit',second:seconds ? '2-digit' : undefined});
const duration = m => m == null ? '—' : m < 1 ? '< 1m' : m < 60 ? m+'m' : Math.floor(m/60)+'h '+String(m%60).padStart(2,'0')+'m';
const deg = value => value == null ? '—' : Math.round(value)+'°';
const phase = {IDLE:'Ready',PREPARE:'Preparing',RUNNING:'Printing',PAUSE:'Paused',
  FINISH:'Finished',FAILED:'Failed',SLICING:'Slicing'};
function renderJob(p, last) {
  const state = p?.state;
  const idle = !p || state === 'IDLE';
  const complete = state === 'FINISH';
  const problem = state === 'FAILED' || state === 'PAUSE';
  $('phase').replaceChildren(icon('printer'), p ? phase[state] || 'Printer status' : 'Waiting');
  const panel = $('job').parentElement;
  panel.classList.toggle('idle',idle);
  panel.classList.toggle('done',complete);
  panel.classList.toggle('error',problem);
  text('speed',(['','Silent','Standard','Sport','Ludicrous'])[p?.speed] ?? '');
  let title = !p ? 'Waiting for printer' : idle ? 'Ready to print' : p.job || phase[state] || 'Current print';
  $('job').title = title;
  text('job', title);
  $('no-job').hidden = !idle;
  text('no-job', !p ? last ? 'Last report at '+time(new Date(last*1000),true)+'. Waiting for fresh data.' :
    'The server is waiting for an H2C report.' : 'The next print will appear here automatically.');
  $('meter').hidden = $('stats').hidden = idle;
  if (!idle) {
    const pct = complete ? 100 : p.percent;
    text('percent', pct == null ? '—' : pct+'%');
    $('progress').hidden = pct == null;
    $('progress').value = pct ?? 0;
    text('stage',complete ? 'Ready for pickup' : p.stage && p.stage !== phase[state] && p.stage !== 'Idle' ? p.stage : '');
    const paused = state === 'PAUSE';
    text('left',complete ? 'Done' : duration(p.minutes));
    text('finish',p.minutes == null || paused ? '—' : time(new Date((last+p.minutes*60)*1000)));
    text('layer', p.layer == null ? '—' : p.layer + (p.totalLayers ? ' / '+p.totalLayers : ''));
  }
  text('door',p?.doorOpen == null ? '' : p.doorOpen ? 'Door open' : 'Door closed');
  const cells = [['Left nozzle',p?.left],['Right nozzle',p?.right],['Bed',p?.bed],['Chamber',p?.chamber]];
  $('readings').replaceChildren(...cells.map(([label,r]) => {
    const cell = node('div');
    const value = node('dd','',deg(r?.current));
    value.append(node('small','',r?.target > 0 ? 'Set '+deg(r.target) : ''));
    cell.append(node('dt','',label),value);
    return cell;
  }));
}
function reel(t) {
  const el = node('span','reel');
  el.setAttribute('aria-hidden','true');
  const wire = node('span','wire');
  if (!t.empty) {
    if (/^[\da-f]{6}([\da-f]{2})?$/i.test(t.color)) wire.style.setProperty('--color','#'+t.color.slice(0,6));
    if (t.percent != null) {
      const fill = Math.sqrt(Math.max(0,Math.min(100,t.percent))/100);
      wire.style.setProperty('--amount',(22+fill*69)+'%');
      if (t.percent===0) wire.style.setProperty('--color','#aeb1bc');
    }
  }
  el.append(wire);
  return el;
}
function spool(unit,t) {
  const type = t.empty ? 'Empty' : t.material || 'Untagged';
  const amount = t.empty ? '—' : t.percent == null ? 'Unknown' : (t.estimate?'≈':'')+t.percent+'%';
  const button = node(t.empty?'div':'button','spool'+(t.empty?' empty':t.percent==null?' unknown':'')+(t.loaded?' loaded':''));
  button.append(reel(t));
  button.append(node('span','type',type), node('span','amount',amount));
  const id = unit.name+(unit.single?'':' · Slot '+t.slot)+(t.loaded?' · Loaded':'');
  button.setAttribute('aria-label', [id,type,amount].join(' · '));
  if (!t.empty) {
    button.title = id+' · '+(t.detail || type)+' · '+amount;
    button.onclick = () => {
      text('detail-unit',id);
      text('detail-label',t.detail && t.detail!==type ? t.detail : type);
      $('detail-roll').classList.toggle('unknown',t.percent==null);
      $('detail-roll').replaceChildren(reel(t));
      text('detail-balance',t.percent == null ? 'No remaining amount reported' : amount+' left'+
        (t.estimate?' · '+Math.round(t.grams)+' g estimated':''));
      editorUI.spoolActions(unit,t,id);
      $('details').showModal();
    };
  }
  return button;
}
$('dismiss').onclick = () => $('details').close();
let lastRacks;
function racks(units) {
  const key = JSON.stringify([units,editorUI.rackKey]);
  if (key===lastRacks) return;
  lastRacks = key;
  const sorted = [...units].sort((a,b) => Number(a.single)-Number(b.single));
  $('filament').hidden = !sorted.length;
  $('loaded').hidden = !units.some(u => u.trays.some(t => t.loaded));
  const rack = $('racks');
  const oneHT = sorted.filter(u => u.single).length===1;
  rack.className = oneHT && sorted.length===3 ? 'trio' : oneHT && sorted.length===2 ? 'pair-ht' : '';
  const active = document.activeElement;
  const focus = rack.contains(active) ? Array.from(rack.querySelectorAll('button')).indexOf(active) : -1;
  rack.replaceChildren(...sorted.map(unit => {
    const item = node('article','rack panel'+(unit.single?' single':''));
    const heading = node('div','unit-head');
    const climate = node('span','climate');
    if (unit.humidity!=null) climate.append(icon('drop'),unit.humidity+'%');
    if (unit.temperature!=null) {
      const heat = icon('temp');
      heat.classList.add('heat');
      climate.append(heat,deg(unit.temperature));
    }
    climate.setAttribute('aria-label',[unit.humidity!=null?'Humidity '+unit.humidity+'%':'',
      unit.temperature!=null?deg(unit.temperature)+'C':''].join(' '));
    heading.append(node('h3','',unit.name),climate);
    const bays = node('div','bays');
    const count = unit.single?1:4;
    for (let slot=1;slot<=count;slot++) bays.append(spool(unit,unit.trays.find(t=>t.slot===slot)||{slot,empty:true}));
    item.append(heading,bays);
    if (unit.drying) {
      const line = node('div','dry');
      const label = node('span');
      label.append(icon('heat'),'Drying'+(unit.drying.temperature?' at '+deg(unit.drying.temperature):''));
      line.append(label,node('span','',duration(unit.drying.minutesLeft)+' left'));
      editorUI.dry(unit,line);
      item.append(line);
    } else {
      const line=node('div','dry');
      editorUI.dry(unit,line);
      if(line.childElementCount) item.append(line);
    }
    return item;
  }));
  if (focus>=0) rack.querySelectorAll('button')[focus]?.focus({preventScroll:true});
}

// All clients request the same local named stream. Do not retain a hidden player.
let player, library, objectURL, standbyTimer, stillTimer, watchdog;
let generation = 0, mode = 'off', paired = false, hasCamera = false;
function canPlay() { return paired && hasCamera && (!document.hidden || document.fullscreenElement); }
function videoLabel(value, live=false) {
  text('live',value);
  $('live').classList.toggle('on',live);
}
function stopPlayer() {
  generation++;
  mode = 'off';
  clearTimeout(standbyTimer);
  clearTimeout(stillTimer);
  clearInterval(watchdog);
  player?.destroy();
  player = null;
  video.onplaying = video.onerror = video.onended = null;
  video.pause();
  video.removeAttribute('src');
  video.load();
  video.classList.remove('playing');
  if (objectURL) URL.revokeObjectURL(objectURL);
  objectURL = null;
  $('still').removeAttribute('src');
  $('still').hidden = $('still-note').hidden = true;
}
function message(note, retry=false) {
  $('no-feed').hidden = false;
  text('camera-note',note);
  $('retry').hidden = !retry;
}
function loadLibrary() {
  if (!library) library = new Promise((resolve,reject) => {
    const script = document.createElement('script');
    script.src = '/hls.light.min.js';
    script.onload = resolve;
    script.onerror = () => {library = null; reject(new Error('Player missing'));};
    document.head.append(script);
  });
  return library;
}
async function picture(epoch) {
  if (epoch!==generation || !canPlay()) return;
  try {
    const res = await fetch('/watch/camera/frame.jpeg',{cache:'no-store',signal:AbortSignal.timeout(8500)});
    if (epoch!==generation) return;
    if (res.status === 401) return locked('This browser is no longer paired. Use a new code.');
    if (!res.ok) throw new Error();
    const frame = URL.createObjectURL(await res.blob());
    const test = new Image();
    test.src = frame;
    try { await test.decode(); } catch { URL.revokeObjectURL(frame); throw new Error(); }
    if (epoch!==generation) { URL.revokeObjectURL(frame); return; }
    if (objectURL) URL.revokeObjectURL(objectURL);
    objectURL = frame;
    $('still').src = frame;
    $('still').hidden = $('still-note').hidden = false;
    $('no-feed').hidden = true;
    text('still-time','Snapshot · '+time(new Date(),true));
    videoLabel('Snapshot');
  } catch {
    if (epoch!==generation) return;
    videoLabel('Offline');
    if (!objectURL) message('Camera unavailable. Retrying automatically.',true);
    else text('still-time',$('still-time').textContent.replace('Snapshot','Last frame'));
  }
  if (epoch===generation && canPlay()) stillTimer = setTimeout(()=>picture(epoch),8000);
}
function fallback(epoch) {
  if (epoch!==generation || !canPlay()) return;
  stopPlayer();
  mode = 'still';
  videoLabel('Reconnecting');
  message('Video interrupted. Getting a still image…',true);
  picture(generation);
  standbyTimer = setTimeout(startPlayer,60000);
}
async function startPlayer() {
  stopPlayer();
  if (!canPlay()) return;
  mode='stream';
  const epoch = generation;
  videoLabel('Connecting');
  message('Connecting to the camera…');
  const src = '/watch/camera/stream.m3u8';
  let last = performance.now(), position = -1;
  watchdog = setInterval(()=>{
    if (!video.paused && !video.seeking && video.readyState>=2 && video.currentTime>position) {
      last = performance.now();
      position = video.currentTime;
      if (video.currentTime>0) videoLabel('Live',true);
    } else if (performance.now()-last>=(position<0?18000:10000)) fallback(epoch);
    else if (position>=0 && performance.now()-last>3500) videoLabel('Reconnecting');
  },1500);
  video.muted = true;
  video.onplaying = () => {
    if (epoch!==generation) return;
    videoLabel('Live',true);
    $('no-feed').hidden = true;
    video.classList.add('playing');
    last = performance.now();
  };
  video.onerror = video.onended = () => fallback(epoch);
  try {
    if (video.canPlayType('application/vnd.apple.mpegurl') && !window.chrome) {
      video.src = src;
      await video.play();
    } else {
      await loadLibrary();
      if (epoch!==generation) return;
      if (!window.Hls?.isSupported()) {
        if (!video.canPlayType('application/vnd.apple.mpegurl')) throw new Error();
        video.src = src;
        await video.play();
        return;
      }
      player = new Hls({enableWorker:false,lowLatencyMode:false,backBufferLength:6,maxBufferLength:10,
        maxMaxBufferLength:16,liveSyncDurationCount:2,liveMaxLatencyDurationCount:5});
      player.on(Hls.Events.ERROR,(_,data) => {
        if (epoch!==generation) return;
        if (data.response?.code===401) return locked('This browser is no longer paired. Use a new code.');
        if (data.fatal) fallback(epoch);
      });
      player.on(Hls.Events.MANIFEST_PARSED,() => video.play().catch(()=>fallback(epoch)));
      player.loadSource(src);
      player.attachMedia(video);
    }
  } catch { fallback(epoch); }
}
$('retry').onclick = $('try-live').onclick = startPlayer;
const feed = $('feed');
function fullLabel() {
  const active = document.fullscreenElement || feed.classList.contains('expanded');
  $('full').title = active ? 'Exit full screen' : 'Full screen';
  $('full').setAttribute('aria-label',$('full').title);
  $('full').replaceChildren(icon(active ? 'close':'expand'));
}
$('full').onclick = async () => {
  if (document.fullscreenElement) return document.exitFullscreen();
  if (!feed.classList.contains('expanded') && feed.requestFullscreen) {
    try { await feed.requestFullscreen(); return; } catch {}
  }
  feed.classList.toggle('expanded');
  fullLabel();
};
document.addEventListener('fullscreenchange', fullLabel);
document.addEventListener('keydown',e=>{
  if (e.key==='Escape') { feed.classList.remove('expanded'); fullLabel(); }
});
feed.ondblclick = e=>{if (!e.target.closest('button')) $('full').click();};

let pollTimer, requestSequence=0;
function supplyCheck(check) {
  const row = $('supply');
  row.hidden = !check;
  row.replaceChildren();
  if (!check) return;
  row.dataset.result = check.status;
  const title = document.createElement('strong');
  title.textContent = {short:'Filament may run out', enough:'Enough filament', unknown:'Check remaining filament'}[check.status] || 'Filament check';
  row.append(title);
  const lines = check.bays.map(b => {
    const used = Math.ceil(b.required);
    if (b.available == null) return b.name+' needs '+used+' g · balance unknown';
    const diff = Math.ceil(b.required-b.available);
    return b.name+' · '+used+' g needed, ≈'+Math.round(b.available)+' g at start'+(diff>0?' ('+diff+' g short)':'');
  });
  for (const line of lines) {
    const item = document.createElement('span');
    item.textContent = line;
    row.append(item);
  }
}

function issue(id,message) {
  text(id,message);
  $(id).hidden = !message;
}
function locked(reason='') {
  ++requestSequence;
  clearTimeout(pollTimer);
  const hadSession = paired;
  paired = false;
  hasCamera = false;
  stopPlayer();
  if (document.fullscreenElement) document.exitFullscreen().catch(()=>{});
  feed.classList.remove('expanded');
  fullLabel();
  editorUI.reset();
  $('signout').close();
  $('details').close();
  $('app').hidden = true;
  $('entry').hidden = false;
  document.title = 'Clawprint';
  $('code').value = '';
  if (hadSession) {
    racks([]);
    renderJob(null,null);
    text('name','H2C');
    text('updated','');
    text('notice','');
    for (const id of ['percent','stage','left','finish','layer','detail-unit','detail-label','detail-balance','detail-roll']) text(id,'');
  }
  supplyCheck(null);
  issue('login-error',reason);
  $('connect').disabled=false;
  $('code').focus({preventScroll:true});
}
function refresh(data) {
  $('entry').hidden = true;
  $('app').hidden = false;
  paired = true;
  text('name',data.name);
  const percent = data.printer?.percent;
  document.title = (percent==null?'':percent+'% · ')+data.name+' · Clawprint';
  text('online', data.online?'Connected':'Offline');
  $('online').classList.toggle('ok',data.online);
  editorUI.update(data);
  issue('notice',!data.fresh&&data.online?'Waiting for a fresh printer report. Controls are unavailable.':
    data.alerts?.length?'':data.printer?.issue || '');
  renderJob(data.printer,data.lastReport);
  racks(data.printer?.units ?? []);
  supplyCheck(data.online ? data.supply : null);
  text('updated',data.lastReport?'Last report '+time(new Date(data.lastReport*1000),true):'Waiting for printer');
  hasCamera = data.camera;
  if (!hasCamera) {
    if (mode!=='off') stopPlayer();
    message('Camera sharing is off on this server.');
    videoLabel('Unavailable');
  } else if (mode==='off') startPlayer();
}
async function poll() {
  clearTimeout(pollTimer);
  const seq = ++requestSequence;
  try {
    const res = await fetch('/watch/status',{cache:'no-store',signal:AbortSignal.timeout(7000)});
    if (seq!==requestSequence) return;
    if (res.status===401) return locked(paired?'This browser is no longer paired. Use a new code.':'');
    if (!res.ok) throw new Error();
    const data = await res.json();
    if (seq!==requestSequence) return;
    refresh(data);
  } catch {
    if (seq!==requestSequence) return;
    if (paired) {
      editorUI.offline();
      text('online','Reconnecting');
      $('online').classList.remove('ok');
      issue('notice','Connection lost. Showing the last report while Clawprint reconnects.');
    } else {
      $('entry').hidden = false;
      issue('login-error','Can’t reach the server. Check your network and try again.');
    }
  }
  if (seq===requestSequence && !document.hidden && paired) pollTimer=setTimeout(poll,3000);
}
const post = (action,body) => fetch('/watch/'+action,{method:'POST',headers:{'Content-Type':'application/json'},
  body:JSON.stringify(body),cache:'no-store',signal:AbortSignal.timeout(8500)});
$('pair').onsubmit = async e => {
  e.preventDefault();
  $('connect').disabled = true;
  issue('login-error','');
  try {
    const res = await post('login',{code:$('code').value.trim(),role:editorUI.role});
    if (res.status===401) return locked('That code is invalid, expired or for another access level.');
    if (!res.ok) throw new Error();
    $('code').value = '';
    await poll();
  } catch {
    issue('login-error','Couldn’t pair. Open the HTTPS address printed by the server and try again.');
  } finally { $('connect').disabled = false; }
};
$('leave').onclick = () => {issue('logout-error','');$('signout').showModal();};
$('stay').onclick = () => $('signout').close();
$('confirm').onclick = async () => {
  $('confirm').disabled = true;
  try {
    const res = await post('logout',{});
    if (!res.ok) throw new Error();
    locked();
  } catch { issue('logout-error','Could not sign out. Reconnect to the server or revoke this viewer there.'); }
  finally { $('confirm').disabled = false; }
};
function suspend() {
  clearTimeout(pollTimer);
  ++requestSequence;
  if (mode!=='off') stopPlayer();
}
document.addEventListener('visibilitychange',()=>{
  if (document.hidden) suspend();
  else if (paired || $('entry').hidden) poll();
});
window.addEventListener('pagehide',suspend);
window.addEventListener('pageshow',e=>{ if (e.persisted) poll(); });
$('entry').hidden = true;
editorUI.bind();
poll();
