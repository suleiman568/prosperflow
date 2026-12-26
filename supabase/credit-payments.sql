-- Credits paid in parts: only what is new, for a project that already has the
-- log of payments and expenses (activity_log). A new project runs schema.sql
-- instead, which includes all of this.
--
-- Adds three empty columns and one table. No existing row is changed. Safe to
-- run twice. All or nothing: if any line fails, none of it is applied.

begin;

-- Naira paid at the till on a credit sale. Only the rest is owed.
alter table public.sales
  add column if not exists paid_now integer check (paid_now >= 0);

-- How that was paid.
alter table public.sales
  add column if not exists paid_now_method text
  check (paid_now_method in ('cash', 'transfer', 'pos'));

-- The customer's phone number, if given.
alter table public.credits
  add column if not exists customer_phone text;

-- One row per payment. What is left to pay is the credit's amount less these,
-- worked out on the phone, so payments two phones took offline add together.
create table if not exists public.credit_payments (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  sale_id uuid not null,             -- the credit it pays off
  amount integer not null check (amount > 0), -- whole naira
  phone text not null,               -- the shop phone it was recorded on
  paid_at timestamptz not null,      -- device clock
  updated_at timestamptz not null default now(),
  deleted boolean not null default false,
  received_at timestamptz not null default now(),
  server_updated_at timestamptz not null default now()
);

-- How it was paid. Added on its own, so that a project whose table was made by
-- an earlier version of this gets it too.
alter table public.credit_payments
  add column if not exists method text not null default 'cash'
  check (method in ('cash', 'transfer', 'pos'));

-- Syncing, the same as every other table.
drop trigger if exists credit_payments_touch_server_updated_at
  on public.credit_payments;
create trigger credit_payments_touch_server_updated_at
  before insert or update on public.credit_payments
  for each row execute function public.touch_server_updated_at();
create index if not exists credit_payments_trader_server_updated_idx
  on public.credit_payments (trader_id, server_updated_at, id);

-- A trader reads, adds and changes only their own payments. There is no delete
-- policy: deleting a payment in the app sets its deleted flag.
alter table public.credit_payments enable row level security;
revoke all on public.credit_payments from anon;
grant select, insert, update on public.credit_payments to authenticated;

drop policy if exists "traders read own credit payments"
  on public.credit_payments;
create policy "traders read own credit payments" on public.credit_payments
  for select to authenticated
  using (trader_id = (select auth.uid()));

drop policy if exists "traders add own credit payments"
  on public.credit_payments;
create policy "traders add own credit payments" on public.credit_payments
  for insert to authenticated
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders change own credit payments"
  on public.credit_payments;
create policy "traders change own credit payments" on public.credit_payments
  for update to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

commit;
