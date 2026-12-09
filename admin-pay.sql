-- Mintu: суммы оплат и планы лечения меняют только администраторы.
create or replace function public.keep_paid() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null or public.is_admin(new.clinic_id) then return new; end if;
  if tg_op = 'INSERT' then
    new.paid := null; new.pay_method := '';
  else
    new.paid := old.paid; new.pay_method := old.pay_method;
  end if;
  return new;
end $$;
drop trigger if exists appointments_keep_paid on public.appointments;
create trigger appointments_keep_paid before insert or update on public.appointments
  for each row execute function public.keep_paid();
drop policy if exists plans_add on public.plans;
drop policy if exists plans_edit on public.plans;
create policy plans_add on public.plans for insert to authenticated with check (public.is_admin(clinic_id));
create policy plans_edit on public.plans for update to authenticated using (public.is_admin(clinic_id)) with check (public.is_admin(clinic_id));
select 'Mintu: оплаты только у админов' as result;
