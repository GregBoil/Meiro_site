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
$function$
;
