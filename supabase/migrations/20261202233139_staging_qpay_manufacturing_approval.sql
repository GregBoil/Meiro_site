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
IF (preview->>'total_mnt')::bigint <> 100 THEN RAISE EXCEPTION 'Staging invoice must be exactly 100 MNT'; END IF;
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
INSERT INTO public.qpay_payments(order_id,amount_mnt) VALUES(oid,(preview->>'total_mnt')::bigint); RETURN oid; END $function$
;

create function public.meiro_qpay_claim_invoice(p_order uuid, p_resume boolean)
returns boolean language plpgsql security definer set search_path to '' as $$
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
$$;
revoke all on function public.meiro_qpay_claim_invoice(uuid,boolean) from public, anon, authenticated;
grant execute on function public.meiro_qpay_claim_invoice(uuid,boolean) to service_role;

create function public.meiro_qpay_close_unbilled_order(p_order uuid, p_status text, p_actor uuid)
returns void language plpgsql security definer set search_path to '' as $$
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
$$;
revoke all on function public.meiro_qpay_close_unbilled_order(uuid,text,uuid) from public, anon, authenticated, service_role;

create function public.meiro_admin_decide_manufacturing(p_order uuid, p_accept boolean, p_days integer default null)
returns text language plpgsql security definer set search_path to '' as $$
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
$$;
revoke all on function public.meiro_admin_decide_manufacturing(uuid,boolean,integer) from public, anon, authenticated;
grant execute on function public.meiro_admin_decide_manufacturing(uuid,boolean,integer) to authenticated;

create function public.meiro_qpay_expire_unbilled_approvals()
returns integer language plpgsql security definer set search_path to '' as $$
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
$$;
revoke all on function public.meiro_qpay_expire_unbilled_approvals() from public, anon, authenticated;
grant execute on function public.meiro_qpay_expire_unbilled_approvals() to service_role;
select cron.schedule('meiro-qpay-expire-manufacturing-approvals','* * * * *',
  'select public.meiro_qpay_expire_unbilled_approvals()');

