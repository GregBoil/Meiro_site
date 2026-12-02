-- Draft: requires resolution ledger.
create function public.meiro_admin_qpay_resolution(p_order uuid)
returns setof public.qpay_late_resolutions language plpgsql security definer set search_path to '' as $f$
begin
 if auth.uid() is null or not public.is_meiro_admin() or coalesce(auth.jwt()->>'aal','') <> 'aal2' then raise exception 'Access denied' using errcode='42501'; end if;
 return query select * from public.qpay_late_resolutions where order_id=p_order;
end $f$;
revoke all on function public.meiro_admin_qpay_resolution(uuid) from public,anon,authenticated;
grant execute on function public.meiro_admin_qpay_resolution(uuid) to authenticated;
