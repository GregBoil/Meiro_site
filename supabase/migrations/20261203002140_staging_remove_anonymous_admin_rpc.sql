alter policy "Admins can delete homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Admins can insert homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Admins can update homepage carousel" on public.homepage_carousel to authenticated;
alter policy "Public can read active homepage carousel" on public.homepage_carousel using (active = true);
create policy "Admins can read inactive homepage carousel" on public.homepage_carousel for select to authenticated using (public.is_meiro_admin());
revoke execute on function public.is_meiro_admin() from public, anon;
grant execute on function public.is_meiro_admin() to authenticated, service_role;
