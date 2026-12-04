import assert from 'node:assert/strict';
import { mkdtemp, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawn } from 'node:child_process';
import { setTimeout as sleep } from 'node:timers/promises';
import { fixture, allowed, denied, offer, endpoint } from './fixture.mjs';

const [dist,key,cert,chrome,png]=process.argv.slice(2);
assert.ok(dist&&key&&cert&&chrome, 'DIST KEY CERT CHROMIUM [PNG] required');
const app=await fixture({dist,key,cert,dropFirstCreateResponseFor:'metrics-db'});
const profile=await mkdtemp(join(tmpdir(),'portal-chrome-'));
let output='';
const ch=spawn(chrome,['--headless','--no-sandbox','--disable-dev-shm-usage','--disable-background-networking','--disable-component-update','--disable-sync','--no-first-run','--remote-debugging-port=0',`--user-data-dir=${profile}`,'about:blank'],{stdio:['ignore','ignore','pipe']});
ch.stderr.on('data', data=>{output=(output+data).slice(-4500);});
const sent=new Map(), requests=[], browserErrors=[];
let ws, counter=0;
async function until(fn, label) {
  for (let i=0;i<130;i++) { const v=await fn(); if(v)return v; await sleep(100); }
  throw Error('Timed out: '+label);
}
function cdp(method,params={}) {
  const id=++counter;
  return new Promise((resolve,reject)=>{sent.set(id,{resolve,reject});ws.send(JSON.stringify({id,method,params}));});
}
async function browser(expression) {
  const r=await cdp('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true});
  if (r.exceptionDetails) throw Error('Evaluation exception');
  return r.result.value;
}
const visible = text => until(()=>browser(`document.body?.innerText.includes(${JSON.stringify(text)})`),text);
const notVisible = text => browser(`!document.body.innerText.includes(${JSON.stringify(text)})`);
const click = text => browser(`(() => {const b=[...document.querySelectorAll('button')].find(b=>b.textContent.trim()===${JSON.stringify(text)}&&!b.disabled);if(!b)return false;b.click();return true})()`);
const btn = text => until(()=>click(text),text);
async function input(id,value) {
  assert.equal(await browser(`(() => {const elm=document.getElementById(${JSON.stringify(id)});if(!elm)return false;Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype,'value').set.call(elm,${JSON.stringify(value)});elm.dispatchEvent(new Event('input',{bubbles:true}));return true})()`),true,`input ${id}`);
}
async function select(id,value) {
  assert.equal(await browser(`(() => {const elm=document.getElementById(${JSON.stringify(id)});if(!elm)return false;elm.value=${JSON.stringify(value)};elm.dispatchEvent(new Event('change',{bubbles:true}));return true})()`),true,`select ${id}`);
}
try {
  const ports=await until(async()=>{if(ch.exitCode!==null)throw Error('Chromium exited: '+output);return readFile(join(profile,'DevToolsActivePort'),'utf8').catch(()=>null);},'Chrome CDP');
  const target=(await (await fetch(`http://127.0.0.1:${ports.split('\n')[0]}/json/list`)).json()).find(t=>t.type==='page');
  ws=new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((resolve,reject)=>{ws.addEventListener('open',resolve,{once:true});ws.addEventListener('error',reject,{once:true});});
  ws.addEventListener('message',({data})=>{
    const x=JSON.parse(data);
    if(x.id) {const waiter=sent.get(x.id);sent.delete(x.id);if(x.error)waiter?.reject(Error(x.error.message));else waiter?.resolve(x.result);}
    if(x.method==='Network.requestWillBeSent') {const u=new URL(x.params.request.url);requests.push({origin:u.origin,path:u.pathname,method:x.params.request.method});}
    if(x.method==='Runtime.exceptionThrown') browserErrors.push('JavaScript exception');
    if(x.method==='Log.entryAdded' && x.params.entry.source==='security' && x.params.entry.level==='error') browserErrors.push('Browser security error');
  });
  for(const domain of ['Network','Runtime','Log','Page'])await cdp(domain+'.enable');
  await cdp('Emulation.setDeviceMetricsOverride',{width:1366,height:940,deviceScaleFactor:1,mobile:false});
  const nav=await cdp('Page.navigate',{url:app.origin+'/portal-preview/'});
  assert.equal(nav.errorText,undefined);
  await btn('Đăng nhập'); await visible('UUID project');
  assert.equal(await browser("location.search === ''"),true);
  await input('project',allowed); await btn('Mở project'); await visible(offer);
  await btn('Chọn'); await input('db-name','INVALID');
  const createCount=()=>app.hits.filter(x=>x.method==='POST'&&x.path.endsWith('/instances')).length;
  await btn('Tạo database'); await visible('bắt đầu bằng chữ thường'); assert.equal(createCount(),0);
  await input('db-name','offering-disabled'); await btn('Tạo database'); await visible('Offering không còn khả dụng.');
  assert.equal(await browser("document.querySelector('#db-offering').getAttribute('aria-invalid')"),'true');
  const beforeStorageFailure=createCount();
  await input('db-name','storage-failure-db');
  await browser(`(() => {window.__storageSet=Object.getOwnPropertyDescriptor(Storage.prototype,'setItem');Object.defineProperty(Storage.prototype,'setItem',{configurable:true,value(){throw new DOMException('blocked','QuotaExceededError')}});return true})()`);
  await btn('Tạo database'); await visible('Không thể lưu dấu chờ');
  assert.equal(createCount(),beforeStorageFailure,'storage failure must block create POST');
  await browser(`Object.defineProperty(Storage.prototype,'setItem',window.__storageSet);delete window.__storageSet;true`);
  await select('db-offering',offer); await input('db-name','quota-db'); await btn('Tạo database'); await visible('Project đã hết quota.');
  const beforeLoss=createCount();
  await input('db-name','metrics-db'); await btn('Tạo database');
  await until(()=>app.hits.some(h=>h.result==='response_lost'),'fixture committed create and dropped its response');
  const outcome=await until(()=>browser(`['Chưa xác định kết quả tạo database','Không thể lấy dữ liệu từ DBaaS','Đang cấp phát'].find(t=>document.body.innerText.includes(t))`),'lost response outcome');
  assert.equal(createCount()-beforeLoss,1,'no automatic POST after a lost response');
  assert.deepEqual(app.createStats(),{operations:1,replays:0});
  assert.equal(outcome,'Chưa xác định kết quả tạo database');
  assert.equal(app.hits.filter(h=>h.result==='response_lost').length,1);
  assert.equal(await browser("document.querySelector('#db-name').disabled && document.querySelector('#db-offering').disabled"),true,'retry uses the unchanged request');
  await btn('Thử lại yêu cầu'); await visible('Đang cấp phát');
  assert.equal(createCount()-beforeLoss,2);
  assert.deepEqual(app.createStats(),{operations:1,replays:1});
  const hash=await browser('location.hash');assert.match(hash,/^#project=[a-f0-9-]+&operation=[a-f0-9-]+$/);
  const beforeRefresh=createCount();
  await cdp('Page.reload'); await btn('Đăng nhập'); await visible('Operator báo sẵn sàng'); await visible('SQL chưa được kiểm tra');
  await visible(endpoint); assert.equal(await browser('location.hash'),hash);assert.equal(createCount(),beforeRefresh);
  assert.ok(app.hits.some(h=>h.status===409&&h.path.endsWith('/connection')));
  assert.equal(await browser(`Object.keys(localStorage).length === 0 && Object.keys(sessionStorage).length === 0`),true);
  if(png){const img=await cdp('Page.captureScreenshot',{format:'png'});await writeFile(png,Buffer.from(img.data,'base64'));}
  await cdp('Emulation.setDeviceMetricsOverride',{width:390,height:840,deviceScaleFactor:1,mobile:false});
  assert.equal(await browser('document.documentElement.scrollWidth <= innerWidth'),true,'mobile view must not scroll sideways');
  await input('project',denied); await btn('Mở project'); await visible('Không tìm thấy hoặc bạn không có quyền truy cập.');
  assert.ok(await notVisible(endpoint));assert.ok(await notVisible(offer));assert.ok(await notVisible('metrics-db'));
  await cdp('Page.navigate',{url:app.origin+'/portal-preview/'+hash.replace(allowed,denied)});
  // A fragment-only navigation keeps the current document and login. Ensure both same-document
  // navigation and a cold reload fail closed without exposing the previous project's details.
  await visible('Không tìm thấy hoặc bạn không có quyền truy cập.');
  assert.ok(await notVisible(endpoint));
  await cdp('Page.reload');
  await btn('Đăng nhập'); await visible('Không tìm thấy hoặc bạn không có quyền truy cập.');
  assert.ok(!app.hits.some(x=>x.path.includes(denied+'/operations/')));
  assert.ok(app.hits.some(x=>x.path===`/v1/projects/${denied}/offerings`&&x.status===404));
  assert.ok(app.hits.some(x=>x.path===`/v1/projects/${allowed}/instances`&&x.status===202));
  assert.ok(app.hits.some(x=>x.path==='/oidc/token'&&x.status===200));
  // Fixture control: same payload with a fresh key must count separately, not dedupe by payload.
  await input('project',allowed); await btn('Mở project'); await visible(offer);
  await btn('Chọn'); await input('db-name','metrics-db'); await btn('Tạo database');
  await visible('Đang cấp phát'); assert.notEqual(await browser('location.hash'),hash);
  assert.equal(createCount()-beforeLoss,3);
  assert.deepEqual(app.createStats(),{operations:2,replays:1});

  // A committed request whose 202 body is lost remains blocked across reload and reauth.
  const beforeReloadLoss=createCount();
  const lostResponsesBefore=app.hits.filter(h=>h.result==='response_lost').length;
  app.dropNextCreateResponseFor('reload-db');
  await btn('Danh mục & tạo');
  assert.equal(await browser('location.hash'),`#project=${allowed}`,'switching back to create clears an old operation route');
  await visible(offer); await btn('Chọn');
  await input('db-name','reload-db'); await btn('Tạo database');
  await until(()=>app.hits.filter(h=>h.result==='response_lost').length>lostResponsesBefore,'fixture lost reload-db response');
  assert.equal(createCount(),beforeReloadLoss+1);
  const pendingId=app.operationIds().at(-1);
  const marker=JSON.parse(await browser(`sessionStorage.getItem(${JSON.stringify('dbaas.portal-preview.pending-create')})`));
  assert.deepEqual(marker,{v:1,projects:[allowed]},'marker stores version and project UUID only');

  await cdp('Page.reload');
  app.denyNextOfferings();
  await btn('Đăng nhập'); await visible('Phiên đăng nhập không còn hợp lệ.');
  assert.equal(createCount(),beforeReloadLoss+1,'401 recovery never posts a create');
  await btn('Đăng nhập'); await visible('Đã có yêu cầu tạo chưa xác định');
  assert.equal(createCount(),beforeReloadLoss+1,'reauth after response loss never auto-reposts');
  await browser(`document.querySelector('#db-name').form.requestSubmit();true`);
  assert.equal(createCount(),beforeReloadLoss+1,'old create flow remains blocked for this project');

  await input('project',denied); await btn('Mở project'); await visible('Không tìm thấy hoặc bạn không có quyền truy cập.');
  assert.ok(await notVisible(endpoint)); assert.ok(await notVisible('reload-db'));
  await input('project',allowed); await btn('Mở project'); await visible('Đã có yêu cầu tạo chưa xác định');
  assert.equal(createCount(),beforeReloadLoss+1,'switching projects does not clear the pending marker');

  await cdp('Page.navigate',{url:app.origin+`/portal-preview/#project=${allowed}&operation=${pendingId}`});
  await until(()=>app.hits.some(h=>h.method==='GET'&&h.path===`/v1/projects/${allowed}/operations/${pendingId}`),'authorized GET for known operation UUID');
  assert.equal(createCount(),beforeReloadLoss+1,'known operation UUID is tracked by GET, never POST');
  assert.deepEqual(JSON.parse(await browser(`sessionStorage.getItem(${JSON.stringify('dbaas.portal-preview.pending-create')})`)),{v:1,projects:[allowed]},'tracking does not trust browser marker to clear itself');

  await browser(`sessionStorage.setItem(${JSON.stringify('dbaas.portal-preview.pending-create')},'{broken')`);
  await cdp('Page.reload'); await btn('Đăng nhập'); await visible('Dấu chờ tạo database không đọc an toàn được');
  await btn('Danh mục & tạo');
  const beforeCorruptSubmit=createCount();
  await browser(`document.querySelector('#db-name').form.requestSubmit();true`);
  assert.equal(createCount(),beforeCorruptSubmit,'corrupt marker fails closed and never sends POST');
  console.log('PASS Chromium: reload/reauth after lost 202 does not POST again; 401, project switch, known operation GET and corrupt-marker fail-closed');
  const allowPath=/^(?:\/favicon\.ico|\/portal-preview\/(?:config\.json|favicon\.ico|assets\/[\w.-]+\.(?:css|js))?|\/oidc\/(?:\.well-known\/openid-configuration|authorize|token)|\/v1\/projects\/[a-f0-9-]+\/(?:offerings|instances(?:\/[a-f0-9-]+(?:\/connection)?)?|operations\/[a-f0-9-]+))$/;
  assert.deepEqual(requests.filter(x=>x.origin!==app.origin||!allowPath.test(x.path)),[]);
  assert.deepEqual(browserErrors,[]);
  console.log('PASS Chromium: lost create response; explicit retry sent 2 POSTs in total for 1 operation + 1 replay; same payload with a fresh key counted separately in fixture');
  console.log(`PASS Chromium: PKCE S256, catalog/create, inline 422 + quota + validation, provision→operator/SQL distinct, 409→endpoint, reload + reauth, wrong project 404 (no data), ${requests.length} requests within allowlist`);
} finally {
  ws?.close();ch.kill();await app.close();
}
