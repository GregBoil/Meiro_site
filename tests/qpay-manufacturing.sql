begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
do $test$
<<orders_test>>
declare
  customer uuid;
  artisan uuid;
  variant uuid;
  product uuid;
  order_id uuid;
  checkout_key uuid := gen_random_uuid();
  items jsonb;
  address jsonb := '{"recipient_name":"SQL Test","phone":"99112233","district":"Хан-Уул","khoroo":1,"address_line":"Test address"}';
begin
  select id into strict customer from auth.users where email='client@meiro.test';
  select id into strict artisan from public.admin_profiles where active limit 1;
  select id,product_id into strict variant,product from public.product_variants where sku='TEST-BROWN';
  update public.product_variants set price=50, made_to_order=true, lead_time_days=7 where id=variant;
  update public.inventory set quantity_on_hand=1,quantity_reserved=0,track_inventory=true where variant_id=variant;
  items := jsonb_build_array(jsonb_build_object('productId',product,'variantId',variant,'quantity',2));

  order_id := public.meiro_create_qpay_order(items,address,checkout_key,customer);
  if (select status from public.orders where id=order_id) <> 'pending_approval'
     or (select quantity_reserved from public.inventory where variant_id=variant) <> 1
     or public.meiro_qpay_claim_invoice(order_id,true) then
    raise exception 'Approval, stock or preapproval invoice guard failed';
  end if;
  if public.meiro_create_qpay_order(items,address,checkout_key,customer) <> order_id then
    raise exception 'Checkout retry created a new order';
  end if;
  begin
    perform public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
    raise exception 'Second open order allowed';
  exception when unique_violation then null;
  end;

  if has_function_privilege('authenticated','public.meiro_qpay_claim_invoice(uuid,boolean)','EXECUTE')
     or has_function_privilege('anon','public.meiro_admin_decide_manufacturing(uuid,boolean,integer)','EXECUTE') then
    raise exception 'Incorrect RPC grants';
  end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',customer,'role','authenticated','aal','aal2')::text,true);
  begin
    perform public.meiro_admin_decide_manufacturing(order_id,true,9);
    raise exception 'Customer allowed to approve';
  exception when insufficient_privilege then null;
  end;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',artisan,'role','authenticated','aal','aal1')::text,true);
  begin
    perform public.meiro_admin_decide_manufacturing(order_id,true,9);
    raise exception 'Admin without MFA allowed to approve';
  exception when insufficient_privilege then null;
  end;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',artisan,'role','authenticated','aal','aal2')::text,true);
  begin
    perform public.meiro_admin_decide_manufacturing(order_id,true,0);
    raise exception sqlstate 'XX000' using message='Invalid manufacturing delay accepted';
  exception when raise_exception then
    if sqlerrm <> 'Invalid manufacturing decision' then raise; end if;
  end;
  if public.meiro_admin_decide_manufacturing(order_id,true,9) <> 'pending_payment'
     or public.meiro_admin_decide_manufacturing(order_id,true,9) <> 'pending_payment'
     or public.meiro_qpay_claim_invoice(order_id,false)
     or not public.meiro_qpay_claim_invoice(order_id,true) then
    raise exception 'Approval, explicit resume or first claim failed';
  end if;
  if public.meiro_qpay_claim_invoice(order_id,true)
     or not exists(select 1 from public.orders where id=order_id and manufacturing_lead_days=9 and manufacturing_decided_by=artisan)
     or not exists(select 1 from public.order_items oi where oi.order_id=orders_test.order_id and oi.lead_time_days=9) then
    raise exception 'Duplicate claim or missing decision metadata';
  end if;
  update public.qpay_payments p set invoice_id='manufacturing-sql-'||orders_test.order_id,status='pending' where p.order_id=orders_test.order_id;
  perform public.meiro_finish_qpay_order(order_id,'manufacturing-sql-'||order_id,'paid');
  perform public.meiro_finish_qpay_order(order_id,'manufacturing-sql-'||order_id,'paid');
  if (select quantity_on_hand from public.inventory where variant_id=variant) <> 0
     or not exists(select 1 from public.orders where id=order_id and status='paid') then
    raise exception 'Simulated payment failed to consume reserved stock';
  end if;

  update public.inventory set quantity_on_hand=1 where variant_id=variant;
  order_id := public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
  if public.meiro_admin_decide_manufacturing(order_id,false,null) <> 'cancelled' then
    raise exception 'Rejection failed';
  end if;
  if public.meiro_admin_decide_manufacturing(order_id,false,null) <> 'cancelled' then
    raise exception 'Rejection is not idempotent';
  end if;
  if public.meiro_qpay_claim_invoice(order_id,true)
     or (select quantity_reserved from public.inventory where variant_id=variant) <> 0 then
    raise exception 'Rejected order can be billed or stock was not released';
  end if;
  if (select count(*) from public.stock_movements where reference=order_id::text and movement_type='release') <> 1 then
    raise exception 'Rejection released stock more than once';
  end if;

  order_id := public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
  update public.orders set created_at=now()-interval '49 hours' where id=order_id;
  perform public.meiro_qpay_expire_unbilled_approvals();
  if not exists(select 1 from public.orders where id=order_id and status='expired') then
    raise exception 'Approval expiration failed';
  end if;

  order_id := public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
  perform public.meiro_admin_decide_manufacturing(order_id,true,9);
  update public.orders set approval_payment_deadline=now()-interval '1 minute' where id=order_id;
  if public.meiro_qpay_claim_invoice(order_id,true) then raise exception 'Invoice claimed past deadline'; end if;
  perform public.meiro_qpay_expire_unbilled_approvals();
  if not exists(select 1 from public.orders where id=order_id and status='expired')
     or (select quantity_reserved from public.inventory where variant_id=variant) <> 0 then
    raise exception 'Approved order expiration failed';
  end if;
  -- A fully made-to-order request can be declined after fabrication was disabled.
  update public.inventory set quantity_on_hand=0 where variant_id=variant;
  order_id := public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
  if not exists(select 1 from public.order_items oi where oi.order_id=orders_test.order_id
    and oi.made_to_order and oi.reserved_quantity=0) then
    raise exception 'Manufacturing-only request did not retain its quantities';
  end if;
  update public.product_variants set made_to_order=false where id=variant;
  begin
    perform public.meiro_admin_decide_manufacturing(order_id,true,9);
    raise exception sqlstate 'XX000' using message='Approved unavailable manufacturing';
  exception when raise_exception then
    if sqlerrm<>'Manufacturing no longer available' then raise; end if;
  end;
  if public.meiro_qpay_claim_invoice(order_id,true)
     or not exists(select 1 from public.orders where id=order_id and status='pending_approval') then
    raise exception 'Unavailable manufacturing changed the order';
  end if;
  if public.meiro_admin_decide_manufacturing(order_id,false,null)<>'cancelled' then
    raise exception 'Refusal failed after fabrication was disabled';
  end if;

end;
$test$;
select 'PASS: manufacturing approval, isolation, refusal, expiry, idempotency, inventory and simulated payment' as result;
rollback;
