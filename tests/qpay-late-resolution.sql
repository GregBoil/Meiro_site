begin;
select set_config('request.jwt.claims','{"role":"service_role"}',true);
do $test$
declare
  customer uuid;
  artisan uuid;
  variant uuid;
  product uuid;
  oid uuid;
  items jsonb;
  address jsonb := '{"recipient_name":"SQL Test","phone":"99112233","district":"Хан-Уул","khoroo":1,"address_line":"Test address"}';
  invoice text;
begin
  select id into strict customer from auth.users where email='client@meiro.test';
  select id into strict artisan from public.admin_profiles where active limit 1;
  select id,product_id into strict variant,product from public.product_variants where sku='TEST-BROWN';
  update public.product_variants set price=100,made_to_order=true,lead_time_days=7 where id=variant;
  items := jsonb_build_array(jsonb_build_object('productId',product,'variantId',variant,'quantity',1));
  for attempt in 1..2 loop
    update public.inventory set quantity_on_hand=2,quantity_reserved=0,track_inventory=true where variant_id=variant;
    oid := public.meiro_create_qpay_order(items,address,gen_random_uuid(),customer);
    invoice := 'late-sql-'||oid;
    update public.qpay_payments set invoice_id=invoice,status='pending' where order_id=oid;
    perform public.meiro_finish_qpay_order(oid,invoice,'expired');
    if not public.meiro_qpay_record_late_payment(oid,invoice) then
      raise exception 'Late incident not recorded';
    end if;

    perform set_config('request.jwt.claims',jsonb_build_object('sub',artisan,'role','authenticated','aal','aal1')::text,true);
    begin
      perform public.meiro_admin_fulfill_late_payment(oid,12);
      raise exception 'MFA bypass';
    exception when insufficient_privilege then null;
    end;
    perform set_config('request.jwt.claims',jsonb_build_object('sub',artisan,'role','authenticated','aal','aal2')::text,true);
    if attempt=1 then
      update public.inventory set quantity_reserved=2 where variant_id=variant;
      if not public.meiro_admin_fulfill_late_payment(oid,12) then raise exception 'Acceptance failed'; end if;
      if not exists(select 1 from public.orders where id=oid and status='paid' and manufacturing_lead_days=12 and manufacturing_decided_by=artisan)
         or not exists(select 1 from public.order_items where order_id=oid and made_to_order and lead_time_days=12)
         or not exists(select 1 from public.qpay_late_resolutions where order_id=oid and customer_accepted_days is null and resolution='fulfilled')
         or (select quantity_reserved from public.inventory where variant_id=variant)<>2 then
        raise exception 'Incorrect decision or reservation';
      end if;
      begin
        perform public.meiro_admin_record_late_refund(oid,'synthetic-refund','SQL test');
        raise exception sqlstate 'XX000' using message='Refund permitted after acceptance';
      exception when raise_exception then null;
      end;
    else
      if not public.meiro_admin_record_late_refund(oid,'synthetic-refund','SQL test') then raise exception 'Refund recording failed'; end if;
      begin
        perform public.meiro_admin_fulfill_late_payment(oid,12);
        raise exception sqlstate 'XX000' using message='Acceptance permitted after refund';
      exception when raise_exception then null;
      end;
      if not exists(select 1 from public.qpay_late_resolutions where order_id=oid and resolution='refunded' and amount_mnt=100 and external_reference='synthetic-refund') then
        raise exception 'Incomplete refund record';
      end if;
    end if;
  end loop;
end;
$test$;
select 'PASS: late acceptance, MFA, configurable delay, stock protection and exclusive refund' as result;
rollback;
