-- =====================================================================
-- Mintu: база для журнала записи (Supabase)
-- Вставьте ВЕСЬ этот текст в Supabase → SQL Editor → New query → Run.
-- Скрипт можно запускать повторно: он ничего не удаляет из данных.
-- =====================================================================

-- ---------- Таблицы ----------

-- Клиника или салон. В settings лежат врачи, статусы, метки, часы журнала.
create table if not exists public.clinics (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(trim(name)) between 1 and 120),
  settings    jsonb not null default '{}'::jsonb,
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- Сотрудники клиники с доступом к журналу. role: admin или staff.
create table if not exists public.members (
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  email       text not null default '',
  role        text not null default 'staff' check (role in ('admin','staff')),
  created_at  timestamptz not null default now(),
  primary key (clinic_id, user_id)
);
create index if not exists members_user_idx on public.members(user_id);

-- Приглашения: почта сотрудника, которого админ пригласил.
create table if not exists public.invites (
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  email       text not null check (email = lower(trim(email)) and email like '%_@_%'),
  role        text not null default 'staff' check (role in ('admin','staff')),
  invited_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  primary key (clinic_id, email)
);
create index if not exists invites_email_idx on public.invites(email);

-- Пациенты / клиенты.
create table if not exists public.patients (
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  id          text not null check (length(id) between 1 and 64),
  name        text not null default '',
  phone       text not null default '',
  label       text not null default '',
  note        text not null default '',
  deleted     boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  primary key (clinic_id, id)
);

-- Записи (визиты). Удаление = deleted = true, чтобы можно было восстановить.
create table if not exists public.appointments (
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  id          text not null check (length(id) between 1 and 64),
  day         date not null,
  doctor      text not null default '',
  start_min   int  not null check (start_min between 0 and 1439),
  dur         int  not null check (dur between 5 and 1440),
  status      text not null default '',
  label       text not null default '',
  comment     text not null default '',
  name        text not null default '',
  phone       text not null default '',
  patient_id  text not null default '',
  deleted     boolean not null default false,
  created_by  uuid default auth.uid(),
  updated_by  uuid default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  primary key (clinic_id, id)
);
create index if not exists appts_day_idx on public.appointments(clinic_id, day);
create index if not exists appts_patient_idx on public.appointments(clinic_id, patient_id);

-- ---------- Время изменения ----------
create or replace function public.touch() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  if tg_table_name = 'appointments' then new.updated_by := auth.uid(); end if;
  return new;
end $$;

drop trigger if exists clinics_touch on public.clinics;
create trigger clinics_touch before update on public.clinics for each row execute function public.touch();
drop trigger if exists patients_touch on public.patients;
create trigger patients_touch before update on public.patients for each row execute function public.touch();
drop trigger if exists appts_touch on public.appointments;
create trigger appts_touch before update on public.appointments for each row execute function public.touch();

-- ---------- Кто в какой клинике ----------
create or replace function public.is_member(c uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.clinic_id = c and m.user_id = auth.uid())
$$;

create or replace function public.is_admin(c uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.members m where m.clinic_id = c and m.user_id = auth.uid() and m.role = 'admin')
$$;

-- ---------- Защита: каждая клиника видит только своё ----------
alter table public.clinics      enable row level security;
alter table public.members      enable row level security;
alter table public.invites      enable row level security;
alter table public.patients     enable row level security;
alter table public.appointments enable row level security;

drop policy if exists clinics_read   on public.clinics;
drop policy if exists clinics_edit   on public.clinics;
create policy clinics_read on public.clinics for select to authenticated using (public.is_member(id));
create policy clinics_edit on public.clinics for update to authenticated using (public.is_admin(id)) with check (public.is_admin(id));

drop policy if exists members_read   on public.members;
drop policy if exists members_edit   on public.members;
drop policy if exists members_remove on public.members;
create policy members_read on public.members for select to authenticated using (public.is_member(clinic_id));
-- Админ меняет роль и убирает других, но не себя (так в клинике всегда остаётся админ).
create policy members_edit on public.members for update to authenticated
  using (public.is_admin(clinic_id) and user_id <> auth.uid())
  with check (public.is_admin(clinic_id) and user_id <> auth.uid());
create policy members_remove on public.members for delete to authenticated
  using (public.is_admin(clinic_id) and user_id <> auth.uid());

drop policy if exists invites_admin on public.invites;
create policy invites_admin on public.invites for all to authenticated
  using (public.is_admin(clinic_id)) with check (public.is_admin(clinic_id));

