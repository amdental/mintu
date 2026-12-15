-- Mintu: личная практика врача (добавлено 15.12.2026).
-- Оплаты наличными, которые врач получает как частная практика и декларирует сам.
-- Считаются отдельно от кассы клиники. Каждую запись видит и меняет только её владелец:
-- ни сотрудники, ни другие администраторы клиники её не видят (правила RLS в базе).

create table if not exists public.own_practice (
  clinic_id  uuid not null references public.clinics(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  title      text not null default 'Личная практика',
  primary key (clinic_id, user_id)
);
alter table public.own_practice enable row level security;
drop policy if exists own_practice_read on public.own_practice;
create policy own_practice_read on public.own_practice for select to authenticated
  using (user_id = auth.uid());
revoke all on public.own_practice from anon, authenticated;
grant select on public.own_practice to authenticated;

create table if not exists public.own_pay (
  clinic_id  uuid not null references public.clinics(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  appt_id    text not null check (length(appt_id) between 1 and 64),
  day        date not null,
  amount     numeric(10,2) not null check (amount >= 0),
  plan_id    text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (clinic_id, user_id, appt_id)
);
create index if not exists own_pay_day_idx on public.own_pay(clinic_id, user_id, day);
drop trigger if exists own_pay_touch on public.own_pay;
create trigger own_pay_touch before update on public.own_pay for each row execute function public.touch();
alter table public.own_pay enable row level security;
drop policy if exists own_pay_all on public.own_pay;
create policy own_pay_all on public.own_pay for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists (
    select 1 from public.own_practice o where o.clinic_id = own_pay.clinic_id and o.user_id = auth.uid()));
revoke all on public.own_pay from anon, authenticated;
grant select, insert, update, delete on public.own_pay to authenticated;

-- Включить личную практику для аккаунта Антона во всех его клиниках в Mintu.
insert into public.own_practice (clinic_id, user_id, title)
select m.clinic_id, m.user_id, 'Личная практика А. Максимовс'
from public.members m
where lower(m.email) = 'maksimovs.a@inbox.lv'
on conflict (clinic_id, user_id) do update set title = excluded.title;

select 'Mintu: личная практика включена для ' || count(*) || ' клиник(и)' as result
from public.own_practice;
