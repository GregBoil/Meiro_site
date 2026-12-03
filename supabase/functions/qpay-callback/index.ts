import {createClient} from "npm:@supabase/supabase-js@2.49.4";
import {supabaseApiKey,supabaseApiFetch} from "../_shared/supabase-keys.ts";
import {QPayBodyTooLarge,readQPayBody} from "../_shared/request-body.ts";
Deno.serve(async req=>{
const reply=(status:number)=>new Response(null,{status,headers:{"Cache-Control":"no-store"}});
if(req.method!=="POST")return reply(405);
const secret=Deno.env.get("QPAY_CALLBACK_SECRET"),apiKey=Deno.env.get("QPAY_API_KEY");
if(!secret||!apiKey)return reply(503);
const ts=req.headers.get("X-QpayGateway-Timestamp")||"",sig=req.headers.get("X-QpayGateway-Signature")||"";
if(!/^\d{10}$/.test(ts)||Math.abs(Date.now()/1000-Number(ts))>300||!/^[a-f0-9]{64}$/i.test(sig))return reply(401);
let raw: Uint8Array;
try{raw=await readQPayBody(req)}catch(error){return reply(error instanceof QPayBodyTooLarge?413:400)}
const prefix=new TextEncoder().encode(ts+".");
const message=new Uint8Array(prefix.length+raw.length);message.set(prefix);message.set(raw,prefix.length);
const key=await crypto.subtle.importKey("raw",new TextEncoder().encode(secret),{name:"HMAC",hash:"SHA-256"},false,["verify"]);
const signature=Uint8Array.from(sig.match(/../g)!,x=>parseInt(x,16));
if(!await crypto.subtle.verify("HMAC",key,signature,message))return reply(401);
const id=new URL(req.url).pathname.split("/").filter(Boolean).pop()||"";
if(!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id))return reply(400);
const db=createClient(Deno.env.get("SUPABASE_URL")!,supabaseApiKey("secret"),{global:{fetch:supabaseApiFetch},auth:{persistSession:false}});
const budgetFetch=async(input:string|URL,init:RequestInit)=>{const {data,error}=await db.rpc("meiro_qpay_take_request_slot");if(error||data!==true)throw new Error("QPay request budget exhausted");return fetch(input,init);};
const {data:existing,error:existingError}=await db.from("qpay_payments").select("status,reconciliation_reason").eq("order_id",id).maybeSingle();
if(existingError)return reply(503);
if(existing?.status==="paid"||(existing?.status==="expired"&&["late_payment_confirmed","late_payment_refunded"].includes(existing.reconciliation_reason??"")))return reply(200);
const lease=crypto.randomUUID();
const {data:claimed,error:leaseError}=await db.rpc("meiro_qpay_claim_operation",{p_order:id,p_token:lease});
if(leaseError||!claimed)return reply(503);
try{
const {data:p,error}=await db.from("qpay_payments").select("invoice_id,status,reconciliation_reason").eq("order_id",id).maybeSingle();
if(error||!p||!p.invoice_id)return reply(503);
if(p.status==="paid"||(p.status==="expired"&&["late_payment_confirmed","late_payment_refunded"].includes(p.reconciliation_reason??"")))return reply(200);
const response=await budgetFetch("https://api.sutainbuyant.com/api/v1/qpay-gateway/invoices/"+encodeURIComponent(p.invoice_id)+"/check",{method:"POST",headers:{Authorization:"Bearer "+apiKey,Accept:"application/json"},signal:AbortSignal.timeout(6500),redirect:"error"});
if(!response.ok)return reply(503);
const result=await response.json();
if(result.invoice_id!==p.invoice_id||typeof result.paid!=="boolean")return reply(502);
if(!result.paid)return reply(200);
if(p.status==="expired"){const {data,error}=await db.rpc("meiro_qpay_record_late_payment",{p_order:id,p_invoice:p.invoice_id});return reply(error||!data?503:200);}
const {data:status,error:e}=await db.rpc("meiro_finish_qpay_order",{p_order:id,p_invoice:p.invoice_id,p_action:"paid"});
if(e||status!=="paid")return reply(503);
return reply(200);
}catch{return reply(503)}finally{await db.rpc("meiro_qpay_release_operation",{p_order:id,p_token:lease});}
});