import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
for(const name of ['qpay-admin-cancel','qpay-cancel-invoice']){
 for(const method of ['POST','DELETE','GET','OPTIONS']){
 test(name+' '+method+' never contacts bank',async()=>{
 let handler;
 vm.runInNewContext(readFileSync(new URL('../supabase/functions/'+name+'/index.ts',import.meta.url),'utf8'),{Deno:{serve:f=>handler=f},Response,fetch:()=>{throw Error('Unexpected bank call')}});
 const r=await handler(new Request('https://test.invalid',{method}));
 assert.equal(r.status,method==='OPTIONS'?204:410);
 if(method!=='OPTIONS')assert.equal((await r.json()).error,'natural_expiry_only');
 });
 }
}
