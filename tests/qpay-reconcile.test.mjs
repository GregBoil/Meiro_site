import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
import vm from 'node:vm';
const source=stripTypeScriptTypes(readFileSync(new URL('../supabase/functions/qpay-reconcile/index.ts',import.meta.url),'utf8').replace(/^import .*;\n/gm,''));
const secret='x'.repeat(32);
async function run({gateway={invoice_id:'invoice',paid:false,invoice_status:'EXPIRED'},age=180000,paymentStatus="pending",busy=false,http=200,authorized=true,queues}={}){
 let handler;const calls=[],actions=[],writes=[];
 const db={rpc:async(n,a)=>{if(n==='meiro_qpay_claim_operation')return {data:!busy};if(n==='meiro_qpay_record_late_payment'){actions.push('late_payment');return {data:true}}if(n==='meiro_finish_qpay_order'){actions.push(a.p_action);return {data:a.p_action}}return {data:true}},from(){let category;const q={select(){return q},eq(k,v){if(k==='status')category=v;return q},gt(){return q},or(){return q},not(){return q},order(){return q},limit:async()=>({data:(queues?queues[category]??[]:category===paymentStatus?['order']:[]).map(order_id=>({order_id,invoice_id:'invoice',status:category,expires_at:new Date(Date.now()-age).toISOString()}))}),update(v){writes.push(v);return q},then(resolve){resolve({error:null})}};return q}};
 vm.runInNewContext(source,{Deno:{serve:f=>handler=f,env:{get:k=>k==='QPAY_CRON_SECRET'?secret:k}},supabaseApiKey:kind=>kind==="publishable"?"anon":"sb_secret_mock",supabaseApiFetch:()=>{},createClient:()=>db,Response,Request,AbortSignal,crypto,console,fetch:async(url,o)=>{calls.push(o.method);return Response.json(gateway,{status:http})}});
 const res=await handler(new Request('https://test.invalid',{method:'POST',headers:{'x-cron-secret':authorized?secret:'wrong'}}));
 return {status:res.status,body:await res.json(),calls,actions,writes};
}
test('unattended paid invoice finalized even after deadline',async()=>{const r=await run({gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['paid']);assert.deepEqual(r.calls,['POST']);});
test('explicit expiry after grace releases reservation',async()=>{const r=await run();assert.deepEqual(r.actions,['expired']);assert.deepEqual(r.calls,['POST']);});
test('expiry during grace retains reservation',async()=>{const r=await run({age:30000});assert.deepEqual(r.actions,[]);});
test('open unpaid invoice after grace is locally expired',async()=>{const r=await run({gateway:{invoice_id:'invoice',paid:false,invoice_status:'OPEN'}});assert.deepEqual(r.actions,['expired']);});
test('late payment creates incident without finalizing stock',async()=>{const r=await run({paymentStatus:'expired',gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['late_payment']);});
test('expired unpaid invoice does not release twice',async()=>{const r=await run({paymentStatus:'expired'});assert.deepEqual(r.actions,[]);});
test('404 does not release reservation',async()=>{const r=await run({http:404});assert.deepEqual(r.actions,[]);assert.equal(r.body.failed,1);assert.ok(r.writes.some(x=>x.reconciliation_reason==='natural_expiry_check_failed'));});
test('wrong invoice never finalized',async()=>{const r=await run({gateway:{invoice_id:'other',paid:true}});assert.deepEqual(r.actions,[]);});
test('busy lease prevents bank request',async()=>{const r=await run({busy:true});assert.deepEqual(r.calls,[]);});
test('unauthorized cron cannot call bank',async()=>{const r=await run({authorized:false});assert.equal(r.status,401);assert.deepEqual(r.calls,[]);});

test('active and expired queues each receive a slot',async()=>{const r=await run({queues:{pending:['a','b'],expired:['c','d']},gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['paid','late_payment']);assert.equal(r.body.checked,2)});
test('active queue uses spare capacity',async()=>{const r=await run({queues:{pending:['a','b']},gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['paid','paid']);assert.equal(r.body.checked,2)});
test('expired queue uses spare capacity',async()=>{const r=await run({queues:{expired:['a','b']},gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['late_payment','late_payment']);assert.equal(r.body.checked,2)});
