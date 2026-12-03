-- REVIEW CANDIDATE. Apply only to the isolated rehearsal of the archived production schema.
-- Auth and Storage are managed prerequisites. Schedule cron separately after provisioning Vault.
begin;
set local lock_timeout = '3s';
set local statement_timeout = '30s';

-- Avoid locking out operators on a database with unverified administrator MFA.
do $$
begin
  if not exists (select 1 from public.admin_profiles where active)
     or exists (
       select 1 from public.admin_profiles a where active and not exists (
         select 1 from auth.mfa_factors f
         where f.user_id=a.id and f.factor_type='totp' and f.status='verified'
       )
     ) then
    raise exception 'Enroll TOTP for every active admin before enforcing MFA';
  end if;
end;
$$;

ALTER TABLE public.orders ADD COLUMN checkout_key uuid, ADD COLUMN reservation_expires_at timestamptz, ADD COLUMN payment_provider text, ADD COLUMN paid_at timestamptz;
CREATE UNIQUE INDEX orders_checkout_key_unique ON public.orders(user_id,checkout_key);
ALTER TABLE public.order_items ADD COLUMN reserved_quantity integer NOT NULL DEFAULT 0 CHECK(reserved_quantity >= 0 AND reserved_quantity <= quantity);
alter table public.orders drop constraint orders_status_check;
alter table public.orders add constraint orders_status_check
  check (status in ('pending_approval','pending_payment','paid','preparing','ready_to_ship','shipped','delivered','cancelled','expired'));
alter table public.orders
  add column manufacturing_decided_at timestamptz,
  add column manufacturing_decided_by uuid,
  add column manufacturing_lead_days integer check (manufacturing_lead_days between 1 and 365),
  add column approval_payment_deadline timestamptz;
create unique index qpay_one_open_approval_or_payment_per_user on public.orders(user_id)
  where payment_provider='qpay' and status in ('pending_approval','pending_payment');

create table public.qpay_payments (
 order_id uuid primary key references public.orders(id) on delete restrict,
 invoice_id text unique,
 amount_mnt bigint not null check(amount_mnt>0),
 status text not null default 'creating' check(status in ('creating','pending','paid','cancelled','expired','unknown')),
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 verified_at timestamptz
);
alter table public.qpay_payments enable row level security;
revoke all on public.qpay_payments from public,anon,authenticated,service_role;
grant select,insert,update on public.qpay_payments to service_role;
create index qpay_payments_pending_idx on public.qpay_payments(created_at) where status in ('creating','pending','unknown');
alter table public.qpay_payments add column qr_image text, add column payment_url text, add column expires_at timestamptz, add column last_checked_at timestamptz;
alter table public.qpay_payments add column invoice_requested_at timestamptz;
alter table public.qpay_payments add column bank_links jsonb not null default '[]'::jsonb check(jsonb_typeof(bank_links)='array');
alter table public.qpay_payments add column operation_token uuid, add column operation_until timestamptz;
alter table public.qpay_payments add column reconciliation_reason text, add column reconciliation_since timestamptz;
create index qpay_reconciliation_queue_idx on public.qpay_payments(created_at) where status in ('unknown','creating');
create view public.qpay_reconciliation_queue with (security_invoker=true) as select order_id,invoice_id,amount_mnt,status,invoice_requested_at,reconciliation_reason,reconciliation_since,created_at from public.qpay_payments where status='unknown' or (status='creating' and created_at<now()-interval '2 minutes') or reconciliation_reason is not null;
revoke all on public.qpay_reconciliation_queue from public,anon,authenticated,service_role;
grant select on public.qpay_reconciliation_queue to service_role;
create table public.qpay_request_budget (id boolean primary key default true check(id), requests timestamptz[] not null default '{}');
alter table public.qpay_request_budget enable row level security;
revoke all on public.qpay_request_budget from public,anon,authenticated,service_role;
insert into public.qpay_request_budget(id) values(true);
create table public.qpay_late_resolutions (
 order_id uuid primary key references public.qpay_payments(order_id),
 actor_id uuid not null,
 actor_name text,
 resolution text not null check (resolution in ('refunded','fulfilled')),
 amount_mnt bigint not null check (amount_mnt>0),
 external_reference text,
 justification text not null check (length(btrim(justification)) between 1 and 1000),
 resolved_at timestamptz not null default now(),
 check (resolution <> 'refunded' or (external_reference is not null and length(btrim(external_reference)) between 1 and 200))
);
alter table public.qpay_late_resolutions enable row level security;
revoke all on public.qpay_late_resolutions from public,anon,authenticated,service_role;
grant select on public.qpay_late_resolutions to service_role;
create unique index qpay_late_refund_reference_unique on public.qpay_late_resolutions(external_reference) where resolution='refunded';