drop policy if exists patients_read on public.patients;
drop policy if exists patients_add on public.patients;
drop policy if exists patients_edit on public.patients;
create policy patients_read on public.patients for select to authenticated using (public.is_member(clinic_id));
create policy patients_add  on public.patients for insert to authenticated with check (public.is_member(clinic_id));
create policy patients_edit on public.patients for update to authenticated using (public.is_member(clinic_id)) with check (public.is_member(clinic_id));

drop policy if exists appts_read on public.appointments;
drop policy if exists appts_add  on public.appointments;
drop policy if exists appts_edit on public.appointments;
create policy appts_read on public.appointments for select to authenticated using (public.is_member(clinic_id));
create policy appts_add  on public.appointments for insert to authenticated with check (public.is_member(clinic_id));
create policy appts_edit on public.appointments for update to authenticated using (public.is_member(clinic_id)) with check (public.is_member(clinic_id));

-- Доступ к таблицам только для вошедших пользователей.
revoke all on public.clinics, public.members, public.invites, public.patients, public.appointments from anon;
grant select, update on public.clinics to authenticated;
grant select, update, delete on public.members to authenticated;
grant select, insert, update, delete on public.invites to authenticated;
grant select, insert, update on public.patients, public.appointments to authenticated;

-- ---------- Действия ----------

-- Создать новую клинику/салон; создатель становится админом. Не больше 3 на человека.
create or replace function public.create_clinic(p_name text, p_settings jsonb default '{}'::jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare cid uuid; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in'; end if;
  if (select count(*) from public.clinics where created_by = uid) >= 3 then
    raise exception 'clinic limit reached';
  end if;
  insert into public.clinics(name, settings, created_by)
    values (trim(p_name), coalesce(p_settings, '{}'::jsonb), uid) returning id into cid;
  insert into public.members(clinic_id, user_id, email, role)
    values (cid, uid, lower(coalesce(auth.jwt()->>'email', '')), 'admin');
  return cid;
end $$;

-- Принять все приглашения на мою почту. Вызывается после входа.
create or replace function public.accept_invites() returns int
language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); em text := lower(coalesce(auth.jwt()->>'email', '')); n int;
begin
  if uid is null or em = '' then return 0; end if;
  insert into public.members(clinic_id, user_id, email, role)
    select i.clinic_id, uid, em, i.role from public.invites i where i.email = em
    on conflict (clinic_id, user_id) do nothing;
  get diagnostics n = row_count;
  delete from public.invites where email = em;
  return n;
end $$;

revoke all on function public.create_clinic(text, jsonb) from public, anon;
revoke all on function public.accept_invites() from public, anon;
revoke all on function public.is_member(uuid) from public, anon;
revoke all on function public.is_admin(uuid) from public, anon;
grant execute on function public.create_clinic(text, jsonb) to authenticated;
grant execute on function public.accept_invites() to authenticated;
grant execute on function public.is_member(uuid) to authenticated;
grant execute on function public.is_admin(uuid) to authenticated;

-- ---------- Мгновенное обновление на всех устройствах ----------
do $$
declare t text;
begin
  foreach t in array array['clinics','members','patients','appointments'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;


-- ---------- Оплата визита (добавлено 08.12.2026) ----------
alter table public.appointments add column if not exists paid numeric(10,2) check (paid >= 0);
alter table public.appointments add column if not exists pay_method text not null default '';
create index if not exists appts_paid_idx on public.appointments(clinic_id, day) where paid is not null;

-- ---------- Планы лечения (добавлено 08.12.2026) ----------
create table if not exists public.plans (
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  id          text not null check (length(id) between 1 and 64),
  patient_id  text not null,
  name        text not null default '',
  total       numeric(10,2) not null default 0 check (total >= 0),
  deleted     boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  primary key (clinic_id, id)
);
create index if not exists plans_patient_idx on public.plans(clinic_id, patient_id);
alter table public.appointments add column if not exists plan_id text not null default '';
drop trigger if exists plans_touch on public.plans;
create trigger plans_touch before update on public.plans for each row execute function public.touch();
alter table public.plans enable row level security;
drop policy if exists plans_read on public.plans;
drop policy if exists plans_add on public.plans;
drop policy if exists plans_edit on public.plans;
create policy plans_read on public.plans for select to authenticated using (public.is_member(clinic_id));
create policy plans_add on public.plans for insert to authenticated with check (public.is_member(clinic_id));
create policy plans_edit on public.plans for update to authenticated using (public.is_member(clinic_id)) with check (public.is_member(clinic_id));
revoke all on public.plans from anon;
grant select, insert, update on public.plans to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'plans') then
    alter publication supabase_realtime add table public.plans;
  end if;
end $$;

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

alter table public.appointments add column if not exists service text not null default '';
alter table public.plans add column if not exists currency text not null default 'eur' check (currency in ('eur','usd'));
select 'Mintu: база готова' as result;
