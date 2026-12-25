-- The log of credit payments and expenses: only what is new, for a project that
-- already has manager mode (manager_settings). A new project runs schema.sql
-- instead, which includes all of this.
--
-- Adds one table and touches nothing else. Safe to run twice. All or nothing:
-- if any line fails, none of it is applied.

begin;

create table if not exists public.activity_log (
  id uuid primary key,
  trader_id uuid not null references auth.users (id) on delete cascade,
  kind text not null,                -- creditPaid, expenseAdded, expenseDeleted
  amount integer not null,           -- whole naira
  title text not null,               -- the customer, or what the expense was
  phone text not null,               -- the shop phone it was recorded on
  ref_id uuid not null,              -- the credit's sale, or the expense
  created_at timestamptz not null,   -- device clock
  received_at timestamptz not null default now()
);

-- Syncing, the same as every other table.
alter table public.activity_log add column if not exists
  server_updated_at timestamptz not null default now();
drop trigger if exists activity_log_touch_server_updated_at on public.activity_log;
create trigger activity_log_touch_server_updated_at
  before insert or update on public.activity_log
  for each row execute function public.touch_server_updated_at();
create index if not exists activity_log_trader_server_updated_idx
  on public.activity_log (trader_id, server_updated_at, id);
alter table public.activity_log enable row level security;

-- Read and add only, so no phone can rewrite the log.
drop policy if exists "traders read own activity" on public.activity_log;
create policy "traders read own activity" on public.activity_log
  for select to authenticated
  using (trader_id = (select auth.uid()));

drop policy if exists "traders add own activity" on public.activity_log;
create policy "traders add own activity" on public.activity_log
  for insert to authenticated
  with check (trader_id = (select auth.uid()));

commit;
