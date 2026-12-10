-- ТЕПЛИЦА PRO / 008_sync_server_primitives.sql
-- Server-side primitives for incremental sync. Draft foundation; validate on PostgreSQL
-- before applying. Payloads are intentionally NOT copied into this log: clients fetch
-- current rows through their ordinary RLS policies.
begin;

create table if not exists public.sync_command_receipts (
  organization_id uuid not null references public.organizations(id) on delete cascade,
  event_id uuid not null,
  actor_user_id uuid not null references auth.users(id),
  command_type text not null check (length(trim(command_type)) between 1 and 100),
  result jsonb,
  accepted_at timestamptz not null default now(),
  primary key (organization_id, event_id)
);

create index if not exists sync_receipts_actor_time_idx
  on public.sync_command_receipts(organization_id, actor_user_id, accepted_at desc);

alter table public.sync_command_receipts enable row level security;
create policy sync_receipts_read_own on public.sync_command_receipts
  for select to authenticated
  using (public.is_org_member(organization_id) and actor_user_id = auth.uid());
revoke all on public.sync_command_receipts from anon, authenticated;
grant select on public.sync_command_receipts to authenticated;

create table if not exists public.sync_change_log (
  change_id bigint generated always as identity primary key,
  organization_id uuid not null references public.organizations(id) on delete cascade,
  table_name text not null,
  record_id uuid not null,
  operation text not null check (operation in ('insert','update','delete')),
  changed_by uuid references auth.users(id),
  changed_at timestamptz not null default clock_timestamp()
);
create index if not exists sync_change_log_org_cursor_idx
  on public.sync_change_log(organization_id, change_id);

alter table public.sync_change_log enable row level security;
create policy sync_change_log_read_member on public.sync_change_log
  for select to authenticated using (public.is_org_member(organization_id));
revoke all on public.sync_change_log from anon, authenticated;
grant select on public.sync_change_log to authenticated;

create or replace function public.capture_sync_change()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_org uuid;
  v_id uuid;
  v_operation text;
begin
  if TG_OP = 'DELETE' then
    v_org := OLD.organization_id;
    v_id := OLD.id;
    v_operation := 'delete';
  else
    v_org := NEW.organization_id;
    v_id := NEW.id;
    v_operation := lower(TG_OP);
  end if;

  if v_org is null or v_id is null then
    raise exception 'Sync-tracked rows require organization_id and UUID id';
  end if;

  -- Serialize change-log allocation per tenant until transaction commit. Without this,
  -- sequence values can commit out of order and a client cursor could skip a late commit.
  perform pg_advisory_xact_lock(hashtextextended(v_org::text, 0));

  insert into public.sync_change_log(
    organization_id, table_name, record_id, operation, changed_by
  ) values (v_org, TG_TABLE_NAME, v_id, v_operation, auth.uid());

  if TG_OP = 'DELETE' then return OLD; end if;
  return NEW;
end;
$$;
revoke all on function public.capture_sync_change() from public, anon, authenticated;

-- Only tenant-scoped tables with UUID id + organization_id are tracked here.
do $$
declare t text;
begin
  foreach t in array array[
    'greenhouses','greenhouse_zones','crops','crop_varieties','batches',
    'agricultural_products','agronomy_operations','treatment_safety',
    'warehouses','inventory_items','inventory_movements','harvest_lots',
    'customers','sales','sale_lines','payments','expenses',
    'employee_profiles','tasks','payroll_accruals','payroll_payments',
    'notes_and_attachments'
  ] loop
    execute format('drop trigger if exists sync_change_capture on public.%I', t);
    execute format(
      'create trigger sync_change_capture after insert or update or delete on public.%I for each row execute function public.capture_sync_change()',
      t
    );
  end loop;
end;
$$;

comment on table public.sync_change_log is
  'Monotonic change cursor only; clients must fetch row contents through normal RLS-protected table queries.';
comment on table public.sync_command_receipts is
  'Idempotency receipt registry. Direct client writes are revoked; trusted command RPCs must own insertion.';

commit;
