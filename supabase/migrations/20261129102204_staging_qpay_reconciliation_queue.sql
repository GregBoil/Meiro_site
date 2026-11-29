alter table public.qpay_payments add column reconciliation_reason text, add column reconciliation_since timestamptz;
create index qpay_reconciliation_queue_idx on public.qpay_payments(created_at) where status in ('unknown','creating');
create view public.qpay_reconciliation_queue with (security_invoker=true) as select order_id,invoice_id,amount_mnt,status,invoice_requested_at,reconciliation_reason,reconciliation_since,created_at from public.qpay_payments where status='unknown' or (status='creating' and created_at<now()-interval '2 minutes') or reconciliation_reason is not null;
revoke all on public.qpay_reconciliation_queue from public,anon,authenticated;
grant select on public.qpay_reconciliation_queue to service_role;