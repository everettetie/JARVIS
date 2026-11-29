import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {join} from 'node:path'
import {createServer} from 'node:https'
import {spawn} from 'node:child_process'
import {once} from 'node:events'
import {createInterface} from 'node:readline'
import {DatabaseSync} from 'node:sqlite'
import {setTimeout as delay} from 'node:timers/promises'

const env = process.env
const profile = JSON.parse(readFileSync(env.FIXTURE_PROFILE))
const origin = new URL(profile.viewer).origin
const callbackURL = new URL(profile.callback)
callbackURL.hash = ''
const callback = callbackURL.href
const exchangeOrigin = new URL(profile.exchange).origin
const owner = 'owner@example.test'
const key = await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},true,['sign','verify'])
const pin = Buffer.from(await crypto.subtle.exportKey('raw',key.publicKey)).toString('base64url')
function database(migration) {
  const db = new DatabaseSync(':memory:')
  db.exec(readFileSync(migration, 'utf8'))
  function prepare(sql, args=[]) {
    const s=db.prepare(sql)
    return {bind:(...v)=>prepare(sql,v),run:()=>({meta:s.run(...args)}),first:()=>s.get(...args)}
  }
  return {prepare,batch:async entries=>entries.map(v=>v.run())}
}
const red=readFileSync(new URL('../Fixtures/synthetic-red-left.jpg',import.meta.url))
const blue=readFileSync(new URL('../Fixtures/synthetic-blue-right.jpg',import.meta.url))
let relay, url, online=true, count=0, readTickets=0
const ops=[]
let heldHeartbeats=null
const server=createServer({cert:readFileSync(env.FIXTURE_CERT),key:readFileSync(env.FIXTURE_KEY)},async(req,res)=>{
  assert.equal(req.method,'POST');assert.equal(req.url,'/exchange')
  if(!online){res.destroy();return}
  const parts=[];for await(const chunk of req)parts.push(chunk)
  const body=Buffer.concat(parts)
  const wire=JSON.parse(Buffer.from(JSON.parse(body).msg,'base64url'))
  ops.push(wire[5]);count++
  if(heldHeartbeats && wire[5]==='pending') {
    await new Promise(resume=>heldHeartbeats.push(resume))
    if(res.destroyed)return
  }
  const reply=await relay.fetch(new Request(url+'/exchange',{method:'POST',headers:{'content-type':'application/json'},body}),renv)
  res.writeHead(reply.status,{'content-type':'application/json'});res.end(Buffer.from(await reply.arrayBuffer()))
})
server.listen(0,'127.0.0.1');await once(server,'listening');url='https://127.0.0.1:'+server.address().port
async function worker(dir) {
  const source=readFileSync(join(dir,'dist/server/index.js'),'utf8')
  assert(source.includes(exchangeOrigin))
  // Isolated deployment substitutions only. Use the same signing rules and all relative TTLs.
  const end=new Date(profile.closesUtc)
  const cutoff='Date.UTC('+[end.getUTCFullYear(),end.getUTCMonth(),end.getUTCDate()].join(',')+')'
  assert(source.includes(cutoff),'fixture must recognize the absolute deployment cutoff')
  const isolated=source.replaceAll(exchangeOrigin,url).replaceAll(cutoff,'Date.UTC(2100,0,1)')
  return (await import('data:text/javascript;base64,'+Buffer.from(isolated).toString('base64'))).default
}
const renv={DB:database(join(env.FIXTURE_RELAY,'drizzle/0000_mailbox.sql')),TRIAL_PUBLIC_KEY:pin}
const venv={DB:database(join(env.FIXTURE_VIEWER,'drizzle/0000_pair.sql')),TRIAL_OWNER_EMAIL:owner,
  TRIAL_RELAY:url+'/exchange',TRIAL_SIGNING_KEY:JSON.stringify(await crypto.subtle.exportKey('jwk',key.privateKey))}
