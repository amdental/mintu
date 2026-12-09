-- Mintu: объединение дублей пациентов.
-- Дубли = одинаковые имя и фамилия (без учёта регистра и лишних пробелов)
-- и одинаковый телефон (только цифры) в одной клинике.
-- Остаётся карточка, у которой больше визитов. Её визиты, планы лечения,
-- заметка и метка сохраняются; визиты и планы дублей переносятся на неё.
-- Лишние карточки не стираются, а скрываются (deleted = true).
-- Что с чем объединено, записывается в таблицу patients_merge_log.

begin;

create table if not exists public.patients_merge_log (
  clinic_id uuid not null,
  dup_id    text not null,
  keep_id   text not null,
  merged_at timestamptz not null default now()
);
alter table public.patients_merge_log enable row level security;
revoke all on public.patients_merge_log from anon, authenticated;

create temp table _m on commit drop as
with p as (
  select pt.clinic_id, pt.id, pt.created_at,
         lower(regexp_replace(trim(pt.name), '\s+', ' ', 'g')) as nk,
         regexp_replace(pt.phone, '\D', '', 'g') as ph,
         (select count(*) from public.appointments a
           where a.clinic_id = pt.clinic_id and a.patient_id = pt.id and not a.deleted) as n
  from public.patients pt
  where not pt.deleted
), r as (
  select clinic_id, id,
         first_value(id) over w as keep_id,
         row_number()    over w as rn
  from p
  where ph <> '' and nk <> ''
  window w as (partition by clinic_id, nk, ph order by n desc, created_at, id)
)
select clinic_id, id as dup_id, keep_id from r where rn > 1;

insert into public.patients_merge_log (clinic_id, dup_id, keep_id)
select clinic_id, dup_id, keep_id from _m;

update public.appointments a set patient_id = m.keep_id
  from _m m where a.clinic_id = m.clinic_id and a.patient_id = m.dup_id;

update public.plans pl set patient_id = m.keep_id
  from _m m where pl.clinic_id = m.clinic_id and pl.patient_id = m.dup_id;

update public.patients k set
  note  = concat_ws(E'\n', nullif(k.note, ''), x.notes),
  label = case when k.label = '' then x.label else k.label end
from (
  select m.clinic_id, m.keep_id,
         string_agg(distinct nullif(d.note, ''), E'\n') as notes,
         max(nullif(d.label, '')) as label
  from _m m join public.patients d on d.clinic_id = m.clinic_id and d.id = m.dup_id
  group by m.clinic_id, m.keep_id
) x
where k.clinic_id = x.clinic_id and k.id = x.keep_id
  and (x.notes is not null or (k.label = '' and x.label is not null));

-- заметки не дублируем, если у дубля была та же заметка
update public.patients k set note = coalesce((
  select string_agg(distinct l, E'\n') from unnest(string_to_array(k.note, E'\n')) l where l <> ''), '')
from (select distinct clinic_id, keep_id from _m) x
where k.clinic_id = x.clinic_id and k.id = x.keep_id;

update public.patients d set deleted = true
  from _m m where d.clinic_id = m.clinic_id and d.id = m.dup_id;

select 'Mintu: объединено лишних карточек: ' || count(*) as result from _m;

commit;
