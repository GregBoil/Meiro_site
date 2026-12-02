-- Draft only: review and test on staging before activation.
begin;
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

create function public.meiro_admin_record_late_refund(p_order uuid,p_reference text,p_justification text)
returns boolean language plpgsql security definer set search_path to '' as $f$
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
end $f$;
revoke all on function public.meiro_admin_record_late_refund(uuid,text,text) from public,anon,authenticated;
grant execute on function public.meiro_admin_record_late_refund(uuid,text,text) to authenticated;
commit;
