import {createClient} from "npm:@supabase/supabase-js@2.49.4";
Deno.serve(async req=>{
const headers={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization,apikey,content-type,x-client-info","Access-Control-Allow-Methods":"POST,OPTIONS","Cache-Control":"no-store"};
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers});
if(req.method==="OPTIONS")return new Response(null,{headers});
if(req.method!=="POST")return reply({error:"method_not_allowed"},405);
const token=req.headers.get("Authorization")?.match(/^Bearer (.+)$/i)?.[1];
if(!token)return reply({error:"unauthorized"},401);
const db=createClient(Deno.env.get("SUPABASE_URL")!,Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,{auth:{persistSession:false}});
const budgetFetch=async(input:string|URL,init:RequestInit)=>{const {data,error}=await db.rpc("meiro_qpay_take_request_slot");if(error||data!==true)throw new Error("QPay request budget exhausted");return fetch(input,init);};
const {data:{user},error:ae}=await db.auth.getUser(token);
if(ae||!user)return reply({error:"unauthorized"},401);
let id;try{id=(await req.json()).order_id}catch{return reply({error:"invalid_json"},400)}
if(typeof id!=="string"||!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))return reply({error:"invalid_order"},400);
const caller=createClient(Deno.env.get("SUPABASE_URL")!,Deno.env.get("SUPABASE_ANON_KEY")!,{global:{headers:{Authorization:"Bearer "+token}},auth:{persistSession:false}});
const {data:allowed,error:allowedError}=await caller.rpc("meiro_admin_qpay_list",{p_offset:0,p_status:null,p_search:id});
if(allowedError||!Array.isArray(allowed))return reply({error:"forbidden"},403);
const auditId=crypto.randomUUID();
const {error:auditError}=await db.from("qpay_admin_audit").insert({id:auditId,actor_id:user.id,order_id:id,action:"cancel"});
if(auditError)return reply({error:"audit_unavailable"},503);
const run=async()=>{ 
const {data:o,error:oe}=await db.from("orders").select("status,payment_provider").eq("id",id).maybeSingle();
if(oe)return reply({error:"database_error"},500);
if(!o||o.payment_provider!=="qpay")return reply({error:"not_found"},404);
if(o.status!=="pending_payment")return reply({order_status:o.status});
const {data:p,error:pe}=await db.from("qpay_payments").select("invoice_id,status").eq("order_id",id).maybeSingle();
if(pe||!p?.invoice_id||p.status!=="pending")return reply({error:"reconciliation_required"},409);
const key=Deno.env.get("QPAY_API_KEY");if(!key)return reply({error:"configuration_missing"},503);
const url="https://api.sutainbuyant.com/api/v1/qpay-gateway/invoices/"+encodeURIComponent(p.invoice_id);
const call=async(method:string,suffix="")=>{const r=await budgetFetch(url+suffix,{method,headers:{Authorization:"Bearer "+key,Accept:"application/json"},redirect:"error",signal:AbortSignal.timeout(7000)});if(!r.ok)throw Error("gateway");const b=await r.json();if(b.invoice_id!==p.invoice_id)throw Error("invoice mismatch");return b;};
const finish=async(action:string)=>{const {data,error}=await db.rpc("meiro_finish_qpay_order",{p_order:id,p_invoice:p.invoice_id,p_action:action});return error?reply({error:"finalization_failed"},503):reply({order_status:data});};
const lease=crypto.randomUUID();
const {data:claimed,error:leaseError}=await db.rpc("meiro_qpay_claim_operation",{p_order:id,p_token:lease});
if(leaseError||!claimed)return reply({error:"verification_busy"},503);
try{
const before=await call("POST","/check");
if(before.paid===true)return await finish("paid");
if(before.paid!==false)return reply({error:"invalid_gateway_response"},502);
const {error:intentError}=await db.from("qpay_payments").update({reconciliation_reason:"bank_cancel_requested",reconciliation_since:new Date().toISOString()}).eq("order_id",id);
if(intentError)throw intentError;
const cancelled=await call("DELETE");
if(cancelled.cancelled!==true)return reply({error:"cancellation_unconfirmed"},503);
const {error:markerError}=await db.from("qpay_payments").update({reconciliation_reason:"bank_cancel_confirmed_pending_final_check",reconciliation_since:new Date().toISOString()}).eq("order_id",id);
if(markerError)throw markerError;
const after=await call("POST","/check");
if(after.paid===true)return await finish("paid");
if(after.paid!==false)return reply({error:"reconciliation_required"},503);
return await finish("cancelled");
}catch{return reply({error:"reconciliation_required"},503)}finally{await db.rpc("meiro_qpay_release_operation",{p_order:id,p_token:lease});}
};
let response:Response;
try{response=await run();}catch{response=reply({error:"operation_failed"},503);}
const body=await response.clone().json();
const {error:logError}=await db.from("qpay_admin_audit").update({completed_at:new Date().toISOString(),http_status:response.status,outcome:body.error??body.order_status??"completed"}).eq("id",auditId);
if(logError)return reply({error:"audit_completion_failed_refresh_status"},503);
return response;
});