relay=await worker(env.FIXTURE_RELAY);const viewer=await worker(env.FIXTURE_VIEWER)
globalThis.fetch=async(input,options)=>{
  const req=new Request(input,options)
  assert.equal(req.url,venv.TRIAL_RELAY)
  const wire=JSON.parse(Buffer.from((await req.clone().json()).msg,'base64url'))
  const response=await relay.fetch(req,renv)
  if(wire[5]==='read' && response.ok)readTickets++
  return response
}
const headers={'oai-authenticated-user-id':'fixture-id','oai-authenticated-user-email':owner}
const request=(path,options)=>viewer.fetch(new Request(path,options),venv)
async function observe(){
  const r=await request(origin+'/mcp',{method:'POST',headers:{...headers,'content-type':'application/json'},body:JSON.stringify({
    jsonrpc:'2.0',id:1,method:'tools/call',params:{name:profile.observer,arguments:{}}})})
  const result=(await r.json()).result
  assert(result)
  return result
}
function noImage(r){assert(r.isError);assert(!r.content.some(c=>c.type==='image'))}
const child=spawn(env.FIXTURE_BINARY,[origin+profile.pairingPath,url+'/exchange',pin,
  new URL('../Fixtures/synthetic-red-left.jpg',import.meta.url).pathname,
  new URL('../Fixtures/synthetic-blue-right.jpg',import.meta.url).pathname,callback],{stdio:['pipe','pipe','inherit']})
