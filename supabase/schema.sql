-- ProsperFlow — Supabase schema (Backend Plan §3, §6)
--
-- Run this whole file in the Supabase SQL editor, or with
-- `psql "$DATABASE_URL" -f supabase/schema.sql`. Not `supabase db push`:
-- there is no supabase/config.toml and no migrations/ directory for the CLI
-- to work from.
--
-- Run it whole rather than a statement at a time. Everything here is
-- idempotent, but the do-blocks depend on what the blocks above them created
-- — the v5 loop adds server_updated_at to stock_adjustments, which the v6
-- section creates.
--
-- Procedure, including what to verify afterwards and the symptoms of each
-- way it can go wrong: docs/applying-the-schema.md
--
-- Design rules:
--   * All row IDs are client-generated UUIDs — the key to safe offline sync.
--   * All money columns are integer naira (no decimals anywhere).
--   * Every table carries trader_id; row-level security ensures a trader
--     can only ever touch their own rows (isolation comes from auth.uid(),
--     never from the payload).
--   * Soft deletes via a `deleted` flag so deletions sync like updates.
--
-- Migration guard: the discarded prototype app created tables with a
-- different shape (e.g. an `expenses` table keyed on `user_id`). Any
-- existing table that lacks `trader_id` is renamed to `<name>_legacy` so
-- its data is preserved and the new tables can be created cleanly.
-- Drop the `_legacy` tables manually once you're sure they're not needed.

do $$
declare
  t text;
begin
  foreach t in array array['products', 'sales', 'expenses', 'credits'] loop
    if exists (
      select from information_schema.tables
      where table_schema = 'public' and table_name = t
    ) and not exists (
      select from information_schema.columns
      where table_schema = 'public'
        and table_name = t
        and column_name = 'trader_id'
    ) then
      execute format(
        'alter table public.%I rename to %I', t, t || '_legacy');
    end if;
  end loop;
end $$;

create table if not exists public.products (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  name text not null,
  unit text not null,
  stock integer not null default 0,
  buy_price integer not null,
  sell_price integer not null,
  low_stock_threshold integer not null default 10,
  updated_at timestamptz not null default now(),
  deleted boolean not null default false,
  received_at timestamptz not null default now()
);

create table if not exists public.sales (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  product_id uuid not null,
  qty numeric(12, 2) not null check (qty > 0), -- halves: 0.5 bottle
  unit_price integer not null,
  total integer not null,
  method text not null check (method in ('cash', 'transfer', 'pos', 'credit')),
  fulfilment text not null check (fulfilment in ('walkIn', 'delivery')),
  customer_name text,
  location text,
  sold_at timestamptz not null, -- device clock at sale time
  received_at timestamptz not null default now()
);

create table if not exists public.expenses (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  description text not null,
  amount integer not null,
  category text not null
    check (category in ('delivery', 'stock', 'rent', 'transport', 'other')),
  spent_on timestamptz not null,
  updated_at timestamptz not null default now(),
  deleted boolean not null default false,
  received_at timestamptz not null default now()
);

-- v2 addition for projects provisioned before expenses became deletable.
alter table public.expenses
  add column if not exists deleted boolean not null default false;

-- v3 addition: sales snapshot the buy price for profit reporting. Nullable —
-- sales recorded before v3 have no cost and their profit renders as "—".
-- Run this BEFORE shipping v3 clients, or their outbox pushes will retry
-- until the column exists.
alter table public.sales
  add column if not exists unit_cost integer;

-- v4 addition: discounted sales keep the normal sell price for display
-- ("₦X off ₦Y"). Null when the sale went for the normal price. Run BEFORE
-- shipping v4 clients, same as unit_cost.
alter table public.sales
  add column if not exists list_price integer;

-- v8 addition: half-bottle sales. qty becomes a decimal so a trader can sell
-- 0.5 of a bottle. Run BEFORE shipping v8 clients: they send whole quantities
-- as plain integers, which an integer column still takes, but a 0.5 sale
-- stays queued on the phone until this has run. Re-running is a no-op.
alter table public.sales
  alter column qty type numeric(12, 2);

create table if not exists public.credits (
  sale_id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  customer_name text not null,
  amount integer not null,
  product text not null default '', -- display line, e.g. "Palm Oil (25L) × 2"
  status text not null default 'owed' check (status in ('owed', 'paid')),
  sold_at timestamptz,
  paid_at timestamptz,
  updated_at timestamptz not null default now(),
  received_at timestamptz not null default now()
);

-- Report queries and delta pulls (Backend Plan §3).
create index if not exists sales_trader_sold_at_idx
  on public.sales (trader_id, sold_at);
create index if not exists products_trader_updated_at_idx
  on public.products (trader_id, updated_at);
create index if not exists expenses_trader_updated_at_idx
  on public.expenses (trader_id, updated_at);
create index if not exists credits_trader_updated_at_idx
  on public.credits (trader_id, updated_at);

