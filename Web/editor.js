'use strict';

// All credentials stay in HttpOnly cookies. No form can choose a role for an
// existing session. The role comes from the one-time invitation on the server.
const editorUI = (() => {
  let current, busy=false, loginRole='viewer', noticeTimer, ticket, previousAlertKey, previousControls;
  const action = (title,fn,style='chip',symbol) => {
    const b=node('button',style,title);
    b.type='button';
    if (symbol) b.prepend(icon(symbol));
    b.onclick=fn;
    return b;
  };

  function selectRole(role) {
    loginRole=role;
    for (const name of ['editor','viewer']) $('choose-'+name).setAttribute('aria-pressed',String(name===role));
    const edit=role==='editor';
    text('pair-command',edit?'./clawprint web --edit':'./clawprint web');
    text('code-label',edit?'Editor code':'Browser code');
    text('login-note',edit?'Use this code within five minutes on a trusted browser.':'Your code expires in five minutes.');
    $('pair-hint').replaceChildren(icon(edit?'edit':'eye'), edit?'Printer controls & editing · 30 days':'View only · Stays paired for 30 days');
    issue('login-error','');
    $('code').value='';
  }
  function brief(message,failed=false) {
    clearTimeout(noticeTimer);
    $('result').classList.toggle('bad',failed);
    issue('result',message);
    noticeTimer=setTimeout(()=>issue('result',''),failed?8000:4500);
  }
  let sessionVersion=0;
  function reset() {
    ++sessionVersion;
    ticket=null;
    current=null;
    previousAlertKey=previousControls=null;
    for(const dialog of document.querySelectorAll('dialog[open]')) dialog.close();
    for(const id of ['commands','roll-actions','inputs','alerts-list','result','action-title','action-detail',
      'config-place','config-title','attention-text','count']) $(id).replaceChildren();
    for(const id of ['commands','attention','result','count']) $(id).hidden=true;
    $('edit-code').value='';
    clearTimeout(noticeTimer);
  }
  function configureRole() {
    const edit=current?.access==='editor';
    const scopedViewer=selectedSummary && !selectedSummary.legacy && !edit;
    text('access-title',edit?'Editor access':scopedViewer?'View only':'Enable editing');
    text('access-info',edit?
      'This browser can manage spool balances and alerts, plus any printer controls enabled on the server. Sign out to remove access.':
      'Run this in the Clawprint folder on your server. Your current session will stay view only until you enter an editor code.');
    if (scopedViewer) text('access-info','To edit this printer, pair an editor and grant it access from the server. Your other printers keep their own permissions.');
    $('upgrade').hidden=$('upgrade-btn').hidden=edit || !!scopedViewer;
    $('access-dialog').querySelector('[data-close]').textContent=edit || scopedViewer?'Done':'Cancel';
    $('edit-code').value='';
    issue('upgrade-error','');
    $('access-dialog').showModal();
    if (!edit && !scopedViewer) $('edit-code').focus();
  }
  function bind() {
    for(const role of ['viewer','editor']) $('choose-'+role).onclick=()=>selectRole(role);
    $('access').onclick=configureRole;
    $('upgrade').onsubmit=async event=>{
      event.preventDefault();
      const b=$('upgrade-btn');
      b.disabled=true;
      try {
        const res=await post('login',{code:$('edit-code').value.trim(),role:'editor'});
        $('edit-code').value='';
        if (res.status===401) return issue('upgrade-error','Invalid or expired editor code. Generate a new code and try again.');
        if (!res.ok) throw new Error();
        $('access-dialog').close();
        await poll();
        if (current?.access==='editor') brief('Editing enabled on this browser.');
      } catch { issue('upgrade-error','Couldn’t confirm the new access. Check the connection and try again.'); }
      finally { b.disabled=false; }
    };
    $('attention').onclick=$('alerts').onclick=()=>{
      issue('alerts-error','');
      showAlerts(true);
      $('alerts-dialog').showModal();
    };
    document.querySelectorAll('[data-close]').forEach(b=>b.onclick=()=>b.closest('dialog').close());
    $('review').addEventListener('cancel',e=>{if(busy)e.preventDefault();});
    $('review').addEventListener('close',()=>{ ticket=null; });
    $('do-action').onclick=confirmAction;
    $('configure').addEventListener('close',()=>{ $('inputs').replaceChildren(); $('config-form').onsubmit=null; });
  }
  async function edit(step,body,target=current?.target) {
    const headers={'Content-Type':'application/json','X-Clawprint-Editor':'1'};
    if (selectedSummary) {
      if (!target || current?.printerID!==selectedSummary.id || current?.target!==target)
        throw new Error('The printer changed. Review the action again.');
      headers['X-Clawprint-Target']=target;
    }
    const res=await fetch(watchRoot+'/edit/'+step,{
      method:'POST',headers,
      body:JSON.stringify(body),cache:'no-store',signal:AbortSignal.timeout(8500)
    });
    if(res.status===403) throw new Error('Editor access is unavailable. Check this browser’s pairing.');
    if(res.status===204) return {};
    const result=await res.json().catch(()=>null);
    if(!res.ok) throw new Error(result?.error||'Couldn’t verify this change. Check the printer before trying again.');
    if(!result) throw new Error('No response from the server. Check the printer before trying again.');
    return result;
  }
  function messageFor(error) {
    return error instanceof TypeError || error.name==='TimeoutError'?
      'Connection interrupted. Check the printer before trying again.':error.message;
  }
  function selection() {
    return {version:current?.editor?.version,revision:current?.editor?.revision};
  }
  async function prepare(data) {
    if(busy || $('review').open) return;
    const version=sessionVersion;
    const origin=document.querySelector('dialog[open]');
    const errorID=origin?.id==='configure'?'config-error':null;
    if(errorID) issue(errorID,'');
    busy=true;
    try {
      if(!current?.editor || !data.version || data.version!==current.editor.version)
        throw new Error('Status changed. Reopen the control and try again.');
      const target=current.target;
      const prepared=await edit('prepare',data,target);
      if(version!==sessionVersion || !paired || (origin&&!origin.open) || !current?.editor) return;
      if (target!==current.target) throw new Error('Status changed. Reopen the control and try again.');
      ticket={id:prepared.id,target};
      issue('action-printer',prepared.printer||'');
      text('action-title',prepared.prompt.title);
      text('action-detail',prepared.prompt.detail);
      text('do-action',prepared.prompt.confirm);
      $('do-action').classList.toggle('danger',prepared.prompt.destructive);
      $('do-action').disabled=false;
      issue('action-error','');
      $('review').showModal();
      $('cancel-action').focus();
    } catch(error) {
      if(version!==sessionVersion) return;
      if(errorID) issue(errorID,messageFor(error));
      else if(origin?.open) issue('roll-error',messageFor(error));
      else brief(messageFor(error),true);
      poll();
    } finally { busy=false; }
  }
  async function confirmAction() {
    if(busy || !ticket) return;
    const {id,target}=ticket;
    ticket=null;
    busy=true;
    $('do-action').disabled=$('cancel-action').disabled=true;
    try {
      const result=await edit('confirm',{id},target);
      for (const name of ['review','configure','details']) $(name).close();
      brief(result.sent?'Command sent. Waiting for the printer to report the change.':'Filament saved.');
    } catch(error) {
      issue('action-error',messageFor(error));
    } finally {
      $('cancel-action').disabled=false;
      busy=false;
      poll();
    }
  }
  function showAlerts(force=false) {
    const alerts=current?.alerts||[], active=alerts.filter(a=>!a.dismissed && a.level!=='info');
    const high=alerts.find(a=>a.level==='error');
    const first=high||active[0];
    const fresh=!!current?.fresh;
    const canEdit=!!current?.editor;
    const signature=JSON.stringify([alerts,fresh,current?.access]);
    if(!force && previousAlertKey===signature) return;
    previousAlertKey=signature;
    $('count').hidden=!active.length;
    text('count',active.length);
    $('alerts').setAttribute('aria-label',fresh?'Printer alerts, '+active.length+' active':'Printer alerts, waiting for status');
    $('attention').hidden=!first || !fresh;
    $('attention').classList.toggle('bad',!!high);
    if(first) {
      const summary=/^18[0-9A-F]{2}_9700_0003_0001$/.test(first.code)?
        'AMS HT is too hot for RFID reading or assisted feeding.':first.message;
      text('attention-text',summary);
    }
    text('alerts-help',!fresh?'Waiting for a current report. Any messages below were last seen on the printer.':
      !alerts.length?'The printer reports no active alerts.':alerts.every(a=>a.level==='info')?
        'No active alerts. These diagnostic codes are available for reference.':canEdit?
        'Dismissal is shared across Clawprint. It won’t clear the condition on the printer or silence future alerts.':
        'These messages come from the printer. Pair as an editor to dismiss them in Clawprint.');
    const target=$('alerts-list');
    const focus=target.contains(document.activeElement)?document.activeElement.dataset.key:null;
    target.replaceChildren();
    for (const section of ['active','diagnostic','dismissed']) {
      const dismissed=section==='dismissed';
      const group=alerts.filter(a=>(a.dismissed?'dismissed':a.level==='info'?'diagnostic':'active')===section);
      if(!group.length) continue;
      const heading=section==='diagnostic'?'Diagnostics':dismissed?
        (fresh?'Dismissed · still reported':'Dismissed'):(fresh?'On the printer':'Last reported');
      target.append(node('h3','',heading));
      for(const item of group) {
        const row=node('article','diagnostic '+item.level);
        row.append(node('strong','',item.source),node('p','',item.message),
          node('small','',''+item.code+' · '+time(new Date(item.since*1000))));
        if(canEdit) {
          const b=action(dismissed?'Restore':'Dismiss in Clawprint',async()=>{
            b.disabled=true;
            issue('alerts-error','');
            try { await edit('alerts',{id:item.id,dismissed:!dismissed}); }
            catch(error) { issue('alerts-error',messageFor(error)); }
            finally { b.disabled=false; await poll(); }
          });
          b.dataset.key=item.id;
          row.append(b);
        }
        target.append(row);
      }
    }
    if(focus) Array.from(target.querySelectorAll('button')).find(b=>b.dataset.key===focus)?.focus({preventScroll:true});
  }

  function update(data) {
    const prev=current;
    current=data;
    if (ticket && (ticket.target!==data.target || !data.editor)) {
      ticket=null;
      $('do-action').disabled=true;
      issue('action-error','The printer status changed. Close and review the action again.');
    }
    const access=data.access==='editor';
    const priv=data.editor;
    const p=data.printer;
    if(prev?.access!==data.access) {
      for(const id of ['configure','review','details','access-dialog']) $(id).close();
      $('access').replaceChildren(icon(access?'edit':'eye'),node('span','',access?'Editor':'View only'));
      $('access').classList.toggle('editing',access);
      $('access').title=access?'Editor access':'Enable editing';
      $('access').setAttribute('aria-label', $('access').title);
    }
    showAlerts();
    const state=p?.state;
    const key=JSON.stringify([state,priv?.version,priv?.controls,priv?.light]);
    if(key===previousControls) return;
    previousControls=key;
    const bar=$('commands');
    bar.replaceChildren();
    if(priv?.controls) {
      if(['RUNNING','PREPARE','PAUSE'].includes(state)) {
        const paused=state==='PAUSE';
        bar.append(action(paused?'Resume':'Pause',()=>prepare({...selection(),operation:paused?'resume':'pause'}),
          'chip primary',paused?'play':'pause'),
          action('Stop',()=>prepare({...selection(),operation:'stop'}),'chip halt','stop'));
      }
      if(priv.light!=null) {
        const light=action(priv.light?'Light on':'Light off',()=>prepare({...selection(),operation:'light',on:!priv.light}),
          'chip light','lamp');
        light.setAttribute('aria-pressed',String(priv.light));
        light.title=priv.light?'Turn off chamber light':'Turn on chamber light';
        bar.append(light);
      }
    }
    bar.hidden=bar.childElementCount===0;
  }
  function offline() {
    if(!current) return;
    update({...current,fresh:false,editor:null});
    racks(current.printer?.units||[]);
  }
  function field(id,label,value,attributes={}) {
    const wrap=node('div','field'), caption=node('label','',label);
    caption.htmlFor=id;
    const input=node('input');
    Object.assign(input,{id,required:true,...attributes});
    input.value=value??'';
    wrap.append(caption,input);
    $('inputs').append(wrap);
    return input;
  }
  function select(id,label,options,value) {
    const wrap=node('div','field'), caption=node('label','',label);
    caption.htmlFor=id;
    const choices=node('select');
    choices.id=id;
    choices.required=true;
    for(const [key,display] of options) choices.add(new Option(display,key));
    if(value!=null) choices.value=value;
    wrap.append(caption,choices);
    $('inputs').append(wrap);
    return choices;
  }
  function help(value) {
    const note=node('p','fine',value);
    $('inputs').append(note);
    return note;
  }
  function form(place,title,build) {
    text('config-title',title);
    text('config-place',place);
    $('inputs').replaceChildren();
    issue('config-error','');
    const read=build();
    $('config-form').onsubmit=e=>{e.preventDefault();prepare(read());};
    $('configure').showModal();
  }
  function dry(unit,line) {
    if(!current?.editor?.controls || unit.number==null) return;
    if(!unit.drying && (!unit.canDry || !unit.trays.some(t=>!t.empty))) return;
    const active=!!unit.drying;
    line.classList.add('managed');
    if(active) line.children[1].classList.add('time-left');
    const b=action(active?'Stop':'Start drying',()=>{
      const target={...selection(),unit:unit.number};
      if(active) return prepare({...target,operation:'stopDrying'});
      form(unit.name,'Start drying',()=>{
        const options=[];
        for(let c=45;c<=(unit.single?85:65);c+=5) options.push([c,c+' °C']);
        const temp=select('temperature','Temperature',options,unit.single?65:55);
        const hours=select('hours','Duration',Array.from({length:24},(_,i)=>[i+1,i+1+(i?' hours':' hour')]),8);
        help('Check the recommended drying temperature for every roll in this unit.');
        return ()=>({...target,operation:'startDrying',temperature:Number(temp.value),hours:Number(hours.value)});
      });
    },active?'chip halt':'chip',active?'stop':'heat');
    b.setAttribute('aria-label',(active?'Stop':'Start')+' drying in '+unit.name);
    line.append(b);
  }
  function spoolActions(unit,t,id) {
    const area=$('roll-actions');
    area.replaceChildren();
    const editor=current?.editor;
    if(current?.access!=='editor') {
      area.append(action('Enable editing',()=>{$('details').close();configureRole();},'chip','edit'));
      return;
    }
    if(!editor || !t.edit) {
      area.append(node('p','fine',!editor?'Waiting for fresh printer status.':'This spool is identified by the printer. Its details are read only.'));
      return;
    }
    const target={...selection(),unit:unit.number,slot:t.slot};
    const meta=t.edit;
    const selected=editor.replacement;
    const swap=selected?.bay===unit.number+':'+(t.slot-1)?selected:null;
    const fromLoad=(changingRoll)=>{
      if(changingRoll && swap?.applied) {
        help('This is another replacement. Check the balance after this print. The previous split will no longer apply.');
        return ()=>null;
      }
      if(!swap) {
        if(['PREPARE','RUNNING','PAUSE'].includes(current.printer.state)) help('A manual adjustment skips automatic deduction for this roll on the current job.');
        return ()=>null;
      }
      const choose=select('weight-at','When was this weight measured?',[
        ['swap','When loaded at layer '+swap.layer],['manual','Already adjusted for this print']
      ],swap.applied||!t.estimate?'swap':'manual');
      const note=help('');
      const show=()=>{note.textContent=choose.value==='swap'?
        'Records the old roll as empty. About '+Math.round(swap.remaining)+' g will be deducted at completion, based on sliced extrusion.':
        'No further deduction for this print.';};
      choose.onchange=show; show();
      return ()=>choose.value==='swap'?swap.layer:null;
    };
    function balance(replace) {
      form(id,replace?'Replace roll':t.estimate?'Edit balance':'Track this roll',()=>{
        const name=field('roll-name','Spool name',replace?'':meta.name||t.detail||t.material,{maxLength:50,placeholder:'Black PETG'});
        const capacity=field('capacity','Original net weight (g)',replace?1000:meta.capacity||1000,
          {type:'number',min:1,max:5000,step:1,inputMode:'numeric'});
        const grams=field('grams','Filament left (g)',!replace&&t.grams!=null?Number(t.grams.toFixed(3)):'',
          {type:'number',min:0,step:'any',inputMode:'decimal',placeholder:'Weight without spool'});
        const percent=field('remaining-percent','Remaining (%)',null,
          {type:'number',min:0,max:100,step:'any',inputMode:'decimal',placeholder:'Or enter a percentage'});
        function calculate() {
          grams.max=capacity.value;
          percent.value=!grams.value||capacity.valueAsNumber<=0?'':Number((grams.valueAsNumber*100/capacity.valueAsNumber).toFixed(2));
        }
        calculate();
        grams.oninput=capacity.oninput=calculate;
        percent.oninput=()=>{grams.value=percent.value&&capacity.value?Number((percent.valueAsNumber*capacity.valueAsNumber/100).toFixed(3)):'';};
        const point=fromLoad(replace);
        return ()=>({...target,operation:replace?'replace':'save',name:name.value.trim(),capacity:capacity.valueAsNumber,
          grams:grams.valueAsNumber,fromRunoutLayer:point()});
      });
    }
    if(swap) area.append(node('p','fine',swap.applied?
      'Tracking from layer '+swap.layer+' · About '+Math.round(swap.remaining)+' g will be deducted at completion.':
      'Runout on layer '+swap.layer+'. Enter the new roll’s weight when loaded to account for the rest of this print.'));
    if(meta.track) {
      area.append(action(t.estimate?'Edit balance':'Track this roll',()=>balance(false),'chip primary','edit'));
      if(t.estimate) area.append(action('Replace roll',()=>balance(true)));
      if(meta.stored.length) area.append(action('Use a stored roll',()=>{
        form(id,'Assign stored roll',()=>{
          const saved=select('stored','Matching material and color',meta.stored.map(r=>[r.id,r.name+' · '+Math.round(r.grams)+' g']));
          const point=fromLoad(true);
          return ()=>({...target,operation:'load',stored:saved.value,fromRunoutLayer:point()});
        });
      }));
    } else if(!t.material||!t.color) area.append(node('p','fine','Assign a material and color before tracking.'));
    else area.append(node('p','fine','Manual tracking is unavailable. Check inventory settings in the app.'));
    if(editor.controls && editor.profiles.length) area.append(action('Edit material & color',()=>{
      form(id,'Printer settings',()=>{
        const choices=editor.profiles.map(x=>[x.code,x.name]);
        if(meta.profile&&!choices.some(([code])=>code===meta.profile)) choices.unshift([meta.profile,'Keep current profile']);
        const profile=select('profile','Filament profile',[['','Choose a profile'],...choices],meta.profile||'');
        const color=field('color','Filament color','#'+(t.color||'000000').slice(0,6),{type:'color'});
        const hex=field('hex','Hex color',color.value.slice(1).toUpperCase(),{maxLength:6,pattern:'[0-9a-fA-F]{6}'});
        color.oninput=()=>{hex.value=color.value.slice(1).toUpperCase();};
        hex.oninput=()=>{if(/^[a-f0-9]{6}$/i.test(hex.value))color.value='#'+hex.value;};
        help('This updates the untagged bay on the printer. Your balance stays in Clawprint.');
        return ()=>({...target,operation:'material',profile:profile.value,color:hex.value.toUpperCase()});
      });
    }));
    else if(editor.controls) area.append(node('p','fine','Material and color can be changed when the printer is idle.'));
    if(t.estimate&&meta.track) area.append(action('Move to storage',()=>prepare({...target,operation:'unload'}),'chip subtle'));
    const error=node('p'); error.id='roll-error'; error.hidden=true; error.setAttribute('role','alert'); area.append(error);
  }
  return {bind,reset,update,dry,spoolActions,offline,get role(){return loginRole;},
          get rackKey(){return [current?.access,current?.editor?.version,current?.editor?.revision,current?.editor?.replacement];}};
})();
