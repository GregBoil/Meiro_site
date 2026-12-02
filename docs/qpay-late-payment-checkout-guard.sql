do $guard$ declare d text; begin
select pg_get_functiondef('public.meiro_create_qpay_order(jsonb,jsonb,uuid,uuid)'::regprocedure) into d;
if position('Unresolved late payment' in d)=0 then
if position('IF jsonb_typeof(p_items)' in d)=0 then raise exception 'Unexpected function definition'; end if;
execute replace(d,'IF jsonb_typeof(p_items)', 'IF EXISTS (SELECT 1 FROM public.orders o JOIN public.qpay_payments p ON p.order_id=o.id WHERE o.user_id=uid AND p.reconciliation_reason=''late_payment_confirmed'') THEN RAISE EXCEPTION ''Unresolved late payment''; END IF;
IF jsonb_typeof(p_items)');
end if; end $guard$;