-- v6 addition: stock as events rather than a running total.
--
-- A running total cannot survive two devices. Each pushes the absolute value
-- it arrived at, so whichever writes last wins and the other device's sales
-- vanish from the count — two phones on one stall selling 2 and 3 from a
-- stock of 42 both push a total, and the books end up at 40 or 39 when the
-- truth is 37. Deltas and sales are facts that merge by union, so any set of
-- devices that has seen the same events computes the same stock.
--
-- products.stock is left in place but is no longer written by clients: it is
-- derived on the device now. Treat it as dead.
create table if not exists public.stock_adjustments (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  product_id uuid not null,
  delta numeric not null, -- signed: positive in, negative out; halves allowed
  reason text not null default 'opening',
  created_at timestamptz not null,
  received_at timestamptz not null default now()
);

create index if not exists stock_adjustments_trader_product_idx
  on public.stock_adjustments (trader_id, product_id);

alter table public.stock_adjustments enable row level security;

drop policy if exists "traders manage own stock adjustments"
  on public.stock_adjustments;
create policy "traders manage own stock adjustments"
  on public.stock_adjustments
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

-- v9 addition: numbered receipts. A receipt holds only what its sales cannot
-- say: the number the customer was given ("7K3F-0042": a per-phone code and
-- that phone's own counter, so offline phones never clash) and the money
-- taken at the till. Items and totals are read from the sales pointing here.
--
-- receipt_no is deliberately NOT unique. A refused insert would sit at the
-- head of the phone's outbox and hold up every sale behind it; a duplicate
-- number (two phones drawing the same 4-character code) is far less harm.
-- Run BEFORE shipping v9 clients: their sales carry receipt_id, and a sale
-- pushed before this column exists is refused.
create table if not exists public.receipts (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  receipt_no text not null,
  amount_paid integer not null,      -- whole naira; 0 on a credit sale
  sold_at timestamptz not null,      -- device clock at sale time
  received_at timestamptz not null default now()
);

alter table public.sales add column if not exists receipt_id uuid;

create index if not exists receipts_trader_sold_at_idx
  on public.receipts (trader_id, sold_at);
create index if not exists sales_receipt_idx on public.sales (receipt_id);

-- v10 addition: the business printed at the top of every receipt. One row
-- per trader, and its id IS the trader's id: two phones that both set the
-- profile up offline write the same row instead of clashing, and the key
-- stays named `id`, which the sync code pages and patches on. Phones first
-- create the row (first writer wins) and then update it, so the most recent
-- save is the one that sticks. The logo stays on the phone and is not here.
-- Run BEFORE shipping v10 clients.
create table if not exists public.business_profiles (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  name text not null,
  phone text,
  updated_at timestamptz not null default now(),
  received_at timestamptz not null default now(),
  constraint business_profiles_one_per_trader check (id = trader_id)
);

-- v11 addition: manager mode.
--
-- Sales can be corrected and deleted. A deletion is a flag, so it syncs like
-- any other change; updated_at is null until the first edit.
alter table public.sales
  add column if not exists deleted boolean not null default false;
alter table public.sales
  add column if not exists updated_at timestamptz;

-- Stock can be reduced by halves. Plain numeric, with no fixed scale, so a
-- whole number still reads back as 5 and not 5.00: phones on an older build
-- only understand whole numbers here. Re-running is a no-op.
alter table public.stock_adjustments
  alter column delta type numeric;

-- The manager PIN, shared by every phone on the account. One row per trader,
-- keyed by the trader's id like business_profiles. pin_hash is a salted hash,
-- never the PIN; null means no PIN is set.
--
-- The PIN is a lock on the app's screens, not a server permission: staff and
-- manager share one sign-in, so the server cannot tell them apart.
-- Run BEFORE shipping v11 clients: they pull this table on every sync.
create table if not exists public.manager_settings (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  pin_hash text,
  updated_at timestamptz not null default now(),
  received_at timestamptz not null default now(),
  constraint manager_settings_one_per_trader check (id = trader_id)
);

-- v12 addition: credit payments and expenses as they were recorded, for the
-- history. Run BEFORE shipping v12 clients: they pull this table on every
-- sync. An existing project can run activity-log.sql alone instead. Its
-- policies further down allow reading and adding only: a log that a phone
-- could rewrite would not be worth much.
create table if not exists public.activity_log (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  kind text not null,                -- creditPaid, expenseAdded, and so on
  amount integer not null,           -- whole naira
  title text not null,               -- the customer, or what the expense was
  phone text not null,               -- the shop phone it was recorded on
  ref_id uuid not null,              -- the payment, or the expense
  created_at timestamptz not null,   -- device clock
  received_at timestamptz not null default now()
);

-- v13 and v14 addition: credits paid in parts. Run BEFORE shipping v13 clients: they
-- pull credit_payments on every sync. An existing project can run
-- credit-payments.sql alone instead.
--
-- paid_now is naira paid at the till on a credit sale, and paid_now_method how
-- it was paid; only the rest is owed.
-- customer_phone is optional.
alter table public.sales
  add column if not exists paid_now integer check (paid_now >= 0);
alter table public.sales
  add column if not exists paid_now_method text
  check (paid_now_method in ('cash', 'transfer', 'pos'));
alter table public.credits
  add column if not exists customer_phone text;

-- One row per payment. What is left to pay is the credit's amount less these,
-- worked out on the phone, so payments two phones took offline add together. A
-- deletion is a flag, so it syncs like any other change.
create table if not exists public.credit_payments (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  sale_id uuid not null,             -- the credit it pays off
  amount integer not null check (amount > 0), -- whole naira
  phone text not null,               -- the shop phone it was recorded on
  paid_at timestamptz not null,      -- device clock
  updated_at timestamptz not null default now(),
  deleted boolean not null default false,
  received_at timestamptz not null default now()
);

-- How it was paid. Added on its own, so that a project whose table was made by
-- an earlier version of this gets it too.
alter table public.credit_payments
  add column if not exists method text not null default 'cash'
  check (method in ('cash', 'transfer', 'pos'));

-- v5 addition: a true server-clock watermark, for delta pulls.
--
-- Neither existing column can serve as a pull cursor. `received_at` is a
-- column default, and Postgres has no ON UPDATE for defaults, so it fires on
-- insert only and silently misses every edit. `updated_at` is the *device*
-- clock, supplied in the client payload, so two phones with skewed clocks
-- order writes wrongly and one badly-set clock can hide rows from a pull
-- indefinitely.
--
-- So pulls key on `server_updated_at`: written by the server on both insert
-- and update, and never trusted from the payload. Run BEFORE shipping any
-- client that pulls.
--
-- Existing rows take the migration timestamp. That is harmless today because
-- nothing pulls yet, so every device's first pull starts from epoch anyway.
create or replace function public.touch_server_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.server_updated_at = now();
  return new;
end;
$$;

do $$
declare
  t text;
  pk text;
begin
  foreach t in array array['products', 'sales', 'expenses', 'credits',
                           'stock_adjustments', 'receipts',
                           'business_profiles', 'manager_settings',
                           'activity_log', 'credit_payments'] loop
    -- credits are keyed on the sale they belong to; everything else on id.
    pk := case when t = 'credits' then 'sale_id' else 'id' end;

    execute format(
      'alter table public.%I add column if not exists server_updated_at '
      'timestamptz not null default now()', t);

    execute format(
      'drop trigger if exists %I on public.%I',
      t || '_touch_server_updated_at', t);
    execute format(
      'create trigger %I before insert or update on public.%I '
      'for each row execute function public.touch_server_updated_at()',
      t || '_touch_server_updated_at', t);

    -- The cursor index. The existing indexes are on updated_at / sold_at,
    -- which a delta pull does not key on.
    --
    -- The primary key is part of it as a tie-breaker, not for lookup speed.
    -- now() is transaction time, so every row written by one transaction
    -- shares a server_updated_at — recording a sale stamps the sale, the
    -- product and the credit identically. A pull paginating on the timestamp
    -- alone would then either skip the rest of a tied group when a batch
    -- boundary lands inside it, or fetch it forever. Ordering by
    -- (server_updated_at, pk) is total, so the pull can page on the pair.
    execute format(
      'create index if not exists %I '
      'on public.%I (trader_id, server_updated_at, %I)',
      t || '_trader_server_updated_idx', t, pk);
  end loop;
end $$;

-- Row-level security: every query is filtered by the trader's auth uid.
alter table public.products enable row level security;
alter table public.sales enable row level security;
alter table public.expenses enable row level security;
alter table public.credits enable row level security;
alter table public.receipts enable row level security;
alter table public.business_profiles enable row level security;
alter table public.manager_settings enable row level security;
alter table public.activity_log enable row level security;
alter table public.credit_payments enable row level security;
revoke all on public.credit_payments from anon;
grant select, insert, update on public.credit_payments to authenticated;

drop policy if exists "traders manage own products" on public.products;
create policy "traders manage own products" on public.products
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own sales" on public.sales;
create policy "traders manage own sales" on public.sales
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own expenses" on public.expenses;
create policy "traders manage own expenses" on public.expenses
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own credits" on public.credits;
create policy "traders manage own credits" on public.credits
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own receipts" on public.receipts;
create policy "traders manage own receipts" on public.receipts
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own profile" on public.business_profiles;
create policy "traders manage own profile" on public.business_profiles
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders manage own manager settings"
  on public.manager_settings;
create policy "traders manage own manager settings"
  on public.manager_settings
  for all to authenticated
  using (trader_id = (select auth.uid()))
  with check (trader_id = (select auth.uid()));

drop policy if exists "traders read own activity" on public.activity_log;
create policy "traders read own activity" on public.activity_log
  for select to authenticated
  using (trader_id = (select auth.uid()));

drop policy if exists "traders add own activity" on public.activity_log;
create policy "traders add own activity" on public.activity_log
  for insert to authenticated
  with check (trader_id = (select auth.uid()));

-- No delete policy: deleting a payment in the app sets its deleted flag.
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
