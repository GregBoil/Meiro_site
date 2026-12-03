import {createClient} from "npm:@supabase/supabase-js@2.49.4";
import {supabaseApiKey,supabaseApiFetch} from "../_shared/supabase-keys.ts";
import {QPayBodyTooLarge,readQPayJson} from "../_shared/request-body.ts";
import {safeBankLink,safeBankLogo,safeQPayWebLink} from "../_shared/qpay-links.ts";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization,apikey,content-type,x-client-info","Access-Control-Allow-Methods":"POST,OPTIONS","Cache-Control":"no-store"};
Deno.serve(async req=>{
const reply=(body:unknown,status=200)=>Response.json(body,{status,headers:cors});
if(req.method==="OPTIONS")return new Response(null,{headers:cors});
if(req.method!=="POST")return reply({error:"method_not_allowed"},405);
if(Deno.env.get("QPAY_ENABLE_REAL_INVOICES")!=="true")return reply({error:"real_invoices_disabled"},503);
const db=createClient(Deno.env.get("SUPABASE_URL")!,supabaseApiKey("secret"),{global:{fetch:supabaseApiFetch},auth:{persistSession:false}});
const budgetFetch=async(input:string|URL,init:RequestInit)=>{const {data,error}=await db.rpc("meiro_qpay_take_request_slot");if(error||data!==true)throw new Error("QPay request budget exhausted");return fetch(input,init);};
const token=req.headers.get("Authorization")?.match(/^Bearer (.+)$/i)?.[1];
if(!token)return reply({error:"unauthorized"},401);
const {data:{user},error:ae}=await db.auth.getUser(token);
if(ae||!user)return reply({error:"unauthorized"},401);

 // Staging activation is intentionally restricted to a separately configured test user.
if(user.id!==Deno.env.get("QPAY_TEST_USER_ID"))return reply({error:"test_user_required"},403);
const names=["QPAY_API_KEY","QPAY_MERCHANT_ID","QPAY_BANK_CODE","QPAY_ACCOUNT_NUMBER","QPAY_IBAN","QPAY_ACCOUNT_NAME","QPAY_CALLBACK_URL"];
const cfg=Object.fromEntries(names.map(n=>[n,Deno.env.get(n)?.trim()||""]));
if(names.some(n=>!cfg[n]))return reply({error:"configuration_missing"},503);
let callback:URL;try{callback=new URL(cfg.QPAY_CALLBACK_URL);if(callback.protocol!=="https:"||callback.hostname!==new URL(Deno.env.get("SUPABASE_URL")!).hostname)throw Error()}catch{return reply({error:"invalid_callback_configuration"},503)}
let b;try{b=await readQPayJson(req)}catch(error){if(error instanceof QPayBodyTooLarge)return reply({error:"body_too_large"},413);return reply({error:"invalid_json"},400)}
const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
let id: string;
if(b?.order_id!==undefined){
  if(typeof b.order_id!=="string"||!uuid.test(b.order_id))return reply({error:"invalid_order"},400);
  id=b.order_id;
}else{
  if(typeof b?.checkout_key!=="string"||!uuid.test(b.checkout_key)||!Array.isArray(b.items)||!b.address)return reply({error:"invalid_checkout"},400);
  const {data,error}=await db.rpc("meiro_create_qpay_order",{p_items:b.items,p_address:b.address,p_key:b.checkout_key,p_user:user.id});
  if(error?.message==="Unresolved late payment")return reply({error:"late_payment_unresolved"},409);
  if(error||!data)return reply({error:"checkout_failed"},409);
  id=data;
}
const orderQuery=()=>db.from("orders").select("status,manufacturing_lead_days,approval_payment_deadline").eq("id",id).eq("user_id",user.id).eq("payment_provider","qpay").maybeSingle();
const {data:order,error:orderError}=await orderQuery();
if(orderError)return reply({error:"database_error"},500);
if(!order)return reply({error:"not_found"},404);
const fields="invoice_id,amount_mnt,status,qr_image,payment_url,expires_at,bank_links,reconciliation_reason";
const readPayment=()=>db.from("qpay_payments").select(fields+",invoice_requested_at").eq("order_id",id).maybeSingle();

const {data:claim,error:readError}=await readPayment();
if(readError||!claim)return reply({error:"database_error",order_id:id},500);
const {data:claimed,error:claimError}=await db.rpc("meiro_qpay_claim_invoice",{p_order:id,p_resume:b.order_id!==undefined});
if(claimError)return reply({error:"database_error",order_id:id},500);
if(!claimed){
  const {data:currentOrder,error}=await orderQuery();
  const {data:payment,error:paymentError}=await readPayment();
  if(error||!currentOrder||paymentError||!payment)return reply({error:"database_error",order_id:id},500);
  return reply({order_id:id,order_status:currentOrder.status,manufacturing_lead_days:currentOrder.manufacturing_lead_days,
    approval_payment_deadline:currentOrder.approval_payment_deadline,payment});
}
let requestedAt=Date.now();
let response:Response|undefined;let result:any;
let diagnostic="no_response";
for(let attempt=0;attempt<2;attempt++){
 requestedAt=Date.now();
 response=undefined;result=undefined;diagnostic="no_response";
 try{response=await budgetFetch("https://api.sutainbuyant.com/api/v1/qpay-gateway/invoices",{method:"POST",redirect:"error",headers:{Authorization:"Bearer "+cfg.QPAY_API_KEY,"Content-Type":"application/json",Accept:"application/json"},body:JSON.stringify({merchant_id:cfg.QPAY_MERCHANT_ID,amount:claim.amount_mnt,description:"MEIRO-"+id,callback_url:callback.href.replace(/\/$/,"")+"/"+id,expires_in_days:1,bank_accounts:[{bank_code:cfg.QPAY_BANK_CODE,account_number:cfg.QPAY_ACCOUNT_NUMBER,iban_number:cfg.QPAY_IBAN,account_name:cfg.QPAY_ACCOUNT_NAME,is_default:true}]}),signal:AbortSignal.timeout(15000)});diagnostic="http_"+response.status;result=await response.json();if(response.ok&&!(typeof result?.id==="string"&&result.id))diagnostic="missing_invoice_id";}catch(e){diagnostic=response?"http_"+response.status+"_invalid_json":e instanceof Error&&e.message==="QPay request budget exhausted"?"budget_exhausted":e instanceof Error&&["TimeoutError","AbortError"].includes(e.name)?"timeout":"network_error";}
 console.info("QPay invoice attempt",JSON.stringify({order_id:id,attempt:attempt+1,http_status:response?.status??null,diagnostic,response_type:result===null?"null":Array.isArray(result)?"array":typeof result,has_id:typeof result?.id==="string"&&!!result.id,has_data:!!result?.data,has_error:!!result?.error,has_errors:!!result?.errors,has_qr:typeof result?.qr_image==="string"}));
 if(response?.ok&&typeof result?.id==="string"&&result.id)break;
 // Never retry a known invoice or a definitive HTTP rejection.
 if(typeof result?.id==="string"&&result.id)break;
 if(response&&!response.ok&&response.status<500)break;
 if(attempt===0){
 const {error:marker}=await db.from("qpay_payments").update({reconciliation_reason:"invoice_first_attempt_unconfirmed",reconciliation_since:new Date().toISOString()}).eq("order_id",id).eq("status","creating");
 if(marker)break;
 }
}
if(!response?.ok||typeof result?.id!=="string"||!result.id){
 const {error:marker}=await db.from("qpay_payments").update({status:"unknown",reconciliation_reason:"invoice_creation_unconfirmed",reconciliation_since:new Date().toISOString(),...(typeof result?.id==="string"&&result.id?{invoice_id:result.id}:{})}).eq("order_id",id).eq("status","creating");
 if(marker)console.error("QPay incident marker failed",id);
 return reply({error:"invoice_outcome_unknown",order_id:id},502);
}
const bankLinks = Array.isArray(result.urls) ? result.urls.flatMap((bank: unknown) => {
 if (!bank || typeof bank !== "object" || !("name" in bank) || typeof bank.name !== "string") return [];
 const link = safeBankLink("link" in bank ? bank.link : undefined);
 if (!link) return [];
 const logo = safeBankLogo("logo" in bank ? bank.logo : undefined);
 return [{name:bank.name.slice(0,100),link,...(logo?{logo}:{})}];
}).slice(0,30) : [];
const {data:payment,error:save}=await db.from("qpay_payments").update({invoice_id:result.id,status:"pending",bank_links:bankLinks,expires_at:new Date(requestedAt+5*60*1000).toISOString(),qr_image:typeof result.qr_image==="string"?result.qr_image:null,payment_url:safeQPayWebLink(result.qPay_shortUrl)??null,updated_at:new Date().toISOString()}).eq("order_id",id).select(fields).single();
if(save){await db.from("qpay_payments").update({status:"unknown",invoice_id:result.id,reconciliation_reason:"invoice_save_failed",reconciliation_since:new Date().toISOString()}).eq("order_id",id).eq("status","creating");return reply({error:"invoice_reconciliation_required",order_id:id},500);}
return reply({order_id:id,order_status:order.status,manufacturing_lead_days:order.manufacturing_lead_days,approval_payment_deadline:order.approval_payment_deadline,payment});
});