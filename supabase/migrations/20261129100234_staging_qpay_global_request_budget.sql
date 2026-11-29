create table public.qpay_request_budget (id boolean primary key default true check(id), requests timestamptz[] not null default '{}');
alter table public.qpay_request_budget enable row level security;
revoke all on public.qpay_request_budget from public,anon,authenticated;
insert into public.qpay_request_budget(id) values(true);
create function public.meiro_qpay_take_request_slot() returns boolean language plpgsql security definer set search_path='' as $$
declare recent timestamptz[]; t timestamptz;
begin
select requests into recent from public.qpay_request_budget where id=true for update;
t:=clock_timestamp();
select coalesce(array_agg(x),'{}'::timestamptz[]) into recent from unnest(recent) x where x>t-interval '60 seconds';
if cardinality(recent)>=50 then return false; end if;
update public.qpay_request_budget set requests=array_append(recent,t) where id=true;
return true;
end $$;
revoke all on function public.meiro_qpay_take_request_slot() from public,anon,authenticated;
grant execute on function public.meiro_qpay_take_request_slot() to service_role;