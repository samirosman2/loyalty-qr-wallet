-- Apply after slice2b_brand_onboarding.sql.
begin;

alter table public.shops add column if not exists address text;
alter table public.brand_members add column if not exists is_active boolean not null default true;

do $$
begin
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.brand_members'::regclass and conname = 'brand_members_owner_active') then
    alter table public.brand_members add constraint brand_members_owner_active check (role <> 'owner' or is_active);
  end if;
end;
$$;

create or replace function public.slice2c_is_owner(p_brand_id uuid, p_user_id uuid)
returns boolean language sql security definer set search_path = ''
as $$
  select exists (
    select 1 from public.loyalty_brands b join public.brand_members m on m.brand_id = b.id
    where b.id = p_brand_id and b.owner_user_id = p_user_id and m.user_id = p_user_id
      and m.role = 'owner' and m.is_active
  );
$$;

create or replace function public.create_merchant_branch(
  p_user_id uuid, p_name text, p_slug text, p_description text default null, p_brand_id uuid default null
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_brand_id uuid := p_brand_id; v_max integer; v_count bigint; v_shop public.shops%rowtype; v_email text;
begin
  if v_brand_id is null then
    insert into public.loyalty_brands (owner_user_id, name, slug, plan_tier, max_branches)
      values (p_user_id, p_name, p_slug, 'starter', 1) returning id into v_brand_id;
    insert into public.brand_members (brand_id, user_id, role) values (v_brand_id, p_user_id, 'owner');
  else
    select max_branches into v_max from public.loyalty_brands where id = v_brand_id for no key update;
    if not found or not public.slice2c_is_owner(v_brand_id, p_user_id) then return jsonb_build_object('status', 'forbidden'); end if;
    select count(*) into v_count from public.shops where brand_id = v_brand_id and is_active;
    if v_count >= v_max then return jsonb_build_object('status', 'branch_limit'); end if;
  end if;
  if nullif(btrim(p_description), '') is null then
    insert into public.shops (owner_user_id, brand_id, name, slug)
      values (p_user_id, v_brand_id, p_name, p_slug) returning * into v_shop;
  else
    insert into public.shops (owner_user_id, brand_id, name, slug, description)
      values (p_user_id, v_brand_id, p_name, p_slug, btrim(p_description)) returning * into v_shop;
  end if;
  select email into v_email from auth.users where id = p_user_id;
  insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type)
    values (v_brand_id, v_shop.id, p_user_id, v_email, 'branch_created');
  return jsonb_build_object('status', 'success', 'shop', to_jsonb(v_shop));
end;
$$;

create or replace function public.slice2c_dashboard(p_brand_id uuid, p_user_id uuid)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if not public.slice2c_is_owner(p_brand_id, p_user_id) then return null; end if;
  select jsonb_build_object(
    'brand', to_jsonb(b),
    'active_branches', (select count(*) from public.shops s where s.brand_id = b.id and s.is_active),
    'customers', (select count(distinct c.customer_id) from public.loyalty_cards c join public.shops s on s.id = c.shop_id where s.brand_id = b.id),
    'spend_eur', (select coalesce(sum(t.purchase_amount), 0) from public.point_transactions t join public.shops s on s.id = t.shop_id where s.brand_id = b.id and t.currency = 'EUR'),
    'points_issued', (select coalesce(sum(t.points_delta), 0) from public.point_transactions t join public.shops s on s.id = t.shop_id where s.brand_id = b.id and t.type = 'earn'),
    'points_redeemed', (select coalesce(-sum(t.points_delta), 0) from public.point_transactions t join public.shops s on s.id = t.shop_id where s.brand_id = b.id and t.type = 'redeem'),
    'active_vouchers', (select count(*) from public.customer_vouchers v where v.brand_id = b.id and v.status = 'active' and v.expires_at > now()),
    'shops', coalesce((select jsonb_agg(jsonb_build_object(
      'id', s.id, 'name', s.name, 'slug', s.slug, 'branch_code', s.branch_code,
      'address', s.address, 'is_active', s.is_active,
      'manager_count', (select count(*) from public.brand_members m where m.brand_id = b.id and m.role = 'manager' and m.is_active and m.assigned_shop_id = s.id)
    ) order by s.created_at, s.id) from public.shops s where s.brand_id = b.id), '[]'::jsonb),
    'managers', coalesce((select jsonb_agg(jsonb_build_object(
      'id', m.id, 'user_id', m.user_id, 'email', u.email, 'assigned_shop_id', m.assigned_shop_id, 'is_active', m.is_active
    ) order by m.created_at, m.id) from public.brand_members m join auth.users u on u.id = m.user_id
      where m.brand_id = b.id and m.role = 'manager'), '[]'::jsonb)
  ) into v_result from public.loyalty_brands b where b.id = p_brand_id;
  return v_result;
