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

// A browser receives just the current printer's display copy. Artwork stays
// in memory and is fetched once per revision, outside the status poll.
const personality = (() => {
  let key, requested, pack, sheet, data, moment, dismissed, nextRetry=0;
  const labels=['Pairing','First layer','Camera offline','Print finished'];
  const fields=['welcome','adhesion','camera','finished'];
  const note=$('personality-note');
  function avatar(index) {
    if (!sheet) {
      const letter=node('span','pack-avatar',pack ? Array.from(pack.name)[0] : '');
      if (!pack) letter.append(icon('printer'));
      letter.setAttribute('aria-hidden','true');
      return letter;
    }
    const image=node('canvas','pack-avatar');
    image.width=image.height=192;
    image.setAttribute('aria-hidden','true');
    const pose=pack.frames?.[index] ?? 0;
    image.getContext('2d').putImageData(sheet,-192*(pose%2),-192*Math.floor(pose/2));
    return image;
  }
  function pixels(p) {
    if (!p?.rgba) return null;
    if (p.frames && (p.frames.length!==4 || !p.frames.every(n=>Number.isInteger(n)&&n>=0&&n<4))) throw new Error();
    const side=p.frames?384:192;
    if (p.rgba.length!==side*side*4/3*4) throw new Error();
    const bytes=atob(p.rgba);
    if (bytes.length!==side*side*4) throw new Error();
    const buffer=new Uint8ClampedArray(bytes.length);
    for (let i=0;i<buffer.length;i++) buffer[i]=bytes.charCodeAt(i);
    return new ImageData(buffer,side,side);
  }
  function clear() {
    requested?.abort();
    requested=key=pack=sheet=data=moment=dismissed=null;
    nextRetry=0;
    note.hidden=true;
    $('settings-printer').hidden=true;
    $('personality-preview').open=false;
    for (const id of ['personality-art','pack-moments','personality-name','settings-name','pack-message','note-art'])
      $(id).replaceChildren();
  }
  function render() {
    const p=data?.printer;
    let index=-1;
    if (data?.camera && $('live').textContent==='Offline') index=2;
    else if (data?.fresh && p && !p.issue && !data.alerts?.some(a=>!a.dismissed && a.level!=='info')) {
      if (p.state==='FINISH') index=3;
      if (p.state==='RUNNING' && p.layer===2 && p.firstLayerChecked===true) index=1;
    }
    const changed=index!==moment;
    if (changed) { dismissed=null; moment=index; }
    const line=pack?.[fields[index]];
    note.hidden=!line || index===dismissed;
    if (!note.hidden && (changed || $('pack-message').textContent!==line)) {
      $('note-art').replaceChildren(avatar(index));
      text('pack-message',line);
    }
  }
  async function load(id,revision) {
    const ticket=requested=new AbortController();
    const timeout=setTimeout(()=>ticket.abort(),8000);
    try {
      const res=await fetch('/watch/printers/'+id+'/personality',{cache:'no-store',signal:ticket.signal});
      if (ticket!==requested) return;
      if (res.status===401) return locked('This browser is no longer paired. Use a new code.');
      if (res.status===403 || res.status===404) return clear();
      if (!res.ok) throw new Error();
      const value=await res.json();
      if (ticket!==requested) return;
      if (value.id!==id || value.revision!==revision || !value.pack) throw new Error();
      sheet=pixels(value.pack);
      pack=value.pack;
      $('personality-art').replaceChildren(avatar(3));
      $('pack-moments').replaceChildren(...fields.map((field,i)=>{
        const row=node('div','pack-pose'), message=node('div');
        message.append(node('small','',labels[i]),document.createTextNode(pack[field] || 'Quiet'));
        row.append(avatar(i),message);
        return row;
      }));
      render();
    } catch {
      if (ticket!==requested) return;
      nextRetry=Date.now()+15000;
      text('pack-moments','Preview unavailable. Retrying…');
    } finally {
      clearTimeout(timeout);
      if (requested===ticket) requested=null;
    }
  }
  function update(context,printer) {
    const info=printer?.personality;
    if (!info) { if (key) clear(); return; }
    const latest=[context.instance,context.setupClient,printer.id,info.revision].join('/');
    if (latest!==key) {
      clear();
      key=latest;
      $('settings-printer').hidden=false;
      text('settings-name',printer.label);
      text('personality-name',info.unavailable?'Unavailable':info.name || 'Quiet');
      $('personality-art').replaceChildren(avatar(3));
      text('pack-moments',info.unavailable?'This printer’s personality needs repair on the server.':
        info.name?'Loading preview…':'Messages and portraits are off.');
    }
    if (!info.unavailable && info.name && !pack && !requested && Date.now()>=nextRetry) load(printer.id,info.revision);
  }
  $('hide-note').onclick=()=>{ dismissed=moment; note.hidden=true; };
  return {clear,update,render,status(value) { data=value; render(); }};
})();

