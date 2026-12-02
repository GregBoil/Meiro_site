-- Draft: apply only together with the resolution ledger migration.
begin;
create or replace function public.meiro_qpay_record_late_payment(p_order uuid,p_invoice text)
returns boolean language plpgsql set search_path to '' as $f$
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
end $f$;
revoke all on function public.meiro_qpay_record_late_payment(uuid,text) from public,anon,authenticated;
grant execute on function public.meiro_qpay_record_late_payment(uuid,text) to service_role;
create or replace function public.meiro_qpay_claim_operation(p_order uuid,p_token uuid)
returns boolean language sql set search_path to '' as $f$
 with claimed as (
 update public.qpay_payments set operation_token=p_token,operation_until=clock_timestamp()+interval '45 seconds'
 where order_id=p_order and (status='pending' or (status='expired' and expires_at>now()-interval '24 hours'
 and reconciliation_reason is distinct from 'late_payment_confirmed'
 and reconciliation_reason is distinct from 'late_payment_refunded'))
 and not exists(select 1 from public.qpay_late_resolutions r where r.order_id=p_order)
 and (operation_until is null or operation_until<clock_timestamp()) returning 1)
 select exists(select 1 from claimed)
$f$;
revoke all on function public.meiro_qpay_claim_operation(uuid,uuid) from public,anon,authenticated;
grant execute on function public.meiro_qpay_claim_operation(uuid,uuid) to service_role;
commit;
