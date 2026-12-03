import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
import {createHmac} from 'node:crypto';
import vm from 'node:vm';
const id='00000000-0000-4000-8000-000000000001';
const requestBodySource = stripTypeScriptTypes(readFileSync(
 new URL('../supabase/functions/_shared/request-body.ts',import.meta.url),'utf8',
).replace(/^export /gm,''));
const qpayLinksSource = stripTypeScriptTypes(readFileSync(
 new URL('../supabase/functions/_shared/qpay-links.ts',import.meta.url),'utf8',
).replace(/^export /gm,''));
async function run(name,opt={}){
 const calls=[],finished=[],writes=[],late=[];let handler;
 const env={SUPABASE_URL:'https://test.invalid',SUPABASE_ANON_KEY:'anon',QPAY_ENABLE_REAL_INVOICES:opt.disabled?'false':'true',QPAY_TEST_USER_ID:id,QPAY_CALLBACK_URL:'https://test.invalid/callback'};
 const payment={invoice_id:'invoice',status:opt.status??'pending',amount_mnt:100,reconciliation_reason:opt.reason};
 const db={auth:{getUser:async()=>({data:{user:{id:opt.otherUser?'other':id}}})},rpc:async(n,a)=>{if(n==='meiro_create_qpay_order')return {data:id};if(n==='meiro_qpay_claim_invoice')return {data:!opt.duplicate&&!opt.awaitingApproval&&!opt.rejected&&(!opt.approved||a.p_resume)};if(n==='meiro_qpay_claim_operation')return {data:!opt.busy};if(n==='meiro_qpay_take_request_slot')return {data:!opt.budget};if(n==='meiro_qpay_record_late_payment'){late.push(a);return {data:!opt.lateFail}}if(n==='meiro_finish_qpay_order'){finished.push(a.p_action);return {data:'paid'}}return {data:true}},from(table){let update;const q={select(){return q},eq(){return q},is(){return q},update(v){update=v;writes.push(v);return q},insert:async()=>({error:false}),then(resolve){resolve({error:false})},async maybeSingle(){if(table==='orders')return {data:opt.wrongOwner?null:{status:opt.awaitingApproval?'pending_approval':opt.rejected?'cancelled':'pending_payment',manufacturing_lead_days:opt.approved?12:null,payment_provider:'qpay'}};if(update?.invoice_requested_at)return {data:opt.duplicate?null:payment};return {data:payment}},async single(){return {data:{...payment,...update},error:opt.saveFail}}};return q}};
 const caller={rpc:async n=>({data:opt.denied?null:n==='meiro_is_admin_account'?true:[],error:opt.denied})};
 const source=stripTypeScriptTypes(readFileSync(new URL('../supabase/functions/'+name+'/index.ts',import.meta.url),'utf8').replace(/^import .*;\n/gm,''));
 vm.runInNewContext(requestBodySource+"\n"+qpayLinksSource+"\n"+source,{Deno:{serve:f=>handler=f,env:{get:k=>env[k]??k}},supabaseApiKey:kind=>kind==="publishable"?"anon":"sb_secret_mock",supabaseApiFetch:()=>{},createClient:(_,k)=>k==='anon'?caller:db,Response,Request,URL,TextEncoder,TextDecoder,Uint8Array,AbortSignal,crypto,fetch:async(url,opts)=>{calls.push({url,method:opts.method,body:opts.body});if(opt.network)throw Error('offline');return Response.json(opt.sequence?.[calls.length-1]??opt.gateway??{invoice_id:'invoice',paid:true,id:'new-invoice'},{status:opt.http??200})}});
 let body=JSON.stringify(name==='qpay-create-invoice'&&!opt.resume?{checkout_key:id,items:[],address:{}}:{order_id:id}),headers={Authorization:'Bearer fake'};
 if(opt.oversize)body+=' '.repeat(65536);
 if(name==='qpay-callback'){const ts=String(Math.floor(Date.now()/1000)-(opt.stale?600:0));headers={'X-QpayGateway-Timestamp':ts,'X-QpayGateway-Signature':opt.badSignature?'0'.repeat(64):createHmac('sha256','QPAY_CALLBACK_SECRET').update(ts+'.'+body).digest('hex')};if(opt.tampered)body+=' ';}
 const res=await handler(new Request('https://test.invalid/'+id,{method:'POST',headers,body}));
 return {status:res.status,result:await res.json().catch(()=>null),calls,finished,writes,late};
}
for(const [label,opt,status,paid,calls] of [
 ['paid',{},200,true,1],['unpaid',{gateway:{invoice_id:'invoice',paid:false}},200,false,1],['wrong invoice',{gateway:{invoice_id:'other',paid:true}},502,false,1],['network',{network:true},503,false,1],['denied',{denied:true},403,false,0],['busy',{busy:true},503,false,0],['budget exhausted',{budget:true},503,false,0]
])test('admin verification '+label,async()=>{const r=await run('qpay-admin-status',opt);assert.equal(r.status,status);assert.equal(r.calls.length,calls);assert.deepEqual(r.finished,paid?['paid']:[])});
for(const [label,opt,status,paid,calls] of [
 ['valid',{},200,true,1],['bad signature',{badSignature:true},401,false,0],['tampered body',{tampered:true},401,false,0],['stale',{stale:true},401,false,0],['unpaid',{gateway:{invoice_id:'invoice',paid:false}},200,false,1],['wrong invoice',{gateway:{invoice_id:'other',paid:true}},502,false,1],['network',{network:true},503,false,1],['busy',{busy:true},503,false,0]
])test('callback '+label,async()=>{const r=await run('qpay-callback',opt);assert.equal(r.status,status);assert.equal(r.calls.length,calls);assert.deepEqual(r.finished,paid?['paid']:[])});
for(const [label,opt,status,calls] of [
 ['created',{},200,1],['disabled',{disabled:true},503,0],['wrong user',{otherUser:true},403,0],['duplicate claim',{duplicate:true},200,0],['network',{network:true},502,2],['missing invoice id',{gateway:{}},502,2],['retry succeeds',{sequence:[{}, {id:'new-invoice'}]},200,2],['definitive rejection',{http:422,gateway:{}},502,1],['save failed',{saveFail:true},500,1]
])test('creation '+label,async()=>{const r=await run('qpay-create-invoice',opt);assert.equal(r.status,status);assert.equal(r.calls.length,calls);if(calls){const b=JSON.parse(r.calls[0].body);assert.equal(b.amount,100);assert.equal(b.description,'MEIRO-'+id)}if(status===502)assert.ok(r.writes.some(w=>w.status==='unknown'));if(opt.saveFail)assert.ok(r.writes.some(w=>w.status==='unknown'&&w.invoice_id==='new-invoice'));});

