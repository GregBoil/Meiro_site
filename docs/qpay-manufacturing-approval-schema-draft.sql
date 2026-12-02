begin;
alter table public.orders drop constraint orders_status_check;
alter table public.orders add constraint orders_status_check check(status in ('pending_approval','pending_payment','paid','preparing','ready_to_ship','shipped','delivered','cancelled','expired'));
alter table public.orders add column manufacturing_approved_at timestamptz, add column manufacturing_approved_by uuid, add column manufacturing_lead_days integer check(manufacturing_lead_days between 1 and 365), add column approval_payment_deadline timestamptz;
create unique index qpay_one_open_approval_or_payment_per_user on public.orders(user_id) where payment_provider='qpay' and status in ('pending_approval','pending_payment');
commit;