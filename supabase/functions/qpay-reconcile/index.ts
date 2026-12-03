import {createClient} from "npm:@supabase/supabase-js@2.49.4";
import {supabaseApiKey,supabaseApiFetch} from "../_shared/supabase-keys.ts";
Deno.serve(async req=>{
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers:{"Cache-Control":"no-store"}});
if(req.method!=="POST")return reply({},405);
const secret=Deno.env.get("QPAY_CRON_SECRET");
if(!secret||secret.length<32||req.headers.get("x-cron-secret")!==secret)return reply({},401);
const key=Deno.env.get("QPAY_API_KEY");if(!key)return reply({},503);
const db=createClient(Deno.env.get("SUPABASE_URL")!,supabaseApiKey("secret"),{global:{fetch:supabaseApiFetch},auth:{persistSession:false}});
const budgetFetch=async(input:string|URL,init:RequestInit)=>{const {data,error}=await db.rpc("meiro_qpay_take_request_slot");if(error||data!==true)throw new Error("QPay request budget exhausted");return fetch(input,init);};
// Reserve one slot per category; unused capacity is available to the other.
const cutoff=new Date(Date.now()-86400000).toISOString();
const selectQueue=(status:string)=>{
 let q=db.from("qpay_payments").select("order_id,invoice_id,expires_at,reconciliation_since,status").eq("status",status).not("invoice_id","is",null);
 if(status==="expired")q=q.gt("expires_at",cutoff).or("reconciliation_reason.is.null,and(reconciliation_reason.neq.late_payment_confirmed,reconciliation_reason.neq.late_payment_refunded)");
 return q.order("last_checked_at",{ascending:true,nullsFirst:true}).order("order_id",{ascending:true}).limit(2);
};
const [active,late]=await Promise.all([selectQueue("pending"),selectQueue("expired")]);
if(active.error||late.error)return reply({error:"database_error"},500);
const a=active.data??[],b=late.data??[];
const rows=[...a.slice(0,1),...b.slice(0,1),...a.slice(1),...b.slice(1)].slice(0,2);
let paid=0,expired=0,failed=0;
for(const p of rows??[]){
const lease=crypto.randomUUID();
const {data:claimed,error:leaseError}=await db.rpc("meiro_qpay_claim_operation",{p_order:p.order_id,p_token:lease});
if(leaseError||!claimed){failed++;continue;}
try{
const {error:e}=await db.from("qpay_payments").update({last_checked_at:new Date().toISOString()}).eq("order_id",p.order_id);if(e)throw e;
const url="https://api.sutainbuyant.com/api/v1/qpay-gateway/invoices/"+encodeURIComponent(p.invoice_id);
const call=async(method:string,suffix="")=>{const r=await budgetFetch(url+suffix,{method,headers:{Authorization:"Bearer "+key,Accept:"application/json"},redirect:"error",signal:AbortSignal.timeout(5000)});if(!r.ok)throw Error("gateway");const b=await r.json();if(b.invoice_id!==p.invoice_id)throw Error("invoice mismatch");return b;};
let result=await call("POST","/check");
if(result.paid!==true&&result.paid!==false)throw Error("invalid check");
if(p.status==="expired"){if(result.paid){const {data,error}=await db.rpc("meiro_qpay_record_late_payment",{p_order:p.order_id,p_invoice:p.invoice_id});if(error||!data)throw Error("late payment marker failed");}continue;}
let action=result.paid?"paid":null;
if(!action&&p.expires_at&&Date.parse(p.expires_at)+120000<=Date.now()){
const bankStatus=typeof result.invoice_status==="string"&&/^[A-Za-z0-9_-]{1,32}$/.test(result.invoice_status)?result.invoice_status:"missing_or_unrecognized";
console.info("QPay expiry diagnostic",JSON.stringify({order_id:p.order_id,paid:result.paid,invoice_status:bankStatus}));
// Local expiry policy: successful unpaid check after grace; bank status is not authoritative.
action="expired";
}
if(action){const {data,error}=await db.rpc("meiro_finish_qpay_order",{p_order:p.order_id,p_invoice:p.invoice_id,p_action:action});if(error)throw error;if(data==="paid")paid++;if(data==="expired")expired++;}
}catch{failed++;if(p.expires_at&&Date.parse(p.expires_at)+120000<=Date.now()){const {error:markerError}=await db.from("qpay_payments").update({reconciliation_reason:"natural_expiry_check_failed",reconciliation_since:p.reconciliation_since??new Date().toISOString()}).eq("order_id",p.order_id).eq("status","pending");if(markerError)console.error("QPay incident marker failed",p.order_id);}}finally{await db.rpc("meiro_qpay_release_operation",{p_order:p.order_id,p_token:lease});}
}
return reply({checked:rows?.length??0,paid,expired,failed});
});