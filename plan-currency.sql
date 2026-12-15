-- Mintu: валюта плана лечения (€ или $), добавлено 15.12.2026.
alter table public.plans add column if not exists currency text not null default 'eur' check (currency in ('eur','usd'));
select 'Mintu: планы в евро и долларах готовы' as result;
