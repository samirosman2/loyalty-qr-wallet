-- Reconcile duplicate active memberships before applying this migration.
begin;

lock table public.brand_members in share mode;

do $$
begin
  if exists (
    select 1 from public.brand_members
    where is_active = true
    group by user_id having count(*) > 1
  ) then
    raise exception 'Cannot enforce one active brand per user: reconcile duplicate active brand memberships first.';
  end if;
end;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS brand_members_one_active_brand_per_user
  ON public.brand_members (user_id) WHERE is_active = true;

commit;