const exited=once(child,'exit'),lines=createInterface({input:child.stdout})[Symbol.asyncIterator]()
async function cmd(c){child.stdin.write(c+'\n');const line=await lines.next();assert(!line.done);return JSON.parse(line.value)}
async function waitFor(predicate, name){
  const end=performance.now()+4500
  do {const s=await cmd('status');if(predicate(s))return s;await delay(30)} while(performance.now()<end)
  throw Error('Timed out: '+name)
}
async function approve(){
  const p=await cmd('pair');assert.equal(p.code.length,6);assert.equal((await request(p.page)).status,401)
  assert((await (await request(p.page,{headers})).text()).includes(p.code))
  await cmd('inactive')
  const approved=await request(p.page,{method:'POST',headers:{...headers,origin,'content-type':'application/x-www-form-urlencoded'},body:''})
  assert.equal(approved.status,200)
  const page=await approved.text()
  const receipt=Array.from(page.matchAll(/href="([^"]+)"/g), match=>match[1])
    .find(url=>url.startsWith(callback+'#'))
  assert(receipt,'owner Approval must return the configured native callback')
  await cmd('foreground')
  await cmd(receipt);await waitFor(s=>s.approved,'signed owner callback')
}
async function readyLocal(){await cmd('preview');await cmd('red');await approve();noImage(await observe())}
async function start(){await cmd('start');return waitFor(s=>s.owned,'native Start and exclusive reservation')}
const watchdog=setTimeout(()=>{child.kill();server.closeAllConnections()},130000)
try{
  noImage(await observe())
  await cmd('permission');await waitFor(s=>s.pendingPermission,'explicit consent call')
  await cmd('permission');assert.equal((await cmd('status')).requests,1)
  await cmd('background');await cmd('grant');assert(!(await cmd('status')).code)
  await cmd('foreground');await waitFor(s=>s.consent==='granted','owner return without auto-pair')
  await cmd('background');await cmd('foreground');assert.equal((await cmd('status')).consent,'unconfirmed')
  for(const [answer,expected] of [['disconnected','reach the glasses'],['in-progress','already open'],['deny','did not grant']]){
    await cmd('permission');await waitFor(s=>s.pendingPermission,'request in flight')
    await cmd(answer); await waitFor(s=>s.consent==='unconfirmed'&&s.status.includes(expected),'permission outcome')
  }
  await cmd('permission');await waitFor(s=>s.pendingPermission,'cancelled request in flight')
  await cmd('tab');await cmd('grant');await waitFor(s=>!s.busy,'late callback drained')
  assert.equal((await cmd('status')).consent,'unconfirmed');assert.equal(count,0)
  console.log('PASS explicit consent, single flight, Meta handoff, errors, late grant, and zero pre-pair phone posts')

  // Cold flow: a real SDK grant is needed for pairing; the receipt itself starts no camera.
  await cmd('permission');await waitFor(s=>s.pendingPermission,'cold grant request')
  await cmd('grant');await waitFor(s=>s.consent==='granted','fresh SDK grant')
  await approve();const cold=await cmd('status');assert(!cold.preview && !cold.running && cold.connections===0)
  await cmd('start');await waitFor(s=>s.owned,'explicit cold Start')
  await cmd('device-ready');await waitFor(s=>s.preview,'fresh device session started')
  await cmd('red');await waitFor(s=>s.status.includes('Sharing is on'),'cold path fresh frame')
  assert.deepEqual(Buffer.from((await observe()).content.find(c=>c.type==='image').data,'base64'),red)
  await cmd('stop');await waitFor(s=>!s.approved&&!s.preview,'cold approval released')
  const baseline=await cmd('status');const previousReplies=ops.filter(op=>op==='reply').length
  console.log('PASS cold permission grant, separate pairing and Start, mock device connection and observer')
  await request(origin+'/vision/api/end-current',{method:'POST',headers:{...headers,origin,'content-type':'application/json'},body:'{}'})
  await cmd('preview');await cmd('red')
  await cmd('start');assert(!(await cmd('status')).owned)
  const p=await cmd('pair');assert(p.code);await cmd(callback+'#invalid')
  await waitFor(s=>!s.code&&!s.approved,'invalid receipt rejected')
  assert((await cmd('status')).preview);await approve();noImage(await observe())
  await cmd('freeze');await cmd('queue-frame')
  const first=await start();assert.equal(first.connections-baseline.connections,1);assert.equal(first.streams-baseline.streams,1)
  assert(!(await cmd('deliver-queued')).localFrame,'queued pre-Start callback discarded')
  const lease=await request(origin+'/vision/api/status',{method:'POST',headers:{...headers,origin,'content-type':'application/json'},body:'{}'})
  const state=await lease.json();assert(state.active);assert(state.expires>Date.now()&&state.expires-Date.now()<=60000)
  noImage(await observe());assert.equal(ops.filter(op=>op==='reply').length,previousReplies);assert((await cmd('status')).starting)
  // After the accessory stream produces its first frame, hold the authenticated internet leg.
  // A pre-camera heartbeat must never switch the companion to Sharing is on.
  heldHeartbeats=[]
  await waitFor(()=>heldHeartbeats.length>0,'pre-frame heartbeat sent')
  const beforeTransition=readTickets
  const transitionObservation=observe()
  await waitFor(()=>readTickets>beforeTransition,'reader waiting during accessory transition')
  await cmd('red')
  const waiting=await waitFor(s=>s.status.includes('Checking the private relay'),'first native frame without a new heartbeat')
  assert(waiting.localFrame && !waiting.accepted)
  heldHeartbeats.shift()()
  await waitFor(()=>heldHeartbeats.length>0,'next signed poll began after first frame')
  const stillWaiting=await cmd('status')
  assert(!stillWaiting.status.includes('Sharing is on') && !stillWaiting.accepted)
  assert.equal(ops.filter(op=>op==='reply').length,previousReplies,'no frame released by the pre-camera heartbeat')
  heldHeartbeats.shift()()
  heldHeartbeats=null
  await waitFor(s=>s.status.includes('Sharing is on'),'fresh authenticated post-frame heartbeat')
  const observed=await transitionObservation
  assert.deepEqual(Buffer.from(observed.content.find(c=>c.type==='image').data,'base64'),red)
  await waitFor(s=>s.accepted,'relay acknowledged the transition observation')
  let last=0
  for(const [color,expected] of [['red',red],['blue',blue]]){
    await cmd(color)
    const r=await observe();assert(!r.isError)
    const stamp=r.structuredContent.capturedAt;assert(stamp>last&&Date.now()-stamp<4000);last=stamp
    assert.deepEqual(Buffer.from(r.content.find(c=>c.type==='image').data,'base64'),expected)
    await waitFor(s=>s.accepted,'relay acknowledged ticket reply separately from successful MCP observation')
  }
  // Stop while an authorized reader is waiting for a new sample.
  await cmd('freeze');await cmd('queue-frame')
  const reads=readTickets;const outstanding=observe()
  await waitFor(()=>readTickets>reads,'observer ticket installed')
  const polls=ops.filter(op=>op==='pending').length
  await waitFor(()=>ops.filter(op=>op==='pending').length>polls,'phone polled outstanding request')
  await cmd('stop');await waitFor(s=>!s.preview&&!s.owned&&!s.approved,'Stop cleared device')
  assert(!(await cmd('deliver-queued')).localFrame,'late callback after Stop discarded')
  assert(!(await cmd('status')).accepted,'session acknowledgment cleared on Stop')
  noImage(await outstanding)
  noImage(await observe())
  console.log('PASS one original camera connection; signed owner approval, explicit Start, no pre-consent replay, red then blue images, Stop')

  // The relay receives Stop asynchronously. Wait for a confirmed empty mailbox before a new pairing.
  async function drained(){for(let i=0;i<80;i++){const r=await relayState();if(!r)return;await delay(50)}throw Error('Stop did not drain')}
  async function relayState(){const r=await request(origin+'/vision/api/status',{method:'POST',headers:{...headers,origin,'content-type':'application/json'},body:'{}'});return (await r.json()).active}
  await drained()
  await readyLocal();await cmd('replace');await cmd('start')
  await waitFor(s=>s.status.includes('approved local preview ended'),'changed stream refused');assert(!(await cmd('status')).owned)
  await cmd('tab');await drained()
  // Loss of internet during local preview, before Start, leaves the local stream owned by the preview.
  await readyLocal();online=false;const localOnly=await waitFor(s=>!s.approved && s.relay.includes('failed'),'offline before Start')
  assert(localOnly.preview && !localOnly.running && !localOnly.owned);online=true
  await cmd('tab')
  // A pre-Start arm can remain until its signed expiry if Stop never reaches the relay.
  // End that independent fixture via the legitimate owner control, never by editing mailbox data.
  await request(origin+'/vision/api/end-current',{method:'POST',headers:{...headers,origin,'content-type':'application/json'},body:'{}'})
  for(const event of ['lose-device','tab','background','offline']){
    await readyLocal();await start();await waitFor(s=>s.status.includes('Sharing is on'),'fresh heartbeat')
    if(event==='offline')online=false;else await cmd(event)
    const s=await waitFor(s=>!s.preview&&!s.owned&&!s.approved,event+' releases sharing')
    if(event==='offline'){assert(s.relay.includes('relay'));online=true}
    await cmd('foreground');assert(!(await cmd('status')).running)
    noImage(await observe())
    if(event!=='offline')await drained();else {await delay(7200);assert(!(await relayState()))}
  }
  const before=await cmd('status');await delay(450);const after=await cmd('status')
  assert.equal(after.streams,before.streams);assert(!after.running&&!after.preview)
  console.log('PASS replaced preview, tab departure, background, failed relay during accessory preview, reconnect without restart')
  // Also withhold the first post-frame heartbeat beyond the existing network deadline.
  await readyLocal();await cmd('freeze');await start()
  heldHeartbeats=[]
  await cmd('red');await waitFor(s=>s.status.includes('Checking the private relay') && heldHeartbeats.length>0,'authenticated post-frame heartbeat stalled')
  const limit=performance.now()+8500
  let cutoffState
  do {
    cutoffState=await cmd('status')
    assert(!cutoffState.status.includes('Sharing is on') && !cutoffState.accepted)
    if(!cutoffState.running)break
    await delay(100)
  } while(performance.now()<limit)
  assert(!cutoffState.running && !cutoffState.preview && !cutoffState.owned)
  for(const resume of heldHeartbeats)resume()
  heldHeartbeats=null
  await drained();noImage(await observe())
  console.log('PASS local stream survived simulated accessory transition; only a fresh authenticated heartbeat enabled sharing, bounded timeout failed closed')

  // Keep both legs healthy and run the production lease to expiry without an owner Stop.
  await readyLocal()
  await start()
  await waitFor(s=>s.status.includes('Sharing is on'),'final lease active')
  const leaseStatus=await request(origin+'/vision/api/status',{method:'POST',headers:{...headers,origin,'content-type':'application/json'},body:'{}'})
  const deadline=(await leaseStatus.json()).expires
  assert(deadline>Date.now() && deadline-Date.now()<=60000)
  await delay(Math.max(0,deadline-Date.now()-3000))
  assert((await cmd('status')).running,'the healthy lease persisted until near its cutoff')
  await waitFor(s=>!s.running&&!s.preview&&!s.approved,'lease stopped the local stream')
  noImage(await observe())
  console.log('PASS healthy 60-second lease expires, shuts down the original stream, and denies observation')
  await cmd('status');child.stdin.write('quit\n');await exited
}finally{clearTimeout(watchdog);child.stdin.end();if(child.exitCode===null)child.kill();server.closeAllConnections();server.close()}
