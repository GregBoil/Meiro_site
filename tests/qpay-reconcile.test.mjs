import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {stripTypeScriptTypes} from 'node:module';
import vm from 'node:vm';
const source=stripTypeScriptTypes(readFileSync(new URL('../supabase/functions/qpay-reconcile/index.ts',import.meta.url),'utf8').replace(/^import .*;\n/,''));
const secret='x'.repeat(32);
async function run({gateway={invoice_id:'invoice',paid:false,invoice_status:'EXPIRED'},age=120000,busy=false,http=200,authorized=true}={}){
 let handler;const calls=[],actions=[],writes=[];
 const db={rpc:async(n,a)=>{if(n==='meiro_qpay_claim_operation')return {data:!busy};if(n==='meiro_finish_qpay_order'){actions.push(a.p_action);return {data:a.p_action}}return {data:true}},from(){const q={select(){return q},eq(){return q},not(){return q},order(){return q},limit:async()=>({data:[{order_id:'order',invoice_id:'invoice',expires_at:new Date(Date.now()-age).toISOString()}]}),update(v){writes.push(v);return q},then(resolve){resolve({error:null})}};return q}};
 vm.runInNewContext(source,{Deno:{serve:f=>handler=f,env:{get:k=>k==='QPAY_CRON_SECRET'?secret:k}},createClient:()=>db,Response,Request,AbortSignal,crypto,fetch:async(url,o)=>{calls.push(o.method);return Response.json(gateway,{status:http})}});
 const res=await handler(new Request('https://test.invalid',{method:'POST',headers:{'x-cron-secret':authorized?secret:'wrong'}}));
 return {status:res.status,body:await res.json(),calls,actions,writes};
}
test('unattended paid invoice finalized even after deadline',async()=>{const r=await run({gateway:{invoice_id:'invoice',paid:true}});assert.deepEqual(r.actions,['paid']);assert.deepEqual(r.calls,['POST']);});
test('explicit expiry after grace releases reservation',async()=>{const r=await run();assert.deepEqual(r.actions,['expired']);assert.deepEqual(r.calls,['POST']);});
test('expiry during grace retains reservation',async()=>{const r=await run({age:30000});assert.deepEqual(r.actions,[]);});
test('open invoice after deadline flagged, not released',async()=>{const r=await run({gateway:{invoice_id:'invoice',paid:false,invoice_status:'OPEN'}});assert.deepEqual(r.actions,[]);assert.ok(r.writes.some(x=>x.reconciliation_reason==='natural_expiry_unconfirmed'));});
test('404 does not release reservation',async()=>{const r=await run({http:404});assert.deepEqual(r.actions,[]);assert.equal(r.body.failed,1);assert.ok(r.writes.some(x=>x.reconciliation_reason==='natural_expiry_check_failed'));});
test('wrong invoice never finalized',async()=>{const r=await run({gateway:{invoice_id:'other',paid:true}});assert.deepEqual(r.actions,[]);});
test('busy lease prevents bank request',async()=>{const r=await run({busy:true});assert.deepEqual(r.calls,[]);});
test('unauthorized cron cannot call bank',async()=>{const r=await run({authorized:false});assert.equal(r.status,401);assert.deepEqual(r.calls,[]);});
