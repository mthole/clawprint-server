'use strict';

// Never connects to a configured installation. The harness creates both test printers.
const {chromium}=require('playwright-core');
const assert=require('node:assert/strict');
const input=require('node:readline').createInterface({input:process.stdin});
const lines=input[Symbol.asyncIterator]();
const path=require('node:path');

async function run() {
  const {url,a,b,editor,viewer}=JSON.parse((await lines.next()).value);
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
    if(process.env.CLAWPRINT_SCREENSHOTS) await page.screenshot({
      path:path.join(process.env.CLAWPRINT_SCREENSHOTS,name+'-'+width+'.png'),fullPage:true
    });
  }
  try{
    const context=await session(editor), list=await context.newPage();
    await list.goto(url);
    await list.waitForSelector('.printer-tile:nth-child(2)');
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
    await list.goto(url);
    await list.waitForSelector('#feed');
    assert(await list.locator('#directory').isHidden());
    assert.equal(new URL(list.url()).searchParams.get('printer'),a);
    const read=await session(viewer), page=await read.newPage();
    await page.goto(url+'/?printer='+b);
    await page.waitForSelector('#job');
    assert(await page.locator('#commands').isHidden());
    await page.goto(url+'/?printer=bad');
    await page.waitForSelector('#missing');
    assert(await page.locator('#feed').isHidden());
    await page.route('**/watch/printers',async route=>{
      const response=await route.fetch();
      const result=await response.json();
      await route.fulfill({response,json:{...result,printers:result.printers.filter(p=>p.id===b)}});
    });
    await page.goto(url);
    await page.waitForSelector('.printer-open');
    assert.equal(await page.locator('.printer-open').getAttribute('href'),'/?printer='+b);
    assert(await page.locator('#feed').isHidden());
    await page.goto(url+'/?printer='+a);
    await page.waitForSelector('#missing');
    assert(await page.locator('#feed').isHidden());
    assert.deepEqual(errors,[]);
    console.log('PASS • revoked tab closes review and video, viewers cannot edit, missing links never fall back');
  } finally {await browser.close()}
}

run().catch(e=>{console.error(e.message.slice(0,340));process.exitCode=1}).finally(()=>input.close());
