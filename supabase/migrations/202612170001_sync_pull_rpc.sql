-- ТЕПЛИЦА PRO / 009_sync_pull_rpc.sql
-- Bounded tenant-scoped change feed. Row contents are never returned here;
-- clients must re-fetch each entity through ordinary RLS-protected queries.
begin;

create or replace function public.get_sync_changes(
  p_organization_id uuid,
  p_after_change_id bigint default 0,
  p_limit integer default 200
)
returns table (
  change_id bigint,
  table_name text,
  record_id uuid,
  operation text,
  changed_by uuid,
  changed_at timestamptz
)
language plpgsql
stable
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_limit integer;
begin
  if auth.uid() is null then
    raise exception 'Authentication required' using errcode = '42501';
  end if;
  if p_organization_id is null or not public.is_org_member(p_organization_id) then
    raise exception 'Organization membership required' using errcode = '42501';
  end if;
  if p_after_change_id is null or p_after_change_id < 0 then
    raise exception 'Invalid sync cursor' using errcode = '22023';
  end if;

  v_limit := least(greatest(coalesce(p_limit, 200), 1), 500);

  return query
    select l.change_id, l.table_name, l.record_id, l.operation,
           l.changed_by, l.changed_at
    from public.sync_change_log l
    where l.organization_id = p_organization_id
      and l.change_id > p_after_change_id
    order by l.change_id
    limit v_limit;
end;
$$;

revoke all on function public.get_sync_changes(uuid,bigint,integer) from public, anon;
grant execute on function public.get_sync_changes(uuid,bigint,integer) to authenticated;

comment on function public.get_sync_changes(uuid,bigint,integer) is
  'Returns a bounded tenant-scoped change feed only. Entity data must be fetched separately through RLS-protected queries.';

commit;