// All clients request the same local named stream. Do not retain a hidden player.
let player, library, objectURL, standbyTimer, stillTimer, watchdog;
let generation = 0, mode = 'off', paired = false, hasCamera = false, framesOnly = false;
function canPlay() { return paired && hasCamera && (!document.hidden || document.fullscreenElement); }
function videoLabel(value, live=false) {
  text('live',value);
  personality.render();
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
  personality.clear();
  $('settings-dialog').close();
  text('settings-scope','');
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
  personality.status(data);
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
// Only the current session may approve or submit. Keep input in the open
// dialog, never in storage, page URLs, analytics, console output or history.
const printerSetup = (() => {
  const dialog=$('printer-setup'), form=$('printer-form');
  const actions=[$('add-printer'),$('add-first')];
  let latest, pending, timer;
  function clearCode() {
    clearInterval(timer);
    text('approval-code','');
    text('approval-time','');
  }
  function close() {
    pending=null;
    dialog.close();
    clearCode();
    form.reset();
    text('setup-command','');
    text('setup-message','');
    issue('setup-error','');
    $('setup-links').replaceChildren();
  }
  function reset() {
    latest=null;
    close();
    for (const button of actions) button.hidden=true;
  }
  function edit() {
    $('printer-fields').hidden=false;
    $('printer-review').hidden=$('printer-back').hidden=true;
    text('setup-title','Add printer');
    text('printer-add','Review printer');
    issue('setup-error','');
  }
  function busy(value) {
    form.setAttribute('aria-busy',String(value));
    $('printer-add').disabled=$('printer-back').disabled=value;
    if (value) text('printer-add','Checking printer…');
  }
  async function send(action,body,target) {
    const r=await fetch('/watch/printers/setup/'+action,{
      method:'POST',headers:{'Content-Type':'application/json','X-Clawprint-Setup':target.instance,
        'X-Clawprint-Setup-Session':target.session},
      body:JSON.stringify(body),cache:'no-store',credentials:'same-origin',redirect:'error',
      signal:AbortSignal.timeout(50000)
    });
    const result=await r.json().catch(()=>({}));
    if (pending!==target) return;
    if (!r.ok) {
      issue('setup-error',result.error || 'Setup access changed. Reopen Add printer.');
      return;
    }
    return result;
  }
  async function requestCode() {
    const target=pending;
    if (!target || target.access!=='request') return;
    clearCode();
    issue('setup-error','');
    $('approval-renew').hidden=true;
    text('approval-time','Requesting a code…');
    try {
      const result=await send('request',{},target);
      if (pending!==target || target.access!=='request') return;
      if (!result || !/^[0-9]{8}$/.test(result.code)) throw new Error();
      text('approval-code',result.code.slice(0,4)+' '+result.code.slice(4));
      const end=Date.now()+300000;
      function showTime() {
        const seconds=Math.ceil((end-Date.now())/1000);
        if (seconds<=0) {
          clearCode();
          text('approval-time','Code expired');
          $('approval-renew').hidden=false;
        } else text('approval-time','Expires in '+Math.floor(seconds/60)+':'+String(seconds%60).padStart(2,'0'));
      }
      showTime();
      timer=setInterval(showTime,1000);
    } catch {
      if (pending!==target || target.access!=='request') return;
      $('approval-renew').hidden=false;
      text('approval-time','Couldn’t get a code. Try again.');
    }
  }
  function show(access) {
    pending.access=access;
    busy(false);
    edit();
    form.reset();
    clearCode();
    text('setup-message','');
    $('setup-approval').hidden=access!=='request';
    form.hidden=access!=='approved';
    $('setup-instructions').hidden=false;
    $('setup-instructions').open=!access;
    $('setup-success').hidden=true;
    if (access==='request') {
      text('setup-title','Approve this browser');
      requestCode();
    } else if (access==='approved' && dialog.open) $('printer-label').focus();
  }
  function update({setupClient,setupAccess,setupSession,instance,printers}) {
    if (typeof setupClient!=='string' || !/^(?:web|editor)-[a-f0-9]{12}$/.test(setupClient)
        || typeof instance!=='string' || !instance) return reset();
    if (pending && (pending.client!==setupClient || pending.instance!==instance)) close();
    if (pending && pending.access===setupAccess && pending.session!==setupSession) close();
    latest={client:setupClient,instance,access:setupAccess,session:setupSession,ids:new Set(printers.map(p=>p.id))};
    const count=printers.length;
    $('add-first').hidden=count!==0;
    $('add-printer').hidden=count>=4 && setupAccess!=='request';
    const names=count===1?'1 printer':count+' printers';
    text('settings-scope',names+(setupAccess==='approved'?' · Approved for setup':' · Browser paired'));
    if (!pending) return;
    if (pending.access!==setupAccess) {
      // Approval can also unlock earlier machines added by the same owner.
      // Keep the intended Add form open instead of claiming a new machine.
      pending.ids=latest.ids;
      pending.session=latest.session;
      pending.key='[]';
      show(setupAccess);
    }
    const added=printers.filter(p=>pending.id ? p.id===pending.id : !pending.ids.has(p.id));
    if (pending.waiting) {
      pending.waiting=false;
      text('setup-message','No new printers yet. This page will keep checking.');
    }
    const key=JSON.stringify(added.map(p=>[p.id,p.label]));
    if (key!==pending.key && !pending.saving) {
      pending.key=key;
      if (!added.length) { show(setupAccess); return; }
      clearCode();
      form.reset();
      text('setup-title',added.length===1?'Printer added':'Printers added');
      form.hidden=$('setup-approval').hidden=$('setup-instructions').hidden=true;
      $('setup-success').hidden=false;
      $('setup-links').replaceChildren(...added.map(p=>{
        const link=node('a','',`View ${p.label}`);
        link.href='/?printer='+p.id;
        return link;
      }));
      text('setup-message','');
      issue('setup-error','');
      if (dialog.open) $('setup-links').firstElementChild.focus();
    }
  }
  function resume() {
    if (pending && !dialog.open) dialog.showModal();
  }
  for (const button of actions) button.onclick=()=>{
    if (!latest) return;
    $('settings-dialog').close();
    pending={...latest,key:'[]'};
    $('setup-command').replaceChildren('./clawprint printers connect ',node('span','',pending.client));
    show(pending.access);
    dialog.showModal();
    if (!form.hidden) $('printer-label').focus();
  };
  $('setup-close').onclick=close;
  dialog.oncancel=close;
  $('approval-renew').onclick=requestCode;
  $('printer-back').onclick=edit;
  form.onsubmit=async e=>{
    e.preventDefault();
    const target=pending;
    if (!target || target.access!=='approved' || target.saving) return;
    const value=id=>$('printer-'+id).value.trim();
    const data={name:value('label'),host:value('ip'),serial:value('serial').toUpperCase(),code:value('code')};
    const ip=data.host.split('.').map(Number);
    if (!data.name) return issue('setup-error','Give the printer a name.');
    if (ip.length!==4 || ip.join('.')!==data.host || ip.some(n=>!Number.isInteger(n) || n<0 || n>255) ||
       !(ip[0]===10 || ip[0]===192 && ip[1]===168 || ip[0]===172 && ip[1]>=16 && ip[1]<=31 ||
         ip[0]===100 && ip[1]>=64 && ip[1]<=127)) {
      return issue('setup-error','Enter the printer’s private IPv4 address.');
    }
    issue('setup-error','');
    if ($('printer-review').hidden || target.name!==data.name || target.host!==data.host) {
      target.name=data.name;
      target.host=data.host;
      text('review-label',data.name);
      text('review-ip',data.host);
      text('setup-title','Add this printer?');
      text('printer-add','Verify and add printer');
      $('printer-fields').hidden=true;
      $('printer-review').hidden=$('printer-back').hidden=false;
      $('printer-back').focus();
      return;
    }
    target.saving=true;
    busy(true);
    try {
      const result=await send('add',data,target);
      if (pending!==target) return;
      if (result && idPattern.test(result.id)) {
        target.id=result.id;
        text('setup-message','Connected. Refreshing printers…');
        form.hidden=true;
        poll();
      }
    } catch {
      if (pending===target) issue('setup-error','Couldn’t reach Clawprint. Check All printers before trying again.');
    } finally {
      if (pending===target) {
        target.saving=false;
        $('printer-code').value='';
        busy(false);
        if (!target.id) {
          const reason=$('setup-error').textContent;
          edit();
          issue('setup-error',reason || 'Check the printer settings and try again.');
          $('printer-code').focus();
        }
      }
    }
  };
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
  function hide() {
    if (!dialog.open) return;
    dialog.close();
    $('printer-code').value='';
    if (pending && pending.access==='approved' && !pending.saving && !pending.id) edit();
  }
  return {update,reset,disconnected,resume,hide};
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
  personality.clear();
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
    printerSetup.update(data);
    personality.update(data,printer);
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
text('settings-host',location.host);
$('settings').onclick = () => {
  $('personality-preview').open=false;
  $('settings-dialog').showModal();
};
$('leave').onclick = () => {$('settings-dialog').close();issue('logout-error','');$('signout').showModal();};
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
  printerSetup.hide();
  personality.clear();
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
