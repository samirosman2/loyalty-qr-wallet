-- Run once before deploying the brand-aware scan flow. Existing brand balances
-- take precedence over legacy card balances; reconcile those separately.
begin;

insert into public.customer_brand_balances (brand_id, customer_id, points_balance, lifetime_points)
select s.brand_id, c.customer_id, sum(c.points_balance)::integer, sum(c.points_balance)::integer
from public.loyalty_cards c
join public.shops s on s.id = c.shop_id
where s.brand_id is not null
group by s.brand_id, c.customer_id
on conflict (brand_id, customer_id) do nothing;

create or replace function public.apply_brand_point_event(
  p_brand_id uuid,
  p_shop_id uuid,
  p_customer_id uuid,
  p_delta integer,
  p_idempotency_key text default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_existing public.point_event_idempotency%rowtype;
  v_balance integer;
begin
  if p_delta is null then
    raise exception 'INVALID_POINT_EVENT';
  end if;
  if p_delta = 0 then
    select points_balance into v_balance from public.customer_brand_balances
    where brand_id = p_brand_id and customer_id = p_customer_id;
    return coalesce(v_balance, 0);
  end if;

  if p_idempotency_key is not null and btrim(p_idempotency_key) <> '' then
    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key, 0));
    select * into v_existing from public.point_event_idempotency
    where idempotency_key = p_idempotency_key;
    if found then
      if v_existing.brand_id is distinct from p_brand_id
        or v_existing.shop_id is distinct from p_shop_id
        or v_existing.customer_id is distinct from p_customer_id
        or v_existing.delta is distinct from p_delta then
        raise exception 'IDEMPOTENCY_CONFLICT';
      end if;
      return v_existing.resulting_balance;
    end if;
  end if;

  perform 1 from public.shops
  where id = p_shop_id and brand_id = p_brand_id and is_active = true;
  if not found then
    raise exception 'INVALID_BRANCH';
  end if;

  if p_delta < 0 then
    update public.customer_brand_balances
    set points_balance = points_balance + p_delta, updated_at = now()
    where brand_id = p_brand_id and customer_id = p_customer_id
      and points_balance + p_delta >= 0
    returning points_balance into v_balance;
    if not found then
      raise exception 'INSUFFICIENT_POINTS';
    end if;
  else
    insert into public.customer_brand_balances (brand_id, customer_id, points_balance, lifetime_points)
    values (p_brand_id, p_customer_id, p_delta, p_delta)
    on conflict (brand_id, customer_id) do update
    set points_balance = public.customer_brand_balances.points_balance + p_delta,
        lifetime_points = public.customer_brand_balances.lifetime_points + p_delta,
        updated_at = now()
    returning points_balance into v_balance;
  end if;

  if p_idempotency_key is not null and btrim(p_idempotency_key) <> '' then
    insert into public.point_event_idempotency
      (idempotency_key, brand_id, shop_id, customer_id, delta, resulting_balance)
    values (p_idempotency_key, p_brand_id, p_shop_id, p_customer_id, p_delta, v_balance);
  end if;
  return v_balance;
end;
$$;

create or replace function public.process_brand_scan(
  p_user_id uuid,
  p_shop_id uuid,
  p_card_code text,
  p_type text,
  p_delta integer,
  p_idempotency_key text,
  p_reward_id uuid default null,
  p_note text default null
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
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    raise exception 'INVALID_POINT_EVENT';
  end if;
  select * into v_shop from public.shops where id = p_shop_id for share;
  if not found or v_shop.owner_user_id is distinct from p_user_id then
    return jsonb_build_object('status', 'forbidden');
  end if;
  if not v_shop.is_active or v_shop.brand_id is null then
    return jsonb_build_object('status', 'branch_not_active');
  end if;

  select c.* into v_card
  from public.loyalty_cards c
  join public.shops s on s.id = c.shop_id
  where c.card_code = p_card_code and s.brand_id = v_shop.brand_id
  for share of c, s;
  if not found then
    return jsonb_build_object('status', 'card_not_found');
  end if;
  if v_card.status <> 'active' then
    return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id);
  end if;
  if p_type not in ('earn', 'redeem', 'adjust') or p_delta is null or p_delta = 0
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
      or v_existing.performed_by is distinct from p_user_id or v_existing.note is distinct from p_note then
      return jsonb_build_object('status', 'idempotency_conflict');
    end if;
    return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_event.resulting_balance);
  end if;
  if exists (select 1 from public.point_transactions where idempotency_key = p_idempotency_key) then
    return jsonb_build_object('status', 'idempotency_conflict');
  end if;

  if p_type = 'redeem' then
    perform 1 from public.rewards r
    join public.shops s on s.id = r.shop_id
    where r.id = p_reward_id and r.is_active = true and s.brand_id = v_shop.brand_id
      and r.points_required = -p_delta
    for share of r;
    if not found then
      return jsonb_build_object('status', 'invalid_reward');
    end if;
  end if;

  begin
    v_balance := public.apply_brand_point_event(
      v_shop.brand_id, p_shop_id, v_card.customer_id, p_delta, p_idempotency_key
    );
  exception when raise_exception then
    if sqlerrm = 'INSUFFICIENT_POINTS' then
      return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id);
    end if;
    raise;
  end;
  insert into public.point_transactions
    (shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note)
  values (p_shop_id, v_card.id, p_reward_id, p_type, p_delta, p_idempotency_key, p_user_id, p_note);
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_balance);
end;
$$;

revoke all on function public.apply_brand_point_event(uuid, uuid, uuid, integer, text) from public, anon, authenticated;
revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text) from public, anon, authenticated;
grant execute on function public.apply_brand_point_event(uuid, uuid, uuid, integer, text) to service_role;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text) to service_role;
commit;