alter table public.qpay_late_resolutions add column customer_accepted_days integer check(customer_accepted_days>=0);


create table public.qpay_admin_audit (
 id uuid primary key default gen_random_uuid(), actor_id uuid not null, order_id uuid not null,
 action text not null check (action in ('verify','cancel')), created_at timestamptz not null default now(),
 completed_at timestamptz, http_status integer, outcome text, actor_name text
);
alter table public.qpay_admin_audit enable row level security;
revoke all on public.qpay_admin_audit from public, anon, authenticated, service_role;
grant select, insert, update on public.qpay_admin_audit to service_role;
create index on public.qpay_admin_audit(order_id,created_at desc);

CREATE OR REPLACE FUNCTION public.is_meiro_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(auth.jwt()->>'aal' = 'aal2', false)
    and exists(select 1 from public.admin_profiles where id = auth.uid() and active = true);
$function$;
revoke all on function public.is_meiro_admin() from public, anon, authenticated, service_role;
grant execute on function public.is_meiro_admin() to authenticated;
grant execute on function public.is_meiro_admin() to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_decide_manufacturing(p_order uuid, p_accept boolean, p_days integer DEFAULT NULL::integer)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  actor uuid := auth.uid();
  customer uuid;
  o public.orders%rowtype;
begin
  if actor is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then
    raise exception 'Access denied' using errcode='42501';
  end if;
  if p_accept is null or (p_accept and (p_days is null or p_days not between 1 and 365))
     or (not p_accept and p_days is not null) then
    raise exception 'Invalid manufacturing decision';
  end if;

  select user_id into customer from public.orders where id=p_order and payment_provider='qpay';
  if not found then raise exception 'Order unavailable'; end if;
  perform pg_advisory_xact_lock(hashtextextended(customer::text,0));
  select * into o from public.orders where id=p_order for update;

  if o.manufacturing_decided_at is not null
     and o.manufacturing_lead_days is not distinct from p_days then
    return o.status;
  end if;
  if o.status <> 'pending_approval' or o.created_at + interval '48 hours' <= clock_timestamp() then
    raise exception 'Order no longer awaiting approval';
  end if;

  if p_accept then
    -- Revalidate only lines requiring fabrication. Retain the order's captured prices.
    perform v.id from public.product_variants v
      where v.id in (select variant_id from public.order_items where order_id=p_order and made_to_order)
      order by v.id for share;
    perform p.id from public.products p
      where p.id in (select product_id from public.order_items where order_id=p_order and made_to_order)
      order by p.id for share;
    if exists (
      select 1 from public.order_items l
      left join public.product_variants v on v.id=l.variant_id and v.product_id=l.product_id
      left join public.products p on p.id=l.product_id
      where l.order_id=p_order and l.made_to_order
        and (v.active is distinct from true or v.made_to_order is distinct from true
          or p.status::text is distinct from 'published')
    ) then
      raise exception 'Manufacturing no longer available';
    end if;

    update public.orders set status='pending_payment', manufacturing_decided_at=now(),
      manufacturing_decided_by=actor, manufacturing_lead_days=p_days,
      approval_payment_deadline=now()+interval '24 hours'
      where id=p_order;
    update public.order_items set lead_time_days=p_days where order_id=p_order and made_to_order;
    return 'pending_payment';
  end if;

  perform public.meiro_qpay_close_unbilled_order(p_order,'cancelled',actor);
  update public.orders set manufacturing_decided_at=now(), manufacturing_decided_by=actor where id=p_order;
  return 'cancelled';