test('duplicate signed callback for paid invoice succeeds without bank call or lease',async()=>{const r=await run('qpay-callback',{status:'paid',busy:true});assert.equal(r.status,200);assert.equal(r.calls.length,0);assert.deepEqual(r.finished,[]);});

for(const [label,opt,status,calls,late] of [
['expired paid',{status:'expired'},200,1,1],
['expired unpaid',{status:'expired',gateway:{invoice_id:'invoice',paid:false}},200,1,0],
['expired wrong invoice',{status:'expired',gateway:{invoice_id:'other',paid:true}},502,1,0],
['late incident write failed',{status:'expired',lateFail:true},503,1,1],
['duplicate late incident',{status:'expired',reason:'late_payment_confirmed',busy:true},200,0,0]
])test('callback '+label,async()=>{const r=await run('qpay-callback',opt);assert.equal(r.status,status);assert.equal(r.calls.length,calls);assert.equal(r.late.length,late);assert.deepEqual(r.finished,[]);if(late){assert.equal(r.late[0].p_order,id);assert.equal(r.late[0].p_invoice,'invoice')}});

test('manufacturing decisions gate gateway calls and resume requires ownership', async () => {
  for (const [options, orderStatus] of [
    [{awaitingApproval:true}, 'pending_approval'],
    [{rejected:true,resume:true}, 'cancelled'],
    [{approved:true}, 'pending_payment'],
  ]) {
    const result = await run('qpay-create-invoice', options);
    assert.equal(result.status, 200);
    assert.equal(result.result.order_status, orderStatus);
    assert.equal(result.calls.length, 0);
  }
  const denied = await run('qpay-create-invoice', {resume:true,approved:true,wrongOwner:true});
  assert.equal(denied.status, 404);
  assert.equal(denied.calls.length, 0);
  const resumed = await run('qpay-create-invoice', {resume:true,approved:true});
  assert.equal(resumed.status, 200);
  assert.equal(resumed.result.manufacturing_lead_days, 12);
  assert.equal(resumed.calls.length, 1);
});

test('customer can read a pending manufacturing decision without a gateway call', async () => {
  const result = await run('qpay-order-status', {awaitingApproval:true,status:'creating'});
  assert.equal(result.status, 200);
  assert.equal(result.result.order_status, 'pending_approval');
  assert.equal(result.calls.length, 0);
});

test('QPay rejects oversized streamed bodies before calling the gateway',async()=>{
 for(const name of ['qpay-create-invoice','qpay-order-status','qpay-admin-status','qpay-callback']){
  const result=await run(name,{oversize:true});
  assert.equal(result.status,413,name);
  assert.equal(result.calls.length,0,name);
 }
});

test('invoice stores validated banking app links and trusted QPay origins only', async()=>{
 const result=await run('qpay-create-invoice',{gateway:{
  id:'new-invoice',qPay_shortUrl:'https://qpay.mn.evil.invalid/invoice',
  urls:[
   {name:'Khan Bank',link:'khanbank://payment',logo:'https://s3.qpay.mn/logos/khan.png'},
   {name:'Unknown',link:'example://payment'},
   {name:'Untrusted',link:'https://example.invalid/payment'},
   {name:'QPay',link:'https://qpay.mn/payment',logo:'https://example.invalid/logo.png'},
  ],
 }});
 const write=result.writes.find(x=>x.status==='pending');
 assert.equal(write.payment_url,null);
 assert.deepEqual(JSON.parse(JSON.stringify(write.bank_links)),[
  {name:'Khan Bank',link:'khanbank://payment',logo:'https://s3.qpay.mn/logos/khan.png'},
  {name:'QPay',link:'https://qpay.mn/payment'},
 ]);
});
