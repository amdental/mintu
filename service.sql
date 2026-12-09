-- Mintu: поле «Что делаем» (процедура) у визита.
alter table public.appointments add column if not exists service text not null default '';
select 'Mintu: поле «Что делаем» добавлено' as result;