end;
$function$;
revoke all on function public.meiro_admin_decide_manufacturing(uuid, boolean, integer) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_decide_manufacturing(uuid, boolean, integer) to authenticated;
grant execute on function public.meiro_admin_decide_manufacturing(uuid, boolean, integer) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_fulfill_late_payment(p_order uuid, p_manufacturing_days integer)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare uid uuid:=auth.uid(); customer uuid; o public.orders%rowtype; p public.qpay_payments%rowtype; l record; available integer; consumed integer; manufacturing boolean; requires_manufacturing boolean:=false;
begin
 if uid is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if;
 if p_manufacturing_days is not null and p_manufacturing_days not between 1 and 365 then raise exception 'Invalid manufacturing delay'; end if;
 select user_id into customer from public.orders where id=p_order;
 if not found then raise exception 'Order unavailable'; end if;
 perform pg_advisory_xact_lock(hashtextextended(customer::text,0));
 select * into o from public.orders where id=p_order for update;
 select * into p from public.qpay_payments where order_id=p_order for update;
 if not found or o.payment_provider is distinct from 'qpay' or o.status <> 'expired' or p.status <> 'expired' or p.reconciliation_reason is distinct from 'late_payment_confirmed' or p.amount_mnt <> o.total_mnt or nullif(btrim(p.invoice_id),'') is null then raise exception 'No eligible late payment'; end if;
 if exists(select 1 from public.qpay_late_resolutions where order_id=p_order) then raise exception 'Already resolved'; end if;
 if not exists(select 1 from public.order_items where order_id=p_order) then raise exception 'Empty order'; end if;
 -- Match checkout lock order: inventory, variants, products.
 perform i.variant_id from public.inventory i where i.variant_id in (select variant_id from public.order_items where order_id=p_order) order by i.variant_id for update;
 perform v.id from public.product_variants v where v.id in (select variant_id from public.order_items where order_id=p_order) order by v.id for share;
 perform pr.id from public.products pr where pr.id in (select product_id from public.order_items where order_id=p_order) order by pr.id for share;
 for l in select oi.id,oi.variant_id,oi.quantity,v.active,v.made_to_order,pr.status as product_status,i.track_inventory
 from public.order_items oi left join public.product_variants v on v.id=oi.variant_id and v.product_id=oi.product_id
 left join public.products pr on pr.id=oi.product_id left join public.inventory i on i.variant_id=oi.variant_id
 where oi.order_id=p_order order by oi.variant_id,oi.id loop
 if l.active is distinct from true or l.product_status::text is distinct from 'published' or l.track_inventory is null then raise exception 'Product unavailable'; end if;
 available:=0; consumed:=0;
 if l.track_inventory then
 select quantity_on_hand-quantity_reserved into available from public.inventory where variant_id=l.variant_id;
 consumed:=least(l.quantity,available);
 end if;
 manufacturing:=l.made_to_order is true and (not l.track_inventory or consumed<l.quantity);
 if (l.track_inventory and consumed<l.quantity and not manufacturing) then raise exception 'Insufficient stock or manufacturing unavailable'; end if;
 if manufacturing then
  if p_manufacturing_days is null then raise exception 'Manufacturing delay required'; end if;
  requires_manufacturing:=true;
 end if;
 if consumed>0 then
 update public.inventory set quantity_on_hand=quantity_on_hand-consumed where variant_id=l.variant_id and quantity_on_hand-quantity_reserved>=consumed;
 if not found then raise exception 'Stock changed'; end if;
 insert into public.stock_movements(variant_id,quantity_change,movement_type,reference,created_by) values(l.variant_id,-consumed,'sale',p_order::text,uid);
 end if;
 update public.order_items set reserved_quantity=consumed,made_to_order=manufacturing,lead_time_days=case when manufacturing then p_manufacturing_days else null end where id=l.id;
 end loop;
 insert into public.qpay_late_resolutions(order_id,actor_id,actor_name,resolution,amount_mnt,justification,customer_accepted_days) values(p_order,uid,(select name from public.admin_profiles where id=uid),'fulfilled',p.amount_mnt,'accepted_by_artisan',null);
 update public.orders set status='paid',paid_at=coalesce(p.verified_at,now()), manufacturing_decided_at=now(), manufacturing_decided_by=uid, manufacturing_lead_days=case when requires_manufacturing then p_manufacturing_days else null end where id=p_order;
 update public.qpay_payments set status='paid',reconciliation_reason=null,reconciliation_since=null,updated_at=now() where order_id=p_order;
 return true;
