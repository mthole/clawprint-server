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
    'Waiting for a printer report.' : 'The next print will appear here automatically.');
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
  const dual = p?.left && p?.right;
  const cells = [[dual?'Left nozzle':'Nozzle',p?.left],[dual?'Right nozzle':'Nozzle',p?.right],
    ['Bed',p?.bed],['Chamber',p?.chamber]].filter(([,r])=>r!=null);
  $('readings').closest('.temps').hidden=!cells.length && p?.doorOpen==null;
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
    else if (unit.humidityLevel!=null) climate.append(icon('drop'),unit.humidityLevel+'/5');
    if (unit.temperature!=null) {
      const heat = icon('temp');
      heat.classList.add('heat');
      climate.append(heat,deg(unit.temperature));
    }
    climate.setAttribute('aria-label',[unit.humidity!=null?'Humidity '+unit.humidity+'%':
      unit.humidityLevel!=null?'Humidity level '+unit.humidityLevel+' of 5':'',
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
let generation = 0, mode = 'off', paired = false, hasCamera = false, framesOnly = false;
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
    const res = await fetch(watchRoot+'/camera/frame.jpeg',{cache:'no-store',signal:AbortSignal.timeout(8500)});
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
    $('still').hidden = false;
    $('still-note').hidden = framesOnly;
    $('no-feed').hidden = true;
    const at = time(new Date(),true);
    text('still-time','Last frame · '+at);
    videoLabel(framesOnly ? 'Snapshot · '+at : 'Snapshot');
  } catch {
    if (epoch!==generation) return;
    videoLabel('Offline');
    if (!objectURL) message('Camera unavailable. Retrying automatically.',true);
    else $('still-note').hidden = false;
  }
  if (epoch===generation && canPlay()) stillTimer = setTimeout(()=>picture(epoch),framesOnly ? 1500 : 8000);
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
  $('try-live').hidden = framesOnly;
  text('retry', framesOnly ? 'Retry camera' : 'Retry video');
  if (framesOnly) {
    mode='still';
    videoLabel('Connecting');
    message('Waiting for camera…');
    picture(generation);
    return;
  }
  mode='stream';
  const epoch = generation;
  videoLabel('Connecting');
  message('Connecting to the camera…');
  const src = watchRoot+'/camera/stream.m3u8';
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
  $('reconnecting').hidden=true;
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
  $('printer-grid').replaceChildren();
  printerSetup.reset();
  directoryKey=lastList=selectedSummary=null;
  selectedID=route.get('printer');
  watchRoot='/watch';
  $('entry').hidden = false;
  document.title = 'Clawprint';
  $('code').value = '';
  if (hadSession) {
    racks([]);
    renderJob(null,null);
    text('name','Printer');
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
  if (framesOnly !== Boolean(data.framesOnly)) {
    stopPlayer();
    framesOnly = Boolean(data.framesOnly);
  }
  hasCamera = data.camera && data.online;
  if (!hasCamera) {
    if (mode!=='off') stopPlayer();
    message(data.camera?'The camera will reconnect when the printer is online.':'Camera sharing is off on this server.');
    videoLabel('Unavailable');
  } else if (mode==='off') startPlayer();
}
// The URL owns this tab's selection. The only shared preference is a favorite.
// Never repoint an open detail screen when the authorized list changes.
const route = new URLSearchParams(location.search);
let selectedID = route.get('printer');
let watchRoot = '/watch', selectedSummary, directoryKey, lastList;
const idPattern = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/;
// This guide cannot provision a printer. The Linux owner confirms the device
// and enters the LAN code locally. Keep only public IDs while away in Terminal.
const printerSetup = (() => {
  const dialog=$('printer-setup');
  const actions=[$('add-printer'),$('add-mobile'),$('add-first'),$('add-access')];
  let latest, pending;
  function close() {
    pending=null;
    dialog.close();
    text('setup-command','');
    text('setup-message','');
    $('setup-links').replaceChildren();
  }
  function reset() {
    latest=null;
    close();
    for (const button of actions) button.hidden=true;
  }
  function update({setupClient,instance,printers},detail) {
    // Never accept arbitrary shell text, arguments or a pairing token from a server.
    if (typeof setupClient!=='string' || !/^(?:web|editor)-[a-f0-9]{12}$/.test(setupClient)
        || typeof instance!=='string' || !instance) return reset();
    if (pending && (pending.client!==setupClient || pending.instance!==instance)) close();
    latest={client:setupClient,instance,ids:new Set(printers.map(p=>p.id))};
    const count=printers.length;
    const single=count===1 && detail;
    $('add-first').hidden=count!==0;
    $('add-printer').hidden=count===0 || count>=4 || (count>1 && detail);
    $('add-printer').classList.toggle('single-printer',single);
    $('add-mobile').hidden=$('add-access').hidden=!single;
    if (!pending) return;
    const added=printers.filter(p=>!pending.ids.has(p.id));
    if (pending.waiting) {
      pending.waiting=false;
      text('setup-message','No new printers yet. This page will keep checking.');
    }
    const key=JSON.stringify(added.map(p=>[p.id,p.label]));
    if (key!==pending.key) {
      pending.key=key;
      text('setup-title',added.length ? (added.length===1?'Printer added':'Printers added') : 'Add printer');
      $('setup-instructions').hidden=!!added.length;
      $('setup-success').hidden=!added.length;
      $('setup-links').replaceChildren(...added.map(p=>{
        const link=node('a','',`View ${p.label}`);
        link.href='/?printer='+p.id;
        return link;
      }));
      text('setup-message','');
      if (dialog.open && added.length) $('setup-links').firstElementChild.focus();
    }
  }
  function resume() {
    if (pending && !dialog.open) dialog.showModal();
  }
  for (const button of actions) button.onclick=()=>{
    if (!latest) return;
    $('access-dialog').close();
    pending={...latest,key:'[]'};
    $('setup-command').replaceChildren('./clawprint printers connect ',node('span','',pending.client));
    text('setup-title','Add printer');
    $('setup-instructions').hidden=false;
    $('setup-success').hidden=true;
    dialog.showModal();
  };
  $('setup-close').onclick=close;
  dialog.oncancel=close;
  $('setup-copy').onclick=async()=>{
    const target=pending;
    try {
      await navigator.clipboard.writeText($('setup-command').textContent);
      if (pending===target) text('setup-message','Copied. Run it in the Clawprint folder on your server.');
    } catch {
      if (pending!==target) return;
      window.getSelection()?.selectAllChildren($('setup-command'));
      text('setup-message','The command is selected. Use your device’s Copy action.');
    }
  };
  $('setup-check').onclick=()=>{
    if (!pending) return;
    pending.waiting=true;
    text('setup-message','Checking for printers…');
    poll();
  };
  function disconnected() {
    if (!pending) return;
    pending.waiting=true;
    text('setup-message','Reconnecting to Clawprint…');
  }
  return {update,reset,disconnected,resume};
})();
function rank(p) {
  if (p.issue || ['PAUSE','FAILED'].includes(p.state)) return 0;
  if (!p.online) return 1;
  return ['RUNNING','PREPARE','SLICING'].includes(p.state) ? 2 : 3;
}
function printerCard(p, favorite, storageKey) {
  const article=node('article','panel printer-tile');
  const link=node('a','printer-open');
  link.href='/?printer='+p.id;
  const heading=node('div','printer-heading');
  const glyph=node('span','machine-symbol');
  glyph.append(icon('printer'));
  const label=node('h2','',p.label);
  heading.append(glyph,label);
  const urgent=rank(p)===0;
  const line=node('div','printer-line');
  const state = !p.online ? 'Offline' : phase[p.state] || 'Connected';
  const badge=node('span','badge '+(urgent?'urgent':p.online?'ready':''),state);
  line.append(badge);
  if (p.online && p.minutes!=null) line.append(node('span','',duration(p.minutes)+' left'));
  const name = !p.online ? (p.lastReport?'Last report '+new Date(p.lastReport*1000).toLocaleString():'Waiting for a report') :
    p.job || (p.state==='IDLE'?'Ready for a print':'Waiting for job details');
  const job=node('p','printer-job',name);
  if (!p.job) job.classList.add('quiet-job');
  link.append(heading,line,job);
  if (p.online && p.percent!=null) {
    const row=node('div','printer-progress');
    const progress=node('progress');
    progress.max=100;
    progress.value=p.percent;
    progress.setAttribute('aria-label','Print progress');
    row.append(progress,node('strong','',p.percent+'%'));
    link.append(row);
  }
  const end=node('div','printer-bottom');
  if (p.issue) {
    const problem=node('span','printer-problem',p.issue);
    problem.prepend(icon('bell'));
    end.append(problem);
  } else {
    end.append(node('span','',p.writable ? 'Editor' : 'View only'));
  }
  const more=node('span','printer-more','View printer');
  more.append(icon('forward'));
  end.append(more);
  link.append(end);
  const star=node('button','tool favorite');
  star.dataset.favorite=p.id;
  star.setAttribute('aria-pressed',String(p.id===favorite));
  star.title=(p.id===favorite?'Unpin ':'Pin ')+p.label;
  star.setAttribute('aria-label',star.title);
  star.append(icon('star'));
  star.onclick=()=>{
    try {
      if (p.id===favorite) localStorage.removeItem(storageKey);
      else localStorage.setItem(storageKey,p.id);
      renderDirectory(lastList);
    } catch {issue('notice','This browser couldn’t save your favorite.');}
  };
  article.append(link,star);
  return article;
}
function directoryMode(show) {
  $('dashboard-detail').hidden=show;
  $('directory').hidden=!show;
  $('access').hidden=$('alerts').hidden=show;
  if (!show) return;
  if (mode!=='off') stopPlayer();
  if (document.fullscreenElement) document.exitFullscreen().catch(()=>{});
  feed.classList.remove('expanded');
  if (selectedSummary) {
    editorUI.reset();
    racks([]);
    renderJob(null,null);
    selectedSummary=null;
  }
  hasCamera=false;
  $('entry').hidden=true;
  $('app').hidden=false;
  paired=true;
  $('directory-link').hidden=true;
  $('online').classList.remove('ok');
  issue('notice','');
}
function renderDirectory(data, missing=false) {
  directoryMode(true);
  const list=data.printers;
  const unavailable=missing || !list.length;
  $('missing').hidden=!unavailable;
  const available=$('missing').querySelector('a');
  available.hidden=!list.length;
  available.textContent=list.length>1?'All printers':'View available printer';
  available.href=list.length===1?'/?printer='+list[0].id:'/?all';
  text('missing-title',missing?'Printer unavailable':'No printers yet');
  text('missing-info',missing?'This printer may have been disabled or your access changed.':
    'This browser is paired. Add a printer or ask the server owner to share one.');
  text('name',unavailable?'Printers':'All printers');
  text('online',list.filter(p=>p.online).length+' of '+list.length+' online');
  $('online').hidden=unavailable;
  text('updated',unavailable?'':'Updated '+time(new Date(),true));
  document.title=(unavailable?'Unavailable':'All printers')+' · Clawprint';
  const grid=$('printer-grid');
  grid.hidden=unavailable;
  if (unavailable) {
    grid.replaceChildren();
    lastList=directoryKey=null;
    return;
  }
  lastList=data;
  const storageKey='clawprint.favorite.'+data.instance;
  let favorite;
  try {favorite=localStorage.getItem(storageKey);} catch {}
  const printers=list.slice().sort((a,b)=>rank(a)-rank(b) ||
    Number(b.id===favorite)-Number(a.id===favorite) || a.label.localeCompare(b.label));
  const key=JSON.stringify([printers.map(({lastReport, ...p})=>p.online?p:{...p,lastReport}),favorite]);
  if (key===directoryKey) return;
  directoryKey=key;
  const focus=grid.contains(document.activeElement)?document.activeElement:null;
  grid.replaceChildren(...printers.map(p=>printerCard(p,favorite,storageKey)));
  if (focus) {
    const same=Array.from(grid.querySelectorAll('a,button')).find(el=>
      focus.dataset.favorite ? el.dataset.favorite===focus.dataset.favorite : el.href===focus.href);
    same?.focus({preventScroll:true});
  }
}
function presentDetail(data, printer, count) {
  directoryMode(false);
  selectedSummary=printer;
  $('online').hidden=false;
  $('directory-link').hidden=count<2;
  refresh({...data,name:printer?.label || data.name});
}
async function poll() {
  clearTimeout(pollTimer);
  if (document.hidden) return;
  const seq=++requestSequence;
  let directoryReady=false;
  const read=path=>fetch(path,{cache:'no-store',signal:AbortSignal.timeout(7000)});
  try {
    const index=await read('/watch/printers');
    if (seq!==requestSequence) return;
    if (index.status===401) return locked(paired?'This browser is no longer paired. Use a new code.':'');
    const legacy=index.status===404;
    if (!index.ok && !legacy) throw new Error();
    const data=legacy?{printers:[]}:await index.json();
    if (seq!==requestSequence) return;
    const list=data.printers;
    if (!Array.isArray(list) || list.some(p=>!idPattern.test(p.id))) throw new Error();
    // Both / and a saved /?all open the only visible printer. Pin the URL so
    // losing access later can never switch this tab to a different printer.
    if (!legacy && selectedID===null && list.length===1) {
      selectedID=list[0].id;
      route.set('printer',selectedID);
      history.replaceState(null,'','/?printer='+selectedID);
    }
    const printer=list.find(p=>p.id===selectedID);
    // The directory supersedes an older overview even if the remaining
    // printer's status times out. Do not leave revoked jobs or setup links.
    printerSetup.update(data,!!printer);
    directoryReady=true;
    if (printer && !$('directory').hidden) {
      $('directory').hidden=true;
      $('printer-grid').replaceChildren();
      lastList=directoryKey=null;
      text('name',printer.label);
      text('online','Connecting');
      $('online').hidden=false;
      text('updated','');
      document.title='Clawprint';
    }
    if (printer) $('directory-link').hidden=list.length<2;
    if (selectedID!==null && !printer) {
      renderDirectory(data,true);
    } else if (selectedID===null && !legacy) {
      renderDirectory(data);
    } else {
      const path=printer?'/watch/printers/'+printer.id:'/watch';
      const res=await read(path+'/status');
      if (seq!==requestSequence) return;
      if (res.status===401) return locked('This browser is no longer paired. Use a new code.');
      if (res.status===404 && printer) {
        renderDirectory(data,true);
      } else {
        if (!res.ok) throw new Error();
        const status=await res.json();
        if (seq!==requestSequence) return;
        if (printer && status.printerID!==printer.id) {
          renderDirectory(data,true);
        } else {
          watchRoot=path;
          presentDetail(status,printer,list.length);
        }
      }
    }
    printerSetup.resume();
    $('reconnecting').hidden=true;
  } catch {
    if (seq!==requestSequence) return;
    if (!directoryReady) printerSetup.disconnected();
    if (paired && $('app').hidden) {
      $('reconnecting').hidden=false;
    } else if (paired) {
      editorUI.offline();
      text('online','Reconnecting');
      $('online').classList.remove('ok');
      issue('notice',selectedSummary || lastList ? 'Connection lost. Showing the last report while Clawprint reconnects.' :
          'Connecting to your printer. Clawprint will try again automatically.');
    } else {
      $('entry').hidden=false;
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
  editorUI.reset();
  $('app').hidden=true;
  document.title='Clawprint';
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
