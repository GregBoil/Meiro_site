import {createClient} from "npm:@supabase/supabase-js@2.49.4";
import {supabaseApiKey,supabaseApiFetch} from "../_shared/supabase-keys.ts";
import {QPayBodyTooLarge,readQPayJson} from "../_shared/request-body.ts";
Deno.serve(async req=>{
const headers={"Content-Type":"application/json","Cache-Control":"no-store","Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization,apikey,content-type,x-client-info","Access-Control-Allow-Methods":"POST,OPTIONS"};
if(req.method==="OPTIONS")return new Response(null,{headers});
const reply=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers});
if(req.method!=="POST")return reply({error:"method_not_allowed"},405);
const token=req.headers.get("Authorization")?.match(/^Bearer (.+)$/i)?.[1];
if(!token)return reply({error:"unauthorized"},401);
const db=createClient(Deno.env.get("SUPABASE_URL")!,supabaseApiKey("secret"),{global:{fetch:supabaseApiFetch},auth:{persistSession:false}});
const budgetFetch=async(input:string|URL,init:RequestInit)=>{const {data,error}=await db.rpc("meiro_qpay_take_request_slot");if(error||data!==true)throw new Error("QPay request budget exhausted");return fetch(input,init);};
const {data:{user},error:authError}=await db.auth.getUser(token);
if(authError||!user)return reply({error:"unauthorized"},401);
let body;try{body=await readQPayJson(req)}catch(error){if(error instanceof QPayBodyTooLarge)return reply({error:"body_too_large"},413);return reply({error:"invalid_json"},400)}
const id=body?.order_id;
if(typeof id!=="string"||!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))return reply({error:"invalid_order"},400);
const caller=createClient(Deno.env.get("SUPABASE_URL")!,supabaseApiKey("publishable"),{global:{fetch:supabaseApiFetch,headers:{Authorization:"Bearer "+token}},auth:{persistSession:false}});
const {data:admin,error:adminError}=await caller.rpc("meiro_is_admin_account");
const {data:allowed,error:allowedError}=await caller.rpc("meiro_admin_qpay_list",{p_offset:0,p_status:null,p_search:id});
if(adminError||admin!==true||allowedError||!Array.isArray(allowed))return reply({error:"forbidden"},403);
const auditId=crypto.randomUUID();
const {error:auditError}=await db.from("qpay_admin_audit").insert({id:auditId,actor_id:user.id,order_id:id,action:"verify"});
if(auditError)return reply({error:"audit_unavailable"},503);
const run=async()=>{ 
const {data:order,error:oe}=await db.from("orders").select("id,status,payment_provider").eq("id",id).maybeSingle();
if(oe)return reply({error:"database_error"},500);
if(!order||order.payment_provider!=="qpay")return reply({error:"not_found"},404);
const {data:payment,error:pe}=await db.from("qpay_payments").select("invoice_id,amount_mnt,status,qr_image,payment_url,expires_at,bank_links").eq("order_id",id).maybeSingle();
if(pe)return reply({error:"database_error"},500);
if(!payment)return reply({error:"not_found"},404);
if(order.status==="pending_payment" && payment.invoice_id && payment.status==="pending"){
const key=Deno.env.get("QPAY_API_KEY");
if(!key)return reply({error:"configuration_missing"},503);
const lease=crypto.randomUUID();
const {data:claimed,error:leaseError}=await db.rpc("meiro_qpay_claim_operation",{p_order:id,p_token:lease});
if(leaseError||!claimed)return reply({error:"verification_busy"},503);
try{
const response=await budgetFetch("https://api.sutainbuyant.com/api/v1/qpay-gateway/invoices/"+encodeURIComponent(payment.invoice_id)+"/check",{method:"POST",headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(7000),redirect:"error"});
if(!response.ok)return reply({error:"verification_unavailable"},503);
const result=await response.json();
if(result.invoice_id!==payment.invoice_id||typeof result.paid!=="boolean")return reply({error:"invalid_gateway_response"},502);
if(result.paid===true){
const {data:status,error}=await db.rpc("meiro_finish_qpay_order",{p_order:id,p_invoice:payment.invoice_id,p_action:"paid"});
if(error)return reply({error:"finalization_failed"},500);
return reply({order_status:status,payment:{...payment,status:status==="paid"?"paid":payment.status}});
}
}catch{return reply({error:"verification_unavailable"},503);}finally{await db.rpc("meiro_qpay_release_operation",{p_order:id,p_token:lease});}
}
return reply({order_status:order.status,payment});
};
let response:Response;
try{response=await run();}catch{response=reply({error:"operation_failed"},503);}
const auditResult=await response.clone().json();
const {error:logError}=await db.from("qpay_admin_audit").update({completed_at:new Date().toISOString(),http_status:response.status,outcome:auditResult.error??auditResult.order_status??"completed"}).eq("id",auditId);
if(logError)return reply({error:"audit_completion_failed_refresh_status"},503);
return response;
});