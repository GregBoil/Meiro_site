import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {stripTypeScriptTypes} from 'node:module';
const source=stripTypeScriptTypes(readFileSync(new URL('../supabase/functions/qpay-admin-cancel/index.ts',import.meta.url),'utf8').replace(/^import .*;\n/,''));
const id='00000000-0000-4000-8000-000000000001';
async function simulate(replies,{busy=false,denied=false,auditFail=false,logFail=false,intentFail=false,markerFail=false}={}){
 let handler;const calls=[],finished=[],logs=[];
 const db={auth:{getUser:async()=>({data:{user:{id}}})},rpc:async(name,args)=>{if(name==='meiro_qpay_claim_operation')return {data:!busy};if(name==='meiro_finish_qpay_order'){finished.push(args.p_action);return {data:args.p_action}}return {data:true}},from(table){return {select(){return this},eq(){return this},async maybeSingle(){return {data:table==='orders'?{status:'pending_payment',payment_provider:'qpay'}:{invoice_id:'invoice',status:'pending'}}},async insert(row){logs.push(row);return {error:auditFail}},update(row){logs.push(row);return {eq:async()=>({error:(table==='qpay_admin_audit'&&logFail)||(row.reconciliation_reason==='bank_cancel_requested'&&intentFail)||(row.reconciliation_reason==='bank_cancel_confirmed_pending_final_check'&&markerFail)})}}}}};
 const caller={rpc:async()=>({data:denied?null:[],error:denied})};
 vm.runInNewContext(source,{Deno:{serve:f=>handler=f,env:{get:k=>k}},createClient:(_url,key)=>key==='SUPABASE_ANON_KEY'?caller:db,Response,Request,AbortSignal,crypto,fetch:async(_url,opts)=>{calls.push(opts.method);const next=replies.shift();if(next instanceof Error)throw next;return Response.json(next??{}, {status:next?200:503})}});
 const response=await handler(new Request('https://test.invalid',{method:'POST',headers:{Authorization:'Bearer fake'},body:JSON.stringify({order_id:id})}));
 return {status:response.status,body:await response.json(),calls,finished,logs};
}
const unpaid={invoice_id:'invoice',paid:false},paid={invoice_id:'invoice',paid:true},cancelled={invoice_id:'invoice',cancelled:true};
for(const [name,replies,options,status,actions,methods] of [
 ['unpaid cancelled',[unpaid,cancelled,unpaid],{},200,['cancelled'],['POST','DELETE','POST']],
 ['already paid',[paid],{},200,['paid'],['POST']],
 ['paid during cancellation',[unpaid,cancelled,paid],{},200,['paid'],['POST','DELETE','POST']],
 ['network failure',[new Error('offline')],{},503,[],['POST']],
 ['post-delete unavailable',[unpaid,cancelled],{},503,[],['POST','DELETE','POST']],
 ['wrong invoice',[{invoice_id:'other',paid:true}],{},503,[],['POST']],
 ['busy lease',[],{busy:true},503,[],[]],
 ['denied',[],{denied:true},403,[],[]],
 ['audit insert failure',[],{auditFail:true},503,[],[]],
 ['audit completion failure',[paid],{logFail:true},503,['paid'],['POST']]
])test(name,async()=>{const r=await simulate([...replies],options);assert.equal(r.status,status);assert.deepEqual(r.finished,actions);assert.deepEqual(r.calls,methods);if(!options.denied)assert.equal(r.logs[0].action,'cancel');});

test('DELETE timeout leaves cancellation intent and never releases stock',async()=>{const r=await simulate([unpaid,new Error('timeout')]);assert.equal(r.status,503);assert.deepEqual(r.finished,[]);assert.ok(r.logs.some(x=>x.reconciliation_reason==='bank_cancel_requested'));});
test('intent write failure prevents DELETE',async()=>{const r=await simulate([unpaid],{intentFail:true});assert.equal(r.status,503);assert.deepEqual(r.calls,['POST']);assert.deepEqual(r.finished,[]);});
test('confirmation marker failure prevents finalization',async()=>{const r=await simulate([unpaid,cancelled],{markerFail:true});assert.equal(r.status,503);assert.deepEqual(r.calls,['POST','DELETE']);assert.deepEqual(r.finished,[]);});
