-- =====================================================================
-- Mintu: напоминания пациентам через Brevo (СМС или WhatsApp)
-- Вставьте ВЕСЬ этот текст в Supabase → SQL Editor → New query → Run.
-- Можно запускать повторно: данные не удаляются.
-- Ключ Brevo сюда НЕ вписывайте: он добавляется отдельной командой
--   select public.sms_set_key('xkeysib-...');
-- =====================================================================

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;
grant usage on schema cron to postgres;

-- ---------- Журнал отправленных СМС ----------
create table if not exists public.sms_log (
  id          bigint generated always as identity primary key,
  clinic_id   uuid not null references public.clinics(id) on delete cascade,
  appt_id     text not null default '',
  kind        text not null default 'remind' check (kind in ('remind','test')),
  day         date,
  phone       text not null default '',
  body        text not null default '',
  request_id  bigint,
  status      text not null default 'queued' check (status in ('queued','sent','error','skipped')),
  error       text not null default '',
  created_by  uuid default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index if not exists sms_log_once on public.sms_log(clinic_id, appt_id, day) where kind = 'remind';
create index if not exists sms_log_clinic_idx on public.sms_log(clinic_id, created_at desc);
create index if not exists sms_log_queued_idx on public.sms_log(request_id) where status = 'queued';

alter table public.sms_log enable row level security;
drop policy if exists sms_log_read on public.sms_log;
create policy sms_log_read on public.sms_log for select to authenticated using (public.is_member(clinic_id));
-- Писать в журнал может только сама база (функции ниже), не браузер.

-- ---------- Ключ Brevo (хранится в зашифрованном Vault) ----------
create or replace function public.sms_set_key(k text) returns text
language plpgsql security definer set search_path = '' as $$
declare sid uuid;
begin
  if k is null or length(trim(k)) < 20 then raise exception 'Похоже, это не ключ Brevo'; end if;
  select id into sid from vault.secrets where name = 'brevo_api_key' limit 1;
  if sid is null then perform vault.create_secret(trim(k), 'brevo_api_key', 'Brevo API key for Mintu SMS');
  else perform vault.update_secret(sid, trim(k)); end if;
  return 'Ключ Brevo сохранён';
end $$;
revoke all on function public.sms_set_key(text) from public, anon, authenticated;

create or replace function public.sms_key() returns text
language sql stable security definer set search_path = '' as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'brevo_api_key' limit 1
$$;
revoke all on function public.sms_key() from public, anon, authenticated;

-- Есть ли ключ (для экрана настроек, сам ключ не отдаётся)
create or replace function public.sms_ready() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from vault.secrets where name = 'brevo_api_key')
$$;
revoke all on function public.sms_ready() from public, anon;
grant execute on function public.sms_ready() to authenticated;

-- ---------- Номер телефона → международный формат без «+» ----------
-- 8 цифр с 2 в начале = латвийский мобильный (+371). Стационарные 6xxxxxxx пропускаются.
create or replace function public.sms_phone(p text) returns text
language plpgsql immutable set search_path = '' as $$
declare d text := regexp_replace(coalesce(p,''), '\D', '', 'g');
begin
  if d like '00%' then d := substr(d, 3); end if;
  if length(d) = 8 and left(d,1) = '2' then return '371' || d; end if;
  if d like '371%' then
    if length(d) = 11 and substr(d,4,1) = '2' then return d; end if;
    return null;
  end if;
  if length(d) between 10 and 15 and coalesce(p,'') ~ '^\s*(\+|00)' then return d; end if;
  return null;
end $$;

-- ---------- Текст СМС по шаблону ----------
create or replace function public.sms_text(tpl text, s jsonb, c_name text, p_name text, p_day date, p_min int, p_doc text)
returns text language plpgsql stable set search_path = '' as $$
declare t text := coalesce(nullif(tpl,''), 'Atgadinajums: {дата} plkst. {время} vizite pie {врач}, {клиника}. Ja nevarat ierasties, ludzu zvaniet {телефон}.');
begin
  t := replace(t, '{имя}', coalesce(p_name,''));
  t := replace(t, '{дата}', to_char(p_day, 'DD.MM'));
  t := replace(t, '{время}', lpad((p_min/60)::text,2,'0') || ':' || lpad((p_min%60)::text,2,'0'));
  t := replace(t, '{врач}', coalesce(p_doc,''));
  t := replace(t, '{клиника}', coalesce(nullif(s->>'name',''), c_name, ''));
  t := replace(t, '{телефон}', coalesce(s->>'phone',''));
  t := regexp_replace(t, '\s+', ' ', 'g');
  if coalesce((s->>'translit')::boolean, true) then
    t := translate(t, 'āčēģīķļņšūžĀČĒĢĪĶĻŅŠŪŽ', 'acegiklnsuzACEGIKLNSUZ');
  end if;
  return trim(t);
