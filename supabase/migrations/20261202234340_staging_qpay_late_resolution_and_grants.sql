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
end $function$
;
revoke all on function public.meiro_admin_fulfill_late_payment(uuid,integer) from public,anon,authenticated;
grant execute on function public.meiro_admin_fulfill_late_payment(uuid,integer) to authenticated;
revoke execute on function public.meiro_admin_fulfill_late_payment(uuid,text,integer) from public,anon,authenticated;
revoke truncate on all tables in schema public from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.meiro_admin_qpay_list(p_offset integer DEFAULT 0, p_status text DEFAULT NULL::text, p_search text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$ declare result jsonb; begin if auth.uid() is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if; select coalesce(jsonb_agg(to_jsonb(t)),'[]'::jsonb) into result from (select order_id,invoice_id,amount_mnt,status,created_at,verified_at,reconciliation_reason,(status='unknown' or (status='creating' and invoice_requested_at<now()-interval '2 minutes') or (reconciliation_reason is not null and reconciliation_reason <> 'late_payment_refunded')) as needs_review from public.qpay_payments where (p_status is null or status=p_status) and (p_search is null or order_id::text ilike '%'||p_search||'%' or invoice_id ilike '%'||p_search||'%') order by created_at desc,order_id limit 50 offset greatest(coalesce(p_offset,0),0)) t; return result; end $function$
;
