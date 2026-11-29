-- Apply to the Supabase database before deploying the merchant dashboard.
-- Only the server's service-role client may supply the authenticated user ID.
create or replace function public.create_merchant_branch(
  p_user_id uuid,
  p_name text,
  p_slug text,
  p_description text default null,
  p_brand_id uuid default null
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_brand_id uuid := p_brand_id;
  v_max_branches integer;
  v_count bigint;
  v_shop public.shops%rowtype;
begin
  if v_brand_id is null then
    insert into public.loyalty_brands (owner_user_id, name, slug, plan_tier, max_branches)
    values (p_user_id, p_name, p_slug, 'starter', 1)
    returning id into v_brand_id;

    insert into public.brand_members (brand_id, user_id, role)
    values (v_brand_id, p_user_id, 'owner');
  else
    select max_branches into v_max_branches
    from public.loyalty_brands
    where id = v_brand_id
    for update;

    if not found then
      return jsonb_build_object('status', 'forbidden');
    end if;

    perform 1 from public.brand_members
    where brand_id = v_brand_id and user_id = p_user_id and role in ('owner', 'manager')
    for share;
    if not found then
      return jsonb_build_object('status', 'forbidden');
    end if;

    select count(*) into v_count
    from public.shops
    where brand_id = v_brand_id and is_active = true;
    if v_count >= v_max_branches then
      return jsonb_build_object('status', 'branch_limit');
    end if;
  end if;

  if nullif(btrim(p_description), '') is null then
    insert into public.shops (owner_user_id, brand_id, name, slug)
    values (p_user_id, v_brand_id, p_name, p_slug)
    returning * into v_shop;
  else
    insert into public.shops (owner_user_id, brand_id, name, slug, description)
    values (p_user_id, v_brand_id, p_name, p_slug, btrim(p_description))
    returning * into v_shop;
  end if;

  return jsonb_build_object('status', 'success', 'shop', to_jsonb(v_shop));
end;
$$;

revoke all on function public.create_merchant_branch(uuid, text, text, text, uuid) from public, anon, authenticated;
grant execute on function public.create_merchant_branch(uuid, text, text, text, uuid) to service_role;