end $function$;
revoke all on function public.meiro_admin_fulfill_late_payment(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_fulfill_late_payment(uuid, integer) to authenticated;
grant execute on function public.meiro_admin_fulfill_late_payment(uuid, integer) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_qpay_audit(p_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ begin if auth.uid() is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if; return (select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) from (select actor_id,actor_name,action,created_at,completed_at,http_status,outcome from public.qpay_admin_audit where order_id=p_order order by created_at desc limit 100)t); end $function$;
revoke all on function public.meiro_admin_qpay_audit(uuid) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_qpay_audit(uuid) to authenticated;
grant execute on function public.meiro_admin_qpay_audit(uuid) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_qpay_list(p_offset integer DEFAULT 0, p_status text DEFAULT NULL::text, p_search text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare result jsonb; begin if auth.uid() is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if; select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) into result from (select order_id,invoice_id,amount_mnt,status,created_at,verified_at,reconciliation_reason,(status='unknown' or (status='creating' and invoice_requested_at<now()-interval '2 minutes') or (reconciliation_reason is not null and reconciliation_reason <> 'late_payment_refunded')) as needs_review from public.qpay_payments where (p_status is null or status=p_status) and (p_search is null or order_id::text ilike '%'||p_search||'%' or invoice_id ilike '%'||p_search||'%') order by created_at desc,order_id limit 50 offset greatest(coalesce(p_offset,0),0)) t; return result; end $function$;
revoke all on function public.meiro_admin_qpay_list(integer, text, text) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_qpay_list(integer, text, text) to authenticated;
grant execute on function public.meiro_admin_qpay_list(integer, text, text) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_qpay_resolution(p_order uuid)
 RETURNS SETOF public.qpay_late_resolutions
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if auth.uid() is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if;
 return query select * from public.qpay_late_resolutions where order_id=p_order;
end $function$;
revoke all on function public.meiro_admin_qpay_resolution(uuid) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_qpay_resolution(uuid) to authenticated;
grant execute on function public.meiro_admin_qpay_resolution(uuid) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_admin_record_late_refund(p_order uuid, p_reference text, p_justification text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare uid uuid:=auth.uid(); customer uuid; amount bigint; reason text; payment_status text; o public.orders%rowtype; invoice text;
begin
 if uid is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then
  raise exception 'Access denied' using errcode='42501';
 end if;
 if p_reference is null or length(btrim(p_reference)) not between 1 and 200 or p_justification is null or length(btrim(p_justification)) not between 1 and 1000 then
  raise exception 'Refund reference and justification required';
 end if;
 select user_id into customer from public.orders where id=p_order;
 if not found then raise exception 'Order unavailable'; end if;
 perform pg_advisory_xact_lock(hashtextextended(customer::text,0));
 select * into o from public.orders where id=p_order for update;
 if not found or o.status <> 'expired' then raise exception 'Order not expired'; end if;
 select p.amount_mnt,p.reconciliation_reason,p.status,p.invoice_id into amount,reason,payment_status,invoice
 from public.qpay_payments p where p.order_id=p_order for update;
 if not found or payment_status <> 'expired' or reason is distinct from 'late_payment_confirmed' or invoice is null or btrim(invoice)='' or amount is distinct from o.total_mnt then
  raise exception 'No unresolved late payment';
 end if;
 insert into public.qpay_late_resolutions(order_id,actor_id,actor_name,resolution,amount_mnt,external_reference,justification)
 values(p_order,uid,(select name from public.admin_profiles where id=uid),'refunded',amount,btrim(p_reference),btrim(p_justification));
 -- Preserve the original expired order and stock movements.
 update public.qpay_payments set reconciliation_reason='late_payment_refunded',updated_at=now() where order_id=p_order;
 return true;
end $function$;
revoke all on function public.meiro_admin_record_late_refund(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.meiro_admin_record_late_refund(uuid, text, text) to authenticated;
grant execute on function public.meiro_admin_record_late_refund(uuid, text, text) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_checkout_preview(p_items jsonb, p_city text DEFAULT 'Ulaanbaatar'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  requested record;
  current_variant record;
  lines jsonb := '[]'::jsonb;
  subtotal bigint := 0;
  delivery_fee integer;
  available boolean;
  all_available boolean := true;
BEGIN
  IF auth.uid() IS NULL AND coalesce(auth.jwt()->>'role','') <> 'service_role' THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF p_city IS DISTINCT FROM 'Ulaanbaatar' THEN RAISE EXCEPTION 'Ulaanbaatar delivery only'; END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN RAISE EXCEPTION 'Invalid cart'; END IF;
  IF jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'Invalid cart size'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) AS x(value)
    WHERE jsonb_typeof(value) <> 'object' OR value->>'variantId' IS NULL OR value->>'productId' IS NULL
      OR value->>'quantity' IS NULL OR (value->>'quantity') !~ '^[0-9]+$'
      OR (value->>'quantity')::numeric NOT BETWEEN 1 AND 99) THEN RAISE EXCEPTION 'Invalid cart item'; END IF;

  FOR requested IN SELECT (value->>'productId')::uuid AS product_id,
      (value->>'variantId')::uuid AS variant_id, sum((value->>'quantity')::integer)::integer AS quantity
    FROM jsonb_array_elements(p_items) AS x(value) GROUP BY 1,2 ORDER BY 2
  LOOP
    IF requested.quantity NOT BETWEEN 1 AND 99 THEN RAISE EXCEPTION 'Invalid quantity'; END IF;
    SELECT p.name AS product_name, v.name AS variant_name, v.sku, v.price, v.made_to_order, v.lead_time_days,
      i.track_inventory, i.quantity_on_hand, i.quantity_reserved
      INTO current_variant
    FROM public.product_variants v JOIN public.products p ON p.id = v.product_id
    LEFT JOIN public.inventory i ON i.variant_id = v.id
    WHERE v.id = requested.variant_id AND p.id = requested.product_id AND v.active AND p.status = 'published' AND v.price > 0;
    IF NOT FOUND THEN
      all_available := false;
      lines := lines || jsonb_build_array(jsonb_build_object('product_id',requested.product_id,'variant_id',requested.variant_id,'quantity',requested.quantity,'available',false));
      CONTINUE;
    END IF;
    available := coalesce(current_variant.made_to_order OR NOT current_variant.track_inventory
      OR current_variant.quantity_on_hand - current_variant.quantity_reserved >= requested.quantity, false);
    all_available := all_available AND available;
    IF available THEN subtotal := subtotal + current_variant.price::bigint * requested.quantity; END IF;
    lines := lines || jsonb_build_array(jsonb_build_object(
      'product_id',requested.product_id,'variant_id',requested.variant_id,'quantity',requested.quantity,
      'product_name',current_variant.product_name,'variant_name',current_variant.variant_name,'sku',current_variant.sku,
      'unit_price_mnt',current_variant.price,'line_total_mnt',current_variant.price::bigint * requested.quantity,
      'made_to_order',current_variant.made_to_order AND (NOT coalesce(current_variant.track_inventory,false) OR coalesce(current_variant.quantity_on_hand-current_variant.quantity_reserved,0)<requested.quantity),'lead_time_days',CASE WHEN current_variant.made_to_order AND (NOT coalesce(current_variant.track_inventory,false) OR coalesce(current_variant.quantity_on_hand-current_variant.quantity_reserved,0)<requested.quantity) THEN current_variant.lead_time_days ELSE NULL END,'available',available));
  END LOOP;
  SELECT delivery_fee_mnt INTO delivery_fee FROM public.shipping_settings WHERE id = true;
  RETURN jsonb_build_object('currency','MNT','city','Ulaanbaatar','items',lines,'items_subtotal_mnt',subtotal,
    'delivery_fee_mnt',delivery_fee,'total_mnt',CASE WHEN all_available AND delivery_fee IS NOT NULL THEN subtotal + delivery_fee ELSE NULL END,
    'all_items_available',all_available,'checkout_enabled',false);
END;
$function$;
revoke all on function public.meiro_checkout_preview(jsonb, text) from public, anon, authenticated, service_role;
grant execute on function public.meiro_checkout_preview(jsonb, text) to authenticated;
grant execute on function public.meiro_checkout_preview(jsonb, text) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_create_qpay_order(p_items jsonb, p_address jsonb, p_key uuid, p_user uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE uid uuid:=p_user; oid uuid; preview jsonb; l jsonb; qty integer; vid uuid; reserved integer;
BEGIN
IF uid IS NULL OR p_key IS NULL THEN RAISE EXCEPTION 'Authentication and checkout key required'; END IF;
PERFORM pg_advisory_xact_lock(hashtextextended(uid::text,0));
SELECT id INTO oid FROM public.orders WHERE user_id=uid AND checkout_key=p_key;
IF FOUND THEN IF NOT EXISTS (SELECT 1 FROM public.qpay_payments WHERE order_id=oid) THEN RAISE EXCEPTION 'Checkout key already used'; END IF; RETURN oid; END IF;
IF EXISTS (SELECT 1 FROM public.orders o JOIN public.qpay_payments p ON p.order_id=o.id WHERE o.user_id=uid AND p.reconciliation_reason='late_payment_confirmed') THEN RAISE EXCEPTION 'Unresolved late payment'; END IF;
IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'Invalid cart'; END IF;
PERFORM i.variant_id FROM public.inventory i WHERE i.variant_id IN (SELECT (x->>'variantId')::uuid FROM jsonb_array_elements(p_items) x) ORDER BY i.variant_id FOR UPDATE;
PERFORM v.id FROM public.product_variants v WHERE v.id IN (SELECT (x->>'variantId')::uuid FROM jsonb_array_elements(p_items) x) ORDER BY v.id FOR SHARE;
PERFORM p.id FROM public.products p WHERE p.id IN (SELECT (x->>'productId')::uuid FROM jsonb_array_elements(p_items) x) ORDER BY p.id FOR SHARE;
preview:=public.meiro_checkout_preview(p_items,'Ulaanbaatar');
IF NOT coalesce((preview->>'all_items_available')::boolean,false) OR (preview->>'total_mnt') IS NULL THEN RAISE EXCEPTION 'Cart unavailable'; END IF;
INSERT INTO public.orders(user_id,checkout_key,reservation_expires_at,payment_provider,items_subtotal_mnt,delivery_fee_mnt,recipient_name,phone,city,district,khoroo,address_line,instructions)
VALUES(uid,p_key,NULL,'qpay',(preview->>'items_subtotal_mnt')::bigint,(preview->>'delivery_fee_mnt')::integer,p_address->>'recipient_name',p_address->>'phone','Ulaanbaatar',p_address->>'district',(p_address->>'khoroo')::integer,p_address->>'address_line',coalesce(p_address->>'instructions','')) RETURNING id INTO oid;
FOR l IN SELECT value FROM jsonb_array_elements(preview->'items') LOOP
vid:=(l->>'variant_id')::uuid; qty:=(l->>'quantity')::integer; reserved:=0;
IF true THEN
SELECT least(qty,quantity_on_hand-quantity_reserved) INTO reserved FROM public.inventory WHERE variant_id=vid AND track_inventory;
reserved:=coalesce(reserved,0);
IF reserved>0 THEN
UPDATE public.inventory SET quantity_reserved=quantity_reserved+reserved WHERE variant_id=vid; INSERT INTO public.stock_movements(variant_id,quantity_change,movement_type,reference) VALUES(vid,reserved,'reservation',oid::text);
END IF;
IF reserved<qty AND NOT (l->>'made_to_order')::boolean AND EXISTS(SELECT 1 FROM public.inventory WHERE variant_id=vid AND track_inventory) THEN RAISE EXCEPTION 'Insufficient stock'; END IF;
END IF;
INSERT INTO public.order_items(order_id,product_id,variant_id,product_name,variant_name,sku,unit_price_mnt,quantity,made_to_order,lead_time_days,reserved_quantity) VALUES(oid,(l->>'product_id')::uuid,vid,l->>'product_name',l->>'variant_name',l->>'sku',(l->>'unit_price_mnt')::integer,qty,(l->>'made_to_order')::boolean AND reserved<qty,CASE WHEN reserved<qty THEN (l->>'lead_time_days')::integer ELSE NULL END,reserved);
END LOOP;
IF EXISTS (SELECT 1 FROM public.order_items WHERE order_id=oid AND made_to_order) THEN
  UPDATE public.orders SET status='pending_approval' WHERE id=oid;
END IF;
INSERT INTO public.qpay_payments(order_id,amount_mnt) VALUES(oid,(preview->>'total_mnt')::bigint); RETURN oid; END $function$;
revoke all on function public.meiro_create_qpay_order(jsonb, jsonb, uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.meiro_create_qpay_order(jsonb, jsonb, uuid, uuid) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_finish_qpay_order(p_order uuid, p_invoice text, p_action text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE o public.orders%ROWTYPE; l record; target text; p public.qpay_payments%ROWTYPE;
BEGIN

IF p_action NOT IN ('paid','cancelled','expired') OR p_action IS NULL THEN RAISE EXCEPTION 'Invalid action'; END IF;
SELECT * INTO o FROM public.orders WHERE id=p_order AND payment_provider='qpay' FOR UPDATE;
IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
SELECT * INTO p FROM public.qpay_payments WHERE order_id=o.id AND invoice_id=p_invoice FOR UPDATE; IF NOT FOUND OR p.amount_mnt<>o.total_mnt THEN RAISE EXCEPTION 'Invoice mismatch'; END IF; IF o.status<>'pending_payment' THEN RETURN o.status; END IF;
target:=p_action;

FOR l IN SELECT variant_id,sum(reserved_quantity)::integer qty FROM public.order_items WHERE order_id=o.id AND reserved_quantity>0 GROUP BY variant_id ORDER BY variant_id LOOP
UPDATE public.inventory SET quantity_reserved=quantity_reserved-l.qty,quantity_on_hand=quantity_on_hand-CASE WHEN target='paid' THEN l.qty ELSE 0 END WHERE variant_id=l.variant_id AND quantity_reserved>=l.qty;
IF NOT FOUND THEN RAISE EXCEPTION 'Reservation missing'; END IF;
INSERT INTO public.stock_movements(variant_id,quantity_change,movement_type,reference) VALUES(l.variant_id,-l.qty,CASE WHEN target='paid' THEN 'sale'::public.stock_movement_type ELSE 'release'::public.stock_movement_type END,o.id::text);
END LOOP;
UPDATE public.orders SET status=target,paid_at=CASE WHEN target='paid' THEN now() ELSE NULL END WHERE id=o.id;
UPDATE public.qpay_payments SET status=target, reconciliation_reason=null,reconciliation_since=null, verified_at=now(), updated_at=now() WHERE order_id=o.id; RETURN target; END $function$;
revoke all on function public.meiro_finish_qpay_order(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.meiro_finish_qpay_order(uuid, text, text) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_audit_actor_snapshot()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$ begin select name into new.actor_name from public.admin_profiles where id=new.actor_id; return new; end $function$;
revoke all on function public.meiro_qpay_audit_actor_snapshot() from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_audit_actor_snapshot() to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_claim_invoice(p_order uuid, p_resume boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare o public.orders%rowtype;
begin
  select * into o from public.orders where id=p_order and payment_provider='qpay' for update;
  if not found or o.status <> 'pending_payment'
     or (o.manufacturing_lead_days is not null and p_resume is distinct from true)
     or o.approval_payment_deadline <= clock_timestamp() then
    return false;
  end if;
  update public.qpay_payments set invoice_requested_at=clock_timestamp()
    where order_id=o.id and status='creating' and invoice_id is null and invoice_requested_at is null;
  return found;
end;
$function$;
revoke all on function public.meiro_qpay_claim_invoice(uuid, boolean) from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_claim_invoice(uuid, boolean) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_claim_operation(p_order uuid, p_token uuid)
 RETURNS boolean
 LANGUAGE sql
 SET search_path TO ''
AS $function$
 with claimed as (
 update public.qpay_payments set operation_token=p_token,operation_until=clock_timestamp()+interval '45 seconds'
 where order_id=p_order and (status='pending' or (status='expired' and expires_at>now()-interval '24 hours'
 and reconciliation_reason is distinct from 'late_payment_confirmed'
 and reconciliation_reason is distinct from 'late_payment_refunded'))
 and not exists(select 1 from public.qpay_late_resolutions r where r.order_id=p_order)
 and (operation_until is null or operation_until<clock_timestamp()) returning 1)
 select exists(select 1 from claimed)
$function$;
revoke all on function public.meiro_qpay_claim_operation(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_claim_operation(uuid, uuid) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_close_unbilled_order(p_order uuid, p_status text, p_actor uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare line record;
begin
  update public.qpay_payments set status=p_status, updated_at=now()
    where order_id=p_order and status='creating' and invoice_requested_at is null and invoice_id is null;
  if not found then raise exception 'Order already submitted for payment'; end if;

  for line in select variant_id, sum(reserved_quantity)::integer as qty
    from public.order_items where order_id=p_order and reserved_quantity>0
    group by variant_id order by variant_id
  loop
    update public.inventory set quantity_reserved=quantity_reserved-line.qty
      where variant_id=line.variant_id and quantity_reserved>=line.qty;
    if not found then raise exception 'Reservation missing'; end if;
    insert into public.stock_movements(variant_id,quantity_change,movement_type,reference,created_by)
      values(line.variant_id,-line.qty,'release',p_order::text,p_actor);
  end loop;
  update public.orders set status=p_status where id=p_order;
end;
$function$;
revoke all on function public.meiro_qpay_close_unbilled_order(uuid, text, uuid) from public, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_expire_unbilled_approvals()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  candidate record;
  expired integer := 0;
begin
  for candidate in
    select o.id, o.user_id from public.orders o join public.qpay_payments p on p.order_id=o.id
    where o.payment_provider='qpay' and p.status='creating' and p.invoice_id is null and p.invoice_requested_at is null
      and ((o.status='pending_approval' and o.created_at <= now()-interval '48 hours')
        or (o.status='pending_payment' and o.approval_payment_deadline <= now()))
    order by o.created_at limit 100
  loop
    if not pg_try_advisory_xact_lock(hashtextextended(candidate.user_id::text,0)) then continue; end if;
    perform 1 from public.orders where id=candidate.id and
      ((status='pending_approval' and created_at <= now()-interval '48 hours')
        or (status='pending_payment' and approval_payment_deadline <= now())) for update;
    if not found then continue; end if;
    if exists (select 1 from public.qpay_payments where order_id=candidate.id and status='creating'
      and invoice_id is null and invoice_requested_at is null) then
      perform public.meiro_qpay_close_unbilled_order(candidate.id,'expired',null);
      expired := expired+1;
    end if;
  end loop;
  return expired;
end;
$function$;
revoke all on function public.meiro_qpay_expire_unbilled_approvals() from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_expire_unbilled_approvals() to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_record_late_payment(p_order uuid, p_invoice text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare customer uuid; p public.qpay_payments%rowtype;
begin
 select user_id into customer from public.orders where id=p_order;
 if not found then return false; end if;
 perform pg_advisory_xact_lock(hashtextextended(customer::text,0));
 select * into p from public.qpay_payments where order_id=p_order for update;
 if not found or p.invoice_id is distinct from p_invoice then return false; end if;
 if exists(select 1 from public.qpay_late_resolutions where order_id=p_order) then return true; end if;
 if p.status <> 'expired' then return false; end if;
 if p.reconciliation_reason='late_payment_confirmed' then return true; end if;
 update public.qpay_payments set reconciliation_reason='late_payment_confirmed',
 reconciliation_since=coalesce(reconciliation_since,now()),verified_at=now(),updated_at=now()
 where order_id=p_order;
 return true;
end $function$;
revoke all on function public.meiro_qpay_record_late_payment(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_record_late_payment(uuid, text) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_release_operation(p_order uuid, p_token uuid)
 RETURNS void
 LANGUAGE sql
 SET search_path TO ''
AS $function$ update public.qpay_payments set operation_token=null,operation_until=null where order_id=p_order and operation_token=p_token $function$;
revoke all on function public.meiro_qpay_release_operation(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_release_operation(uuid, uuid) to service_role;

CREATE OR REPLACE FUNCTION public.meiro_qpay_take_request_slot()
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare recent timestamptz[]; t timestamptz;
begin
select requests into recent from public.qpay_request_budget where id=true for update;
t:=clock_timestamp();
select coalesce(array_agg(x),'{}'::timestamptz[]) into recent from unnest(recent) x where x>t-interval '60 seconds';
if cardinality(recent)>=50 then return false; end if;
update public.qpay_request_budget set requests=array_append(recent,t) where id=true;
return true;
end $function$;
revoke all on function public.meiro_qpay_take_request_slot() from public, anon, authenticated, service_role;
grant execute on function public.meiro_qpay_take_request_slot() to service_role;

create trigger qpay_audit_actor_snapshot before insert on public.qpay_admin_audit for each row execute function public.meiro_qpay_audit_actor_snapshot();
revoke truncate on all tables in schema public from public, anon, authenticated;
alter policy "Admins can delete homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Admins can insert homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Admins can update homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Public can read active homepage carousel" on public.homepage_carousel using (active = true);
create policy "Admins can read inactive homepage carousel" on public.homepage_carousel for select to authenticated using (public.is_meiro_admin());
revoke execute on function public.is_meiro_admin() from public, anon;
grant execute on function public.is_meiro_admin() to authenticated, service_role;

commit;