end $$;

-- ---------- Отправка одного сообщения через Brevo: СМС или WhatsApp ----------
-- settings.sms.channel = 'sms' (по умолчанию) или 'wa'.
-- WhatsApp: settings.sms.wa_from = номер WhatsApp в Brevo, wa_tpl = ID одобренного шаблона.
-- В шаблоне WhatsApp переменные: {{ params.name }} {{ params.date }} {{ params.time }} {{ params.doctor }} {{ params.clinic }} {{ params.phone }}
drop function if exists public.sms_post(uuid, text, text, date, text, text, text);
alter table public.sms_log add column if not exists channel text not null default 'sms';

create or replace function public.sms_send(p_clinic uuid, p_appt text, p_kind text, p_day date, p_phone text,
  s jsonb, c_name text, p_name text, p_min int, p_doc text)
returns bigint language plpgsql security definer set search_path = '' as $$
declare k text := public.sms_key(); rid bigint; lid bigint; ch text; txt text; prm jsonb; tid int;
begin
  s := coalesce(s, '{}'::jsonb);
  ch := case when s->>'channel' = 'wa' then 'wa' else 'sms' end;
  prm := jsonb_build_object(
    'name', coalesce(nullif(p_name,''), '-'),
    'date', to_char(p_day, 'DD.MM'),
    'time', lpad((p_min/60)::text,2,'0') || ':' || lpad((p_min%60)::text,2,'0'),
    'doctor', coalesce(nullif(p_doc,''), '-'),
    'clinic', coalesce(nullif(s->>'name',''), c_name, '-'),
    'phone', coalesce(nullif(s->>'phone',''), '-'));
  if ch = 'wa' then
    tid := case when coalesce(s->>'wa_tpl','') ~ '^\d{1,9}$' then (s->>'wa_tpl')::int end;
    txt := 'WhatsApp, шаблон ' || coalesce(tid::text,'?') || ': ' || prm::text;
  else
    txt := public.sms_text(s->>'tpl', s, c_name, p_name, p_day, p_min, p_doc);
  end if;
  insert into public.sms_log(clinic_id, appt_id, kind, day, phone, body, channel)
    values (p_clinic, coalesce(p_appt,''), p_kind, p_day, p_phone, txt, ch) returning id into lid;
  if k is null then
    update public.sms_log set status = 'error', error = 'Нет ключа Brevo' where id = lid;
    return lid;
  end if;
  if ch = 'wa' then
    if tid is null or coalesce(regexp_replace(s->>'wa_from','\D','','g'),'') = '' then
      update public.sms_log set status = 'error', error = 'Не указан номер WhatsApp или ID шаблона' where id = lid;
      return lid;
    end if;
    select net.http_post(
      url := 'https://api.brevo.com/v3/whatsapp/sendMessage',
      headers := jsonb_build_object('api-key', k, 'content-type', 'application/json', 'accept', 'application/json'),
      body := jsonb_build_object(
        'senderNumber', regexp_replace(s->>'wa_from','\D','','g'),
        'contactNumbers', jsonb_build_array(p_phone),
        'templateId', tid,
        'params', prm)
    ) into rid;
  else
    select net.http_post(
      url := 'https://api.brevo.com/v3/transactionalSMS/send',
      headers := jsonb_build_object('api-key', k, 'content-type', 'application/json', 'accept', 'application/json'),
      body := jsonb_build_object(
        'sender', left(coalesce(nullif(trim(s->>'sender'),''), 'Mintu'), 11),
        'recipient', p_phone,
        'content', txt,
        'type', 'transactional',
        'tag', 'mintu-' || p_kind,
        'unicodeEnabled', txt ~ '[^ -~\n]')
    ) into rid;
  end if;
  update public.sms_log set request_id = rid where id = lid;
  return lid;
end $$;
revoke all on function public.sms_send(uuid, text, text, date, text, jsonb, text, text, int, text) from public, anon, authenticated;

-- ---------- Ответы Brevo → статус в журнале ----------
create or replace function public.sms_sync() returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.sms_log l set
    status = case when r.status_code between 200 and 299 then 'sent' else 'error' end,
    error  = case when r.status_code between 200 and 299 then ''
                  else left(coalesce(r.error_msg, r.content::text, 'нет ответа'), 300) end
  from net._http_response r
  where l.status = 'queued' and l.request_id = r.id;
  -- ответа нет больше часа
  update public.sms_log set status = 'error', error = 'Нет ответа от Brevo'
  where status = 'queued' and created_at < now() - interval '1 hour';
