'use strict';

// Never connects to a configured installation. The harness creates both test printers.
const {chromium}=require('playwright-core');
const assert=require('node:assert/strict');
const input=require('node:readline').createInterface({input:process.stdin});
const lines=input[Symbol.asyncIterator]();
const path=require('node:path');

async function run() {
  const {url,a,b,editor,viewer,editorID,viewerID,mixed,enroll}=JSON.parse((await lines.next()).value);
  assert(/^https:\/\/127\.0\.0\.1:\d+$/.test(url));
  const browser=await chromium.launch({headless:true,executablePath:process.env.CHROME_PATH});
  const errors=[];
  async function session(cookie){
    const context=await browser.newContext({ignoreHTTPSErrors:true,viewport:{width:1280,height:840}});
    context.setDefaultTimeout(13000);
    context.on('page',p=>p.on('pageerror',e=>errors.push(e.message)));
    await context.route('**/*',r=>r.request().url().startsWith(url+'/')?r.continue():r.abort());
    const [name,value]=cookie.split('=');
    await context.addCookies([{url,name,value,httpOnly:true,secure:true,sameSite:'Strict'}]);
    return context;
  }
  async function checkSize(page,width,name){
    await page.setViewportSize({width,height:width<600?844:840});
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth),
           name+' has horizontal overflow at '+width);
    assert(await page.evaluate(()=>[...document.querySelectorAll('dialog[open]')].every(d=>
      d.scrollWidth<=d.clientWidth && d.getBoundingClientRect().right<=innerWidth)),
      name+' has dialog overflow at '+width);
    if(process.env.CLAWPRINT_SCREENSHOTS){
      // Capture using a single compositor surface even with fast camera updates.
      const height = await page.evaluate(()=>document.documentElement.scrollHeight);
      await page.setViewportSize({width,height});
      await page.screenshot({
        path:path.join(process.env.CLAWPRINT_SCREENSHOTS,name+'-'+width+'.png'),animations:'disabled'
      });
      await page.setViewportSize({width,height:width<600?844:840});
    }
  }
  try{
    if (enroll) {
      const context=await session(viewer), page=await context.newPage();
      await page.goto(url+'/');
      await page.waitForSelector('#feed');
      assert(await page.locator('#add-printer').isHidden());
      await page.locator('#settings').click();
      await page.locator('#personality-preview summary').click();
      await page.waitForSelector('#pack-moments canvas');
      assert.equal(await page.locator('#personality-name').textContent(),'Studio');
      assert.equal(await page.locator('#pack-moments .pack-pose').count(),4);
      assert.equal(await page.locator('#pack-moments img').count(),0);
      assert.match(await page.locator('#pack-moments').textContent(),/<img/);
      assert(await page.locator('#personality-note').isHidden());
      for(const width of [1280,320,390]) await checkSize(page,width,'settings');
      await page.locator('#leave').click();
      await page.locator('#stay').click();
      // Exercise the same page during a layer check, a dismissal, a printer
      // issue, and a completed job. Only the fixture's status is substituted.
      let phase='first';
      const statusURL='**/watch/printers/*/status';
      await page.route(statusURL,async route=>{
        const snapshot=phase;
        const response=await route.fetch();
        const json=await response.json();
        Object.assign(json,{fresh:true,online:true,alerts:[],camera:false});
        Object.assign(json.printer,{layer:2,firstLayerChecked:true,
          state:snapshot==='first'?'RUNNING':'FINISH',issue:snapshot==='issue'?'Check the printer':null});
        await route.fulfill({response,json});
      });
      await page.waitForSelector('#personality-note');
      assert.equal(await page.locator('#pack-message').innerText(),'First layer done.');
      assert.equal(await page.locator('#note-art canvas').count(),1);
      await checkSize(page,320,'layer-note');
      await page.locator('#hide-note').click();
      await page.waitForResponse(r=>r.url().endsWith('/status'));
      assert(await page.locator('#personality-note').isHidden());
      phase='issue';
      await page.waitForFunction(()=>document.getElementById('notice').textContent==='Check the printer');
      assert(await page.locator('#personality-note').isHidden());
      phase='done';
      await page.waitForSelector('#personality-note');
      assert.equal(await page.locator('#pack-message').innerText(),'<img src=test> All done.');
      assert.equal(await page.locator('#pack-message img').count(),0);
      await page.unroute(statusURL);
      console.log('PASS • a checked layer shows a dismissible note, warnings take priority and completion uses plain text');
      await page.locator('#settings').click();
      await page.locator('#add-printer').click();
      await page.waitForFunction(()=>/^\d{4} \d{4}$/.test(document.getElementById('approval-code').textContent));
      assert(await page.locator('#printer-form').isHidden());
      // Pass the ephemeral fixture challenge directly to the simulated phone.
      process.stdout.write('APPROVE '+(await page.locator('#approval-code').textContent()).replace(' ','')+'\n');
      assert.equal((await lines.next()).value,'APPROVED');
      await page.waitForSelector('#printer-label');
      for (const width of [1280,320,390]) await checkSize(page,width,'enroll');
      await page.locator('#printer-label').fill(enroll.name);
      await page.locator('#printer-ip').fill('127.0.0.1');
      await page.locator('#printer-serial').fill(enroll.serial);
      await page.locator('#printer-code').fill(enroll.code);
      await page.locator('#printer-add').click();
      await page.waitForSelector('#setup-error');
      await page.locator('#printer-ip').fill(enroll.host);
      await page.locator('#printer-add').click();
      await page.waitForSelector('#printer-review');
      await checkSize(page,320,'review');
      await page.locator('#printer-back').click();
      await page.locator('#printer-serial').fill('EXAMPLEH2C00001');
      await page.locator('#printer-add').click();
      await page.locator('#printer-add').click();
      await page.waitForSelector('#setup-error');
      assert(!await page.locator('#printer-code').inputValue());
      await page.locator('#printer-serial').fill(enroll.serial);
      await page.locator('#printer-code').fill(enroll.code);
      await page.locator('#printer-add').click();
      await page.locator('#printer-add').click();
      await page.waitForSelector('#setup-links a');
      assert(!await page.locator('#printer-code').inputValue());
      assert(!page.url().includes(enroll.code));
      assert(!await page.evaluate(v=>[localStorage,sessionStorage].some(s=>JSON.stringify(s).includes(v)),enroll.code));
      await page.locator('#setup-links a').click();
      await page.waitForSelector('#feed');
      assert(await page.locator('#commands').isHidden());
      await page.goto(url+'/?all');
      await page.locator('#settings').click();
      await page.locator('#add-printer').click();
      await page.waitForSelector('#printer-label');
      assert(await page.locator('#setup-approval').isHidden());
      assert.deepEqual(errors,[]);
      console.log('PASS • approved dashboard adds a printer, stays read-only and remembers approval on reload');
      return;
    }
    const context=await session(editor), list=await context.newPage();
    await list.goto(url);
    await list.waitForSelector('.printer-tile:nth-child(2)');
    assert(await list.locator('#add-printer').isHidden());
    await list.locator('#settings').click();
    assert(await list.locator('#add-printer').isVisible());
    assert(await list.locator('#settings-printer').isHidden());
    await list.keyboard.press('Escape');
    if(mixed){
      for(const width of [1280,390]) await checkSize(list,width,'families');
      let live=0, frames=0;
      list.on('request',req=>{
        if(req.url().endsWith('.m3u8')) live++;
        if(req.url().endsWith('/frame.jpeg')) frames++;
      });
      await list.locator('.printer-open[href="/?printer='+b+'"]').click();
      await list.waitForFunction(()=>document.querySelector('#still').naturalWidth>0);
      assert(await list.locator('#try-live').isHidden());
      assert(await list.locator('#still-note').isHidden());
      assert((await list.locator('#live').textContent()).startsWith('Snapshot · '));
      assert.deepEqual(await list.locator('#readings dt').allTextContents(),['Nozzle','Bed']);
      const body=await list.locator('body').innerText();
      assert(body.includes('3/5'));
      assert(!/Door open|Door closed|Chamber|Start drying|Light off|Left nozzle|Right nozzle|Video interrupted/i.test(body));
      assert.equal(await list.locator('button[aria-label*="drying"],.chip.light').count(),0);
      for(const width of [1280,768,390,320]) await checkSize(list,width,'mixed');
      await list.locator('#theme').click();
      await checkSize(list,390,'mixed-dark');
      await list.waitForResponse(r=>r.url().endsWith('/frame.jpeg')&&r.ok());
      assert(frames>=2 && live===0);
      await list.goto(url+'/?printer='+a);
      await list.waitForFunction(()=>document.querySelector('#video').videoWidth>0);
      assert.deepEqual(await list.locator('#readings dt').allTextContents(),['Left nozzle','Right nozzle','Bed','Chamber']);
      assert.deepEqual(errors,[]);
      console.log('PASS • two camera types, two or four temperature cells, no unsupported buttons at 320 to 1280 px');
      return;
    }
    const cards=list.locator('.printer-open');
    assert.equal(await cards.count(),2);
    assert.equal(await cards.first().getAttribute('href'),'/?printer='+b);
    assert(await list.locator('#feed').isHidden());
    assert(await list.locator('#commands').isHidden());
    for(const width of [1280,768,390,320]) await checkSize(list,width,'overview');
    await list.locator('#theme').click();
    await checkSize(list,390,'dark');
    await list.locator('.favorite').last().click();
    assert.equal(await list.locator('.favorite[aria-pressed=true]').getAttribute('data-favorite'),a);
    assert.equal(await cards.first().getAttribute('href'),'/?printer='+b);
    console.log('PASS • priority, favorite, no overview stream and narrow/light/dark layouts');
    const second=await context.newPage();
    await second.goto(url+'/?printer='+b);
    await second.waitForSelector('#commands button');
    await second.waitForFunction(()=>document.querySelector('#video').videoWidth>0);
    await checkSize(second,390,'detail');
    await second.locator('#commands button').first().click();
    await second.waitForSelector('#review[open]');
    assert((await second.locator('#action-printer').innerText()).includes(b.slice(0,6).toUpperCase()));
    const visibility=hidden=>second.evaluate(value=>{
      Object.defineProperty(document,'hidden',{value,configurable:true});
      document.dispatchEvent(new Event('visibilitychange'));
    },hidden);
    await visibility(true);
    assert(await second.locator('#review').isHidden());
    assert(await second.locator('#app').isHidden());
    await second.route('**/watch/printers',route=>route.abort(),{times:1});
    await visibility(false);
    await second.waitForSelector('#reconnecting');
    assert(await second.locator('#app').isHidden());
    await second.waitForSelector('#commands button');
    assert(await second.locator('#review').isHidden());
    console.log('PASS • tab return requires fresh permission and discards the review');
    await list.setViewportSize({width:1280,height:840});
    await cards.last().click();
    await list.waitForSelector('#commands button');
    await list.waitForFunction(()=>document.querySelector('#video').videoWidth>0);
    assert.equal(await list.locator('#video').evaluate(v=>v.videoWidth),640);
    await checkSize(list,1280,'detail');
    await list.locator('#commands button').first().click();
    await list.waitForSelector('#review[open]');
    assert((await list.locator('#action-printer').innerText()).includes(a.slice(0,6).toUpperCase()));
    await list.locator('#do-action').click();
    await list.waitForSelector('#review',{state:'hidden'});
    await second.waitForFunction(()=>document.querySelector('#video').videoWidth>0);
    assert.equal(await second.locator('#video').evaluate(v=>v.videoWidth),352);
    assert.equal(await second.locator('#job').innerText(),'Window planter');
    console.log('PASS • two real tabs retain different cameras and confirmations name the correct printer');
    await second.locator('#commands button').first().click();
    await second.waitForSelector('#review[open]');
    console.log('REVOKE');
    assert.equal((await lines.next()).value,'REVOKED');
    await second.waitForSelector('#missing');
    assert(await second.locator('#review').isHidden());
    assert(await second.locator('#feed').isHidden());
    assert.equal(await second.locator('#video').getAttribute('src'),null);
    await second.reload();
    await second.waitForSelector('#missing');
    assert(await list.locator('#feed').isVisible());
    // A bookmarked overview with one remaining printer must bypass the grid.
    await list.goto(url+'/?all');
    await list.waitForSelector('#feed');
    assert(await list.locator('#directory-link').isHidden());
    assert.equal(new URL(list.url()).searchParams.get('printer'),a);
    await list.goto(url);
    await list.waitForSelector('#feed');
    assert(await list.locator('#directory').isHidden());
    assert.equal(new URL(list.url()).searchParams.get('printer'),a);
    await checkSize(list,1280,'single');
    await list.waitForFunction(()=>document.querySelector('#job').textContent==="Pilot's garden clip");
    assert(await list.locator('#attention').isHidden());
    assert(await list.locator('#count').isHidden());
    await list.locator('#alerts').click();
    await list.waitForSelector('#alerts-dialog[open]');
    assert.equal(await list.locator('#alerts-list .diagnostic.info').count(),3);
    for(const id of ['0500_0600_0002_0006','0500_0600_0002_0005','0500_0200_0003_000A'])
      assert((await list.locator('#alerts-list').innerText()).includes(id));
    await list.keyboard.press('Escape');
    console.log('PASS • escaped title is plain text, three quiet diagnostics stay inspectable without a warning badge');
    await list.locator('#settings').click();
    await list.locator('#add-printer').click();
    assert.equal(await list.locator('#setup-command').textContent(),'./clawprint printers connect '+editorID);
    await checkSize(list,1280,'add');
    await list.keyboard.press('Escape');
    await checkSize(list,390,'single');
    assert(await list.locator('#add-printer').isHidden());
    await list.locator('#access').click();
    await list.keyboard.press('Escape');
    await list.locator('#settings').click();
    assert(await list.locator('#add-printer').isVisible());
    await list.locator('#add-printer').click();
    if (!await list.locator('#setup-check').isVisible()) await list.locator('#setup-instructions summary').click();
    await list.route('**/watch/printers/'+a+'/status', async route=>{
      const response=await route.fetch(), report=await response.json();
      await route.fulfill({response,json:{...report,fresh:false,online:true}});
    },{times:1});
    await list.locator('#setup-check').click();
    await list.waitForSelector('#notice');
    await list.waitForFunction(()=>document.getElementById('setup-message').textContent.includes('No new'));
    await list.route('**/watch/printers',route=>route.abort(),{times:1});
    await list.locator('#setup-check').click();
    await list.waitForFunction(()=>document.getElementById('setup-message').textContent.includes('Reconnecting'));
    await list.waitForFunction(()=>document.getElementById('setup-message').textContent.includes('No new'));
    await list.evaluate(()=>window.dispatchEvent(new Event('pagehide')));
    assert(await list.locator('#printer-setup').isHidden());
    await list.evaluate(()=>document.dispatchEvent(new Event('visibilitychange')));
    await list.waitForSelector('#printer-setup[open]');
    console.log('SHARE');
    assert.equal((await lines.next()).value,'SHARED');
    await list.waitForSelector('#setup-links a');
    await checkSize(list,390,'added');
    assert.equal(new URL(list.url()).searchParams.get('printer'),a);
    assert.equal(await list.locator('#setup-links a').getAttribute('href'),'/?printer='+b);
    await list.locator('#setup-links a').click();
    await list.waitForSelector('#job');
    assert.equal(new URL(list.url()).searchParams.get('printer'),b);
    assert(await list.locator('#commands').isHidden());
    console.log('PASS • paired add guide survives tab switching, shares only the new view and stays pinned');
    const read=await session(viewer), page=await read.newPage();
    await page.goto(url+'/?printer='+b);
    await page.waitForSelector('#job');
    assert(await page.locator('#commands').isHidden());
    await page.goto(url+'/?printer=bad');
    await page.waitForSelector('#missing');
    assert(await page.locator('#feed').isHidden());
    let allowed=[], malformed=false;
    await page.route('**/watch/printers',async route=>{
      const response=await route.fetch();
      const result=await response.json();
      if(malformed) result.setupClient=viewerID+' extra';
      await route.fulfill({response,json:{...result,printers:result.printers.filter(p=>allowed.includes(p.id))}});
    });
    await page.goto(url+'/?all');
    await page.waitForSelector('#missing');
    assert.equal(await page.getByText('All printers',{exact:true}).filter({visible:true}).count(),0);
    assert(await page.locator('#feed').isHidden());
    for(const width of [1280,320,390]) await checkSize(page,width,'empty');
    await page.locator('#add-first').click();
    assert.equal(await page.locator('#setup-command').textContent(),'./clawprint printers connect '+viewerID);
    if (!await page.locator('#setup-check').isVisible()) await page.locator('#setup-instructions summary').click();
    for(const width of [1280,320,390]){
      await checkSize(page,width,'setup');
      assert(await page.locator('#setup-command span').evaluate(e=>e.offsetHeight<=parseFloat(getComputedStyle(e).lineHeight)+1));
    }
    // No system clipboard writes in this test.
    await page.evaluate(()=>Object.defineProperty(navigator,'clipboard',{value:undefined}));
    await page.locator('#setup-copy').click();
    assert.equal(await page.evaluate(()=>getSelection().toString()),'./clawprint printers connect '+viewerID);
    malformed=true;
    await page.locator('#setup-check').click();
    await page.waitForSelector('#printer-setup',{state:'hidden'});
    assert(await page.locator('#add-first').isHidden());
    assert.equal(await page.locator('#setup-command').textContent(),'');
    malformed=false;
    await page.reload();
    await page.locator('#add-first').click();
    allowed=[b];
    await page.waitForSelector('#setup-links a');
    await page.locator('#setup-close').click();
    await page.waitForSelector('#job');
    assert.equal(new URL(page.url()).searchParams.get('printer'),b);
    assert(await page.locator('#directory-link').isHidden());
    assert.equal(await page.locator('#job').innerText(),'Window planter');
    assert(await page.locator('#commands').isHidden());
    await page.goto(url);
    await page.waitForSelector('#feed');
    assert.equal(new URL(page.url()).searchParams.get('printer'),b);
    allowed=[a,b];
    await page.waitForSelector('#directory-link');
    assert.equal(new URL(page.url()).searchParams.get('printer'),b);
    await page.locator('#directory-link a').click();
    await page.waitForSelector('.printer-tile:nth-child(2)');
    await page.route('**/watch/printers/'+b+'/status',route=>route.fulfill({status:503}),{times:1});
    allowed=[b];
    await page.waitForSelector('#notice');
    assert.equal(await page.locator('.printer-tile').count(),0);
    assert(await page.locator('#directory').isHidden());
    assert(await page.locator('#directory-link').isHidden());
    await page.waitForSelector('#feed');
    assert.equal(new URL(page.url()).searchParams.get('printer'),b);
    console.log('PASS • zero to one, extra-only, bookmarked overview, two to one and no surprise switches');
    await page.goto(url+'/?printer='+a);
    await page.waitForSelector('#missing');
    assert(await page.locator('#feed').isHidden());
    assert.equal(await page.locator('#missing a').innerText(),'View available printer');
    assert.equal(new URL(page.url()).searchParams.get('printer'),a);
    await page.locator('#missing a').click();
    await page.waitForSelector('#feed');
    assert.equal(new URL(page.url()).searchParams.get('printer'),b);
    assert.deepEqual(errors,[]);
    console.log('PASS • revoked tab closes review and video, viewers cannot edit, missing links never fall back');
  } finally {await browser.close()}
}

run().catch(e=>{console.error(e.message.slice(0,340));process.exitCode=1}).finally(()=>input.close());