end;
$$;

create or replace function public.slice2c_save_branch(
  p_brand_id uuid, p_user_id uuid, p_actor_email text, p_shop_id uuid,
  p_name text, p_slug text, p_branch_code text, p_address text, p_is_active boolean
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_shop public.shops%rowtype; v_limit integer; v_count bigint; v_event text; v_before jsonb;
begin
  select max_branches into v_limit from public.loyalty_brands where id = p_brand_id for no key update;
  if not found or not public.slice2c_is_owner(p_brand_id, p_user_id) then return jsonb_build_object('status', 'forbidden'); end if;
  if p_shop_id is null then
    v_event := 'branch_created';
  else
    select * into v_shop from public.shops where id = p_shop_id and brand_id = p_brand_id for update;
    if not found then return jsonb_build_object('status', 'not_found'); end if;
    v_before := jsonb_build_object('name', v_shop.name, 'slug', v_shop.slug, 'branch_code', v_shop.branch_code, 'address', v_shop.address, 'is_active', v_shop.is_active);
    v_event := case when v_shop.is_active is distinct from p_is_active
      then case when p_is_active then 'branch_activated' else 'branch_deactivated' end else 'branch_updated' end;
  end if;
  if p_is_active and (p_shop_id is null or not v_shop.is_active) then
    select count(*) into v_count from public.shops where brand_id = p_brand_id and is_active;
    if v_count >= v_limit then return jsonb_build_object('status', 'branch_limit'); end if;
  end if;
  if nullif(btrim(p_name), '') is null or nullif(btrim(p_slug), '') is null or p_is_active is null then
    return jsonb_build_object('status', 'invalid');
  end if;
  if p_shop_id is null then
    insert into public.shops (brand_id, owner_user_id, name, slug, branch_code, address, is_active)
    values (p_brand_id, p_user_id, p_name, p_slug, p_branch_code, p_address, p_is_active) returning * into v_shop;
  else
    update public.shops set name = p_name, slug = p_slug, branch_code = p_branch_code,
      address = p_address, is_active = p_is_active where id = p_shop_id returning * into v_shop;
  end if;
  insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
    values (p_brand_id, v_shop.id, p_user_id, p_actor_email, v_event,
      jsonb_build_object('before', v_before, 'after', jsonb_build_object('name', v_shop.name, 'slug', v_shop.slug,
        'branch_code', v_shop.branch_code, 'address', v_shop.address, 'is_active', v_shop.is_active)));
  return jsonb_build_object('status', 'success', 'shop', to_jsonb(v_shop));
end;
$$;

create or replace function public.slice2c_save_manager(
  p_brand_id uuid, p_actor uuid, p_actor_email text, p_member_id uuid,
  p_manager_user_id uuid, p_shop_id uuid, p_active boolean
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_member public.brand_members%rowtype; v_event text; v_old_shop uuid; v_old_active boolean;
begin
  perform 1 from public.loyalty_brands where id = p_brand_id for no key update;
  if not found or not public.slice2c_is_owner(p_brand_id, p_actor) then return jsonb_build_object('status', 'forbidden'); end if;
  if p_active is null or p_shop_id is null or not exists (select 1 from public.shops where id = p_shop_id and brand_id = p_brand_id) then
    return jsonb_build_object('status', 'invalid_branch');
  end if;
  if p_member_id is null then
    if p_manager_user_id is null then return jsonb_build_object('status', 'invalid'); end if;
    insert into public.brand_members (brand_id, user_id, role, assigned_shop_id, is_active)
      values (p_brand_id, p_manager_user_id, 'manager', p_shop_id, p_active) returning * into v_member;
    v_event := 'manager_created';
  else
    select * into v_member from public.brand_members
      where id = p_member_id and brand_id = p_brand_id and role = 'manager' for update;
    if not found then return jsonb_build_object('status', 'not_found'); end if;
    v_old_shop := v_member.assigned_shop_id;
    v_old_active := v_member.is_active;
    v_event := case when v_member.is_active is distinct from p_active
      then case when p_active then 'manager_activated' else 'manager_deactivated' end
      when v_member.assigned_shop_id is distinct from p_shop_id then 'manager_reassigned' else 'manager_updated' end;
    update public.brand_members set assigned_shop_id = p_shop_id, is_active = p_active
      where id = p_member_id returning * into v_member;
  end if;
  insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
    values (p_brand_id, p_shop_id, p_actor, p_actor_email, v_event, jsonb_build_object(
      'manager_user_id', v_member.user_id, 'previous_shop_id', v_old_shop, 'previous_active', v_old_active, 'active', p_active));
  return jsonb_build_object('status', 'success');
end;
$$;

create or replace function public.slice2c_save_settings(
  p_brand_id uuid, p_user_id uuid, p_actor_email text, p_legal_name text, p_address text,
  p_phone text, p_contact_email text, p_logo_url text, p_primary_color text, p_secondary_color text
)
returns boolean language plpgsql security definer set search_path = ''
as $$
begin
  perform 1 from public.loyalty_brands where id = p_brand_id for no key update;
  if not found or not public.slice2c_is_owner(p_brand_id, p_user_id) then return false; end if;
  update public.loyalty_brands set legal_name = p_legal_name, address = p_address, phone = p_phone,
    contact_email = p_contact_email, logo_url = p_logo_url, primary_color = p_primary_color,
    secondary_color = p_secondary_color where id = p_brand_id;
  insert into public.audit_logs (brand_id, actor_user_id, actor_email, event_type)
    values (p_brand_id, p_user_id, p_actor_email, 'brand_settings_updated');
  return true;
end;
$$;

create or replace function public.process_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid, p_note text,
  p_purchase_amount numeric, p_bill_reference text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shop public.shops%rowtype;
  v_card public.loyalty_cards%rowtype;
  v_existing public.point_transactions%rowtype;
  v_event public.point_event_idempotency%rowtype;
  v_balance integer;
  v_amount numeric := coalesce(p_purchase_amount, 0);
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    raise exception 'INVALID_POINT_EVENT';
  end if;
  if v_amount < 0 or v_amount > 99999999.99 or v_amount <> round(v_amount, 2) or v_amount = 'NaN'::numeric then
    return jsonb_build_object('status', 'invalid_purchase_amount');
  end if;
  select * into v_shop from public.shops where id = p_shop_id for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;
  if not v_shop.is_active or v_shop.brand_id is null then
    return jsonb_build_object('status', 'branch_not_active');
  end if;
  perform 1 from public.brand_members
  where brand_id = v_shop.brand_id and user_id = p_user_id and is_active
    and (role = 'owner' or (role = 'manager' and assigned_shop_id = p_shop_id))
  for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;

  select c.* into v_card
  from public.loyalty_cards c join public.shops s on s.id = c.shop_id
  where c.card_code = p_card_code and s.brand_id = v_shop.brand_id
  for share of c, s;
  if not found then return jsonb_build_object('status', 'card_not_found'); end if;
  if v_card.status <> 'active' then
    return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id);
  end if;
  if p_type is null or p_type not in ('earn', 'redeem', 'adjust') or p_delta is null or p_delta = 0
    or (p_type = 'earn' and p_delta < 0) or (p_type = 'redeem' and p_delta > 0) then
    return jsonb_build_object('status', 'invalid_type');
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key, 0));
  select * into v_event from public.point_event_idempotency where idempotency_key = p_idempotency_key;
  if found then
    select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
    if not found or v_event.brand_id is distinct from v_shop.brand_id
      or v_event.shop_id is distinct from p_shop_id or v_event.customer_id is distinct from v_card.customer_id
      or v_event.delta is distinct from p_delta or v_existing.card_id is distinct from v_card.id
      or v_existing.type is distinct from p_type or v_existing.reward_id is distinct from p_reward_id
      or v_existing.performed_by is distinct from p_user_id or v_existing.note is distinct from p_note
      or coalesce(v_existing.purchase_amount, 0) is distinct from v_amount
      or v_existing.bill_reference is distinct from p_bill_reference then
      return jsonb_build_object('status', 'idempotency_conflict');
    end if;
    return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_event.resulting_balance);
  end if;
  if exists (select 1 from public.point_transactions where idempotency_key = p_idempotency_key) then
    return jsonb_build_object('status', 'idempotency_conflict');
  end if;

  if p_type = 'redeem' then
    perform 1 from public.rewards r join public.shops s on s.id = r.shop_id
    where r.id = p_reward_id and r.is_active = true and s.brand_id = v_shop.brand_id
      and r.points_required = -p_delta
    for share of r;
    if not found then return jsonb_build_object('status', 'invalid_reward'); end if;
  end if;

  begin
    v_balance := public.apply_brand_point_event(v_shop.brand_id, p_shop_id, v_card.customer_id, p_delta, p_idempotency_key);
  exception when raise_exception then
    if sqlerrm = 'INSUFFICIENT_POINTS' then
      return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id);
    end if;
    raise;
  end;
  insert into public.point_transactions
    (shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note, purchase_amount, bill_reference)
  values
    (p_shop_id, v_card.id, p_reward_id, p_type, p_delta, p_idempotency_key, p_user_id, p_note, v_amount, p_bill_reference);
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_balance);
end;
$$;