end $$;
revoke all on function public.sms_sync() from public, anon, authenticated;

-- ---------- Напоминания: запускается по расписанию каждые 10 минут ----------
-- settings.sms = {on, sender, tpl, phone, name, hour (по умолчанию 10), days (за сколько дней, 1), max (в день, 300), translit}
create or replace function public.sms_run() returns int
language plpgsql security definer set search_path = '' as $$
declare c record; a record; s jsonb; loc timestamp; target date; ph text; n int := 0; sent_today int; lim int;
begin
  perform public.sms_sync();
  if public.sms_key() is null then return 0; end if;
  for c in select id, name, settings from public.clinics where settings->'sms'->>'on' = 'true' loop
    s := c.settings->'sms';
    loc := now() at time zone 'Europe/Riga';
    if extract(hour from loc) < coalesce((s->>'hour')::int, 10) or extract(hour from loc) >= 21 then continue; end if;
    target := loc::date + greatest(1, least(7, coalesce((s->>'days')::int, 1)));
    lim := coalesce((s->>'max')::int, 300);
    select count(*) into sent_today from public.sms_log
      where clinic_id = c.id and created_at >= (date_trunc('day', loc) at time zone 'Europe/Riga') and status <> 'skipped';
    for a in
      select ap.id, ap.day, ap.start_min, coalesce(nullif(ap.name,''), p.name, '') as pname,
             coalesce(nullif(ap.phone,''), p.phone, '') as phone,
             (select d->>'name' from jsonb_array_elements(coalesce(c.settings->'doctors','[]'::jsonb)) d where d->>'id' = ap.doctor limit 1) as doc
      from public.appointments ap
      left join public.patients p on p.clinic_id = ap.clinic_id and p.id = ap.patient_id and ap.patient_id <> ''
      where ap.clinic_id = c.id and ap.day = target and not ap.deleted
        and ap.created_at < now() - interval '10 minutes'
        and not exists (select 1 from public.sms_log l where l.clinic_id = c.id and l.kind = 'remind'
                        and l.appt_id = ap.id and l.day = ap.day and l.status <> 'skipped')
      order by ap.start_min
    loop
      ph := public.sms_phone(a.phone);
      if ph is null then
        insert into public.sms_log(clinic_id, appt_id, kind, day, phone, status, error)
          values (c.id, a.id, 'remind', a.day, a.phone, 'skipped', case when a.phone = '' then 'Нет телефона' else 'Не мобильный номер' end)
          on conflict do nothing;
        continue;
      end if;
      exit when sent_today >= lim;
      -- номер исправили после пропуска: убираем отметку о пропуске
      delete from public.sms_log where clinic_id = c.id and kind = 'remind' and appt_id = a.id and day = a.day and status = 'skipped';
      perform public.sms_send(c.id, a.id, 'remind', a.day, ph, s, c.name, a.pname, a.start_min, a.doc);
      sent_today := sent_today + 1; n := n + 1;
    end loop;
  end loop;
  return n;
end $$;
revoke all on function public.sms_run() from public, anon, authenticated;

-- ---------- Пробная СМС (кнопка в Настройках, только админ) ----------
create or replace function public.sms_test(p_clinic uuid, p_phone text) returns bigint
language plpgsql security definer set search_path = '' as $$
declare c record; s jsonb; ph text := public.sms_phone(p_phone);
begin
  if not public.is_admin(p_clinic) then raise exception 'no rights' using errcode = '42501'; end if;
  if ph is null then raise exception 'bad phone'; end if;
  if (select count(*) from public.sms_log where clinic_id = p_clinic and kind = 'test' and created_at > now() - interval '1 hour') >= 5 then
    raise exception 'test limit';
  end if;
  select id, name, settings into c from public.clinics where id = p_clinic;
  s := coalesce(c.settings->'sms', '{}'::jsonb);
  return public.sms_send(p_clinic, '', 'test', current_date + 1, ph, s, c.name, 'Anna Berzina', 600,
    coalesce((select d->>'name' from jsonb_array_elements(coalesce(c.settings->'doctors','[]'::jsonb)) d limit 1), 'Dr. Ozols'));
end $$;
revoke all on function public.sms_test(uuid, text) from public, anon;
grant execute on function public.sms_test(uuid, text) to authenticated;

-- ---------- Расписание: каждые 10 минут ----------
select cron.schedule('mintu-sms', '*/10 * * * *', 'select public.sms_run()');
