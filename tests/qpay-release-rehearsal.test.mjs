import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { PGlite } from "@electric-sql/pglite";

const read = path => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");
const baseline = "supabase/migrations/20261128023949_meiro_production_schema_baseline.sql";
const authStorage = "supabase/migrations/20261128102427_meiro_staging_auth_storage_policies.sql";
const candidate = "supabase/release/qpay-candidate.sql";

// Test doubles for managed schemas only. No network or production data is used.
const managed = `
  create role anon;
  create role authenticated;
  create role service_role bypassrls;
  create schema auth;
  create table auth.users(id uuid primary key,email text,raw_user_meta_data jsonb default '{}');
  create table auth.mfa_factors(user_id uuid, factor_type text,status text);
  create function auth.jwt() returns jsonb language sql stable as
    $$ select coalesce(nullif(current_setting('request.jwt.claims',true),'')::jsonb,'{}') $$;
  create function auth.uid() returns uuid language sql stable as
    $$ select (auth.jwt()->>'sub')::uuid $$;
  grant usage on schema auth to anon,authenticated,service_role;
  create schema storage;
  create table storage.objects(id uuid primary key,bucket_id text,name text);
  alter table storage.objects enable row level security;
  grant usage on schema storage to authenticated;
  grant select,insert,update,delete on storage.objects to authenticated;
`;
const admin = "00000000-0000-4000-8000-000000000011";
const customer = "00000000-0000-4000-8000-000000000012";
const product = "00000000-0000-4000-8000-000000000013";
const variant = "00000000-0000-4000-8000-000000000014";
const address = '{"recipient_name":"Local Test","phone":"99112233","district":"Хан-Уул","khoroo":1,"address_line":"Test address"}';
const fixtures = `
  insert into auth.users(id,email) values ('${admin}','admin@meiro.test'),('${customer}','client@meiro.test');
  insert into public.admin_profiles(id,name) values ('${admin}','Local admin');
  insert into public.products(id,name,slug,status) values ('${product}','Existing product','existing-product','published');
  insert into public.product_variants(id,product_id,name,sku,price) values ('${variant}','${product}','Brown','TEST-BROWN',100);
  update public.inventory set quantity_on_hand=5,track_inventory=true where variant_id='${variant}';
  insert into public.shipping_settings(id,delivery_fee_mnt) values(true,0);
`;
const snapshot = `select
  (select jsonb_agg(to_jsonb(p) order by id) from public.products p) as products,
  (select jsonb_agg(to_jsonb(v) order by id) from public.product_variants v) as variants,
  (select jsonb_agg(to_jsonb(i) order by variant_id) from public.inventory i) as inventory
`;

test("QPay release candidate replays on the archived schema and preserves the catalogue", async () => {
  const db = new PGlite();
  try {
    await db.exec(managed);
    await db.exec(read(baseline));
    await db.exec("set row_security=on; set check_function_bodies=on;");
    await db.exec(read(authStorage));
    await db.exec(fixtures);
    const preflight = await db.exec(read("supabase/release/qpay-schema-preflight.sql"));
    const schema = preflight.flatMap(result => result.rows).find(row => row.schema_preflight).schema_preflight;
    assert.ok(schema.relations.some(([name]) => name === "orders"));
    assert.ok(!schema.relations.some(([name]) => name === "qpay_payments"));

    const before = (await db.query(snapshot)).rows;
    await assert.rejects(() => db.exec(read(candidate)), /Enroll TOTP/);
    await db.exec("rollback;");
    await db.exec(`insert into auth.mfa_factors values ('${admin}','totp','verified')`);
    await db.exec(read(candidate));
    assert.deepEqual((await db.query(snapshot)).rows, before);

    const { rows: [rights] } = await db.query(`
      select
        to_regprocedure('public.meiro_create_mock_order(jsonb,jsonb,uuid)') is null as no_mock,
        not has_function_privilege('anon','public.is_meiro_admin()','execute') as no_anon_admin,
        not has_function_privilege('authenticated','public.meiro_finish_qpay_order(uuid,text,text)','execute') as no_customer_finalize,
        has_function_privilege('service_role','public.meiro_finish_qpay_order(uuid,text,text)','execute') as service_finalize,
        not has_table_privilege('authenticated','public.qpay_payments','select') as private_payments,
        has_table_privilege('service_role','public.qpay_payments','update') as service_updates_payments,
        not has_table_privilege('service_role','public.qpay_payments','delete') as service_preserves_payment_history,
        not has_table_privilege('authenticated','public.inventory','truncate') as no_client_truncate
    `);
    assert.ok(Object.values(rights).every(Boolean), JSON.stringify(rights));
    await db.exec(`begin;
      select set_config('request.jwt.claims','{"sub":"${admin}","aal":"aal1"}',true);
      set local role authenticated;`);
    assert.equal((await db.query("select public.is_meiro_admin() as admin")).rows[0].admin,false);
    await assert.rejects(() => db.query("select public.meiro_admin_qpay_list()"), /Access denied/);
    await db.exec("rollback;");
    await db.exec(`begin;
      select set_config('request.jwt.claims','{"sub":"${admin}","aal":"aal2"}',true);
      set local role authenticated;`);
    assert.equal((await db.query("select public.is_meiro_admin() as admin")).rows[0].admin,true);
    assert.deepEqual((await db.query("select public.meiro_admin_qpay_list() as payments")).rows,[{payments:[]}]);
    await db.exec("rollback;");
    for (const file of ["qpay-integration", "qpay-manufacturing", "qpay-late-resolution"]) {
      await db.exec(read(`tests/${file}.sql`));
    }
    assert.deepEqual((await db.query(snapshot)).rows, before);

    // The price comes from the catalogue and is no longer tied to 100 MNT.
    await db.exec(`update public.product_variants set price=16500 where id='${variant}';
      select set_config('request.jwt.claims','{"role":"service_role"}',false);`);
    const { rows: [priced] } = await db.query(`
      select public.meiro_create_qpay_order(
        $1::jsonb,$2::jsonb,gen_random_uuid(),$3::uuid
      ) as id`,
      [JSON.stringify([{ productId: product, variantId: variant, quantity: 2 }]), address, customer],
    );
    const { rows: [amount] } = await db.query(
      "select amount_mnt from public.qpay_payments where order_id=$1", [priced.id],
    );
    assert.equal(Number(amount.amount_mnt), 33000);
  } finally {
    await db.close();
  }
});