create or replace function public.slice2c_audit_point_transaction()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_brand uuid; v_email text;
begin
  select brand_id into v_brand from public.shops where id = new.shop_id;
  if v_brand is null then return new; end if;
  if new.type in ('earn', 'redeem') then
    select email into v_email from auth.users where id = new.performed_by;
    insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
      values (v_brand, new.shop_id, new.performed_by, v_email,
        case when new.type = 'earn' then 'point_earn' else 'point_redeem' end,
        jsonb_build_object('transaction_id', new.id, 'points_delta', new.points_delta));
  end if;
  return new;
end;
$$;

do $$
begin
  if not exists (select 1 from pg_catalog.pg_trigger where tgrelid = 'public.point_transactions'::regclass and tgname = 'slice2c_point_audit' and not tgisinternal) then
    create trigger slice2c_point_audit before insert on public.point_transactions
      for each row execute function public.slice2c_audit_point_transaction();
  end if;
end;
$$;

revoke all on function public.slice2c_is_owner(uuid, uuid) from public, anon, authenticated;
revoke all on function public.create_merchant_branch(uuid, text, text, text, uuid) from public, anon, authenticated;
revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) from public, anon, authenticated;
revoke all on function public.slice2c_dashboard(uuid, uuid) from public, anon, authenticated;
revoke all on function public.slice2c_save_branch(uuid, uuid, text, uuid, text, text, text, text, boolean) from public, anon, authenticated;
revoke all on function public.slice2c_save_manager(uuid, uuid, text, uuid, uuid, uuid, boolean) from public, anon, authenticated;
revoke all on function public.slice2c_save_settings(uuid, uuid, text, text, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.slice2c_audit_point_transaction() from public, anon, authenticated;
grant execute on function public.slice2c_is_owner(uuid, uuid) to service_role;
grant execute on function public.create_merchant_branch(uuid, text, text, text, uuid) to service_role;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) to service_role;
grant execute on function public.slice2c_dashboard(uuid, uuid) to service_role;
grant execute on function public.slice2c_save_branch(uuid, uuid, text, uuid, text, text, text, text, boolean) to service_role;
grant execute on function public.slice2c_save_manager(uuid, uuid, text, uuid, uuid, uuid, boolean) to service_role;
grant execute on function public.slice2c_save_settings(uuid, uuid, text, text, text, text, text, text, text, text) to service_role;

commit;
