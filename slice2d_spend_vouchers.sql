-- Apply after slice2c_brand_dashboard.sql. Reconcile duplicate receipts before applying.
begin;

lock table public.point_transactions in share row exclusive mode;

do $$
begin
  if exists (
    select 1 from public.point_transactions
    where type = 'earn' and purchase_amount > 0 and nullif(btrim(bill_reference), '') is not null
    group by shop_id, btrim(bill_reference) having count(*) > 1
  ) then
    raise exception 'Slice 2D requires duplicate purchase bill references within each branch to be reconciled';
  end if;
end;
$$;

create unique index if not exists idx_point_transactions_purchase_bill
  on public.point_transactions (shop_id, btrim(bill_reference))
  where type = 'earn' and purchase_amount > 0 and nullif(btrim(bill_reference), '') is not null;

alter table public.customer_vouchers
  add column if not exists source_transaction_id uuid references public.point_transactions(id) on delete set null;
create index if not exists idx_customer_vouchers_rule_window
  on public.customer_vouchers (brand_id, customer_id, rule_id, issued_at desc);
create index if not exists idx_customer_vouchers_source_transaction
  on public.customer_vouchers (source_transaction_id);

create or replace function public.slice2d_save_voucher_rule(
  p_brand_id uuid, p_user_id uuid, p_actor_email text, p_rule_id uuid, p_name text,
  p_min_spend numeric, p_window_days integer, p_discount_type text, p_discount_value numeric,
  p_valid_days integer, p_is_active boolean
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_rule public.spend_voucher_rules%rowtype; v_event text;
begin
  perform 1 from public.loyalty_brands where id = p_brand_id for no key update;
  if not found or not public.slice2c_is_owner(p_brand_id, p_user_id) then return jsonb_build_object('status', 'forbidden'); end if;
  if nullif(btrim(p_name), '') is null or length(btrim(p_name)) > 100 or
    p_min_spend is null or p_min_spend = 'NaN'::numeric or p_min_spend < 0 or p_min_spend > 99999999.99 or p_min_spend <> round(p_min_spend, 2) or
    p_window_days is null or p_window_days < 1 or p_window_days > 3650 or
    p_discount_type is null or p_discount_type not in ('percent', 'fixed') or
    p_discount_value is null or p_discount_value = 'NaN'::numeric or p_discount_value <= 0 or p_discount_value > 99999999.99 or
    p_discount_value <> round(p_discount_value, 2) or (p_discount_type = 'percent' and p_discount_value > 100) or
    p_valid_days is null or p_valid_days < 1 or p_valid_days > 3650 or p_is_active is null then
    return jsonb_build_object('status', 'invalid');
  end if;
  if p_rule_id is null then
    insert into public.spend_voucher_rules (brand_id, name, min_spend_amount, window_days, discount_type, discount_value, voucher_valid_days, is_active)
      values (p_brand_id, btrim(p_name), p_min_spend, p_window_days, p_discount_type, p_discount_value, p_valid_days, p_is_active)
      returning * into v_rule;
    v_event := 'voucher_rule_created';
  else
    update public.spend_voucher_rules set name = btrim(p_name), min_spend_amount = p_min_spend,
      window_days = p_window_days, discount_type = p_discount_type, discount_value = p_discount_value,
      voucher_valid_days = p_valid_days, is_active = p_is_active
      where id = p_rule_id and brand_id = p_brand_id returning * into v_rule;
    if not found then return jsonb_build_object('status', 'not_found'); end if;
    v_event := 'voucher_rule_updated';
  end if;
  insert into public.audit_logs (brand_id, actor_user_id, actor_email, event_type, metadata)
    values (p_brand_id, p_user_id, p_actor_email, v_event, jsonb_build_object('rule_id', v_rule.id, 'is_active', v_rule.is_active));
  return jsonb_build_object('status', 'success', 'rule', to_jsonb(v_rule));
end;
$$;

create or replace function public.process_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid, p_note text,
  p_purchase_amount numeric, p_bill_reference text
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_shop public.shops%rowtype;
  v_card public.loyalty_cards%rowtype;
  v_existing public.point_transactions%rowtype;
  v_event public.point_event_idempotency%rowtype;
  v_rule public.spend_voucher_rules%rowtype;
  v_voucher public.customer_vouchers%rowtype;
  v_balance integer;
  v_transaction uuid;
  v_amount numeric := coalesce(p_purchase_amount, 0);
  v_bill text := nullif(btrim(p_bill_reference), '');
  v_now timestamptz;
  v_spend numeric;
  v_email text;
  v_constraint text;
  v_issued jsonb := '[]'::jsonb;
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then raise exception 'INVALID_POINT_EVENT'; end if;
  if v_amount < 0 or v_amount > 99999999.99 or v_amount <> round(v_amount, 2) or v_amount = 'NaN'::numeric then
    return jsonb_build_object('status', 'invalid_purchase_amount');
  end if;
  if p_type = 'earn' and (v_amount <= 0 or v_bill is null or length(v_bill) > 200) then
    return jsonb_build_object('status', 'purchase_details_required');
  end if;
  if p_type <> 'earn' and (v_amount <> 0 or v_bill is not null) then
    return jsonb_build_object('status', 'invalid_purchase_amount');
  end if;
  select * into v_shop from public.shops where id = p_shop_id for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;
  if not v_shop.is_active or v_shop.brand_id is null then return jsonb_build_object('status', 'branch_not_active'); end if;
  perform 1 from public.brand_members
    where brand_id = v_shop.brand_id and user_id = p_user_id and is_active
      and (role = 'owner' or (role = 'manager' and assigned_shop_id = p_shop_id)) for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;
  select c.* into v_card from public.loyalty_cards c join public.shops s on s.id = c.shop_id
    where c.card_code = p_card_code and s.brand_id = v_shop.brand_id for share of c, s;
  if not found then return jsonb_build_object('status', 'card_not_found'); end if;
  if v_card.status <> 'active' then return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id); end if;
  if p_type is null or p_type not in ('earn', 'redeem', 'adjust') or p_delta is null or p_delta = 0
    or (p_type = 'earn' and p_delta < 0) or (p_type = 'redeem' and p_delta > 0) then
    return jsonb_build_object('status', 'invalid_type');
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key, 0));
  select * into v_event from public.point_event_idempotency where idempotency_key = p_idempotency_key;
  if found then
    select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
    if not found or v_event.brand_id is distinct from v_shop.brand_id or v_event.shop_id is distinct from p_shop_id
      or v_event.customer_id is distinct from v_card.customer_id or v_event.delta is distinct from p_delta
      or v_existing.card_id is distinct from v_card.id or v_existing.type is distinct from p_type
      or v_existing.reward_id is distinct from p_reward_id or v_existing.performed_by is distinct from p_user_id
      or v_existing.note is distinct from p_note or coalesce(v_existing.purchase_amount, 0) is distinct from v_amount
      or v_existing.bill_reference is distinct from v_bill then
      return jsonb_build_object('status', 'idempotency_conflict');
    end if;
    select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'voucher_code', v.voucher_code, 'discount_type', v.discount_type,
      'discount_value', v.discount_value, 'expires_at', v.expires_at) order by v.id), '[]'::jsonb)
      into v_issued from public.customer_vouchers v where v.source_transaction_id = v_existing.id;
    return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_event.resulting_balance,
      'purchase_at', v_existing.created_at, 'issued_vouchers', v_issued);
  end if;
  if exists (select 1 from public.point_transactions where idempotency_key = p_idempotency_key) then
    return jsonb_build_object('status', 'idempotency_conflict');
  end if;
  if p_type = 'redeem' then
    perform 1 from public.rewards r join public.shops s on s.id = r.shop_id
      where r.id = p_reward_id and r.is_active and s.brand_id = v_shop.brand_id and r.points_required = -p_delta for share of r;
    if not found then return jsonb_build_object('status', 'invalid_reward'); end if;
  end if;

  begin
    v_balance := public.apply_brand_point_event(v_shop.brand_id, p_shop_id, v_card.customer_id, p_delta, p_idempotency_key);
    v_now := clock_timestamp();
    insert into public.point_transactions
      (shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note, purchase_amount, currency, bill_reference, created_at)
    values
      (p_shop_id, v_card.id, p_reward_id, p_type, p_delta, p_idempotency_key, p_user_id, p_note, v_amount, 'EUR', v_bill, v_now)
    returning id into v_transaction;

    if p_type = 'earn' then
      select email into v_email from auth.users where id = p_user_id;
      for v_rule in select * from public.spend_voucher_rules
        where brand_id = v_shop.brand_id and is_active order by id for share
      loop
        select coalesce(sum(t.purchase_amount), 0) into v_spend
        from public.point_transactions t join public.loyalty_cards c on c.id = t.card_id
          join public.shops s on s.id = t.shop_id
        where s.brand_id = v_shop.brand_id and c.customer_id = v_card.customer_id
          and t.type = 'earn' and t.currency = 'EUR' and t.purchase_amount > 0
          and t.created_at > v_now - make_interval(days => v_rule.window_days) and t.created_at <= v_now;
        if v_spend >= v_rule.min_spend_amount and not exists (
          select 1 from public.customer_vouchers v where v.brand_id = v_shop.brand_id
            and v.customer_id = v_card.customer_id and v.rule_id = v_rule.id
            and v.issued_at > v_now - make_interval(days => v_rule.window_days)
        ) then
          insert into public.customer_vouchers
            (brand_id, customer_id, rule_id, voucher_code, discount_type, discount_value, issued_at, expires_at, source_transaction_id)
          values (v_shop.brand_id, v_card.customer_id, v_rule.id, 'V-' || replace(gen_random_uuid()::text, '-', ''),
            v_rule.discount_type, v_rule.discount_value, v_now, v_now + make_interval(days => v_rule.voucher_valid_days), v_transaction)
          returning * into v_voucher;
          insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
            values (v_shop.brand_id, p_shop_id, p_user_id, v_email, 'voucher_issued',
              jsonb_build_object('voucher_id', v_voucher.id, 'rule_id', v_rule.id, 'transaction_id', v_transaction));
          v_issued := v_issued || jsonb_build_array(jsonb_build_object('id', v_voucher.id, 'voucher_code', v_voucher.voucher_code,
            'discount_type', v_voucher.discount_type, 'discount_value', v_voucher.discount_value, 'expires_at', v_voucher.expires_at));
        end if;
      end loop;
    end if;
  exception
    when unique_violation then
      get stacked diagnostics v_constraint = constraint_name;
      if v_constraint = 'idx_point_transactions_purchase_bill' then
        return jsonb_build_object('status', 'duplicate_bill_reference');
      end if;
      raise;
    when raise_exception then
      if sqlerrm = 'INSUFFICIENT_POINTS' then return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id); end if;
      raise;
  end;
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_balance,
    'purchase_at', v_now, 'issued_vouchers', v_issued);
end;
$$;

create or replace function public.slice2d_unbranded_purchase(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_delta integer,
  p_idempotency_key text, p_note text, p_purchase_amount numeric, p_bill_reference text
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_shop public.shops%rowtype; v_card public.loyalty_cards%rowtype;
  v_existing public.point_transactions%rowtype; v_balance integer; v_time timestamptz;
  v_bill text := nullif(btrim(p_bill_reference), ''); v_constraint text;
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then raise exception 'INVALID_POINT_EVENT'; end if;
  if p_delta is null or p_delta <= 0 then return jsonb_build_object('status', 'invalid_type'); end if;
  if p_purchase_amount is null or p_purchase_amount = 'NaN'::numeric or p_purchase_amount <= 0
    or p_purchase_amount > 99999999.99 or p_purchase_amount <> round(p_purchase_amount, 2)
    or v_bill is null or length(v_bill) > 200 then return jsonb_build_object('status', 'purchase_details_required'); end if;
  select * into v_shop from public.shops where id = p_shop_id and brand_id is null and owner_user_id = p_user_id for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;
  if not v_shop.is_active then return jsonb_build_object('status', 'branch_not_active'); end if;
  select * into v_card from public.loyalty_cards where card_code = p_card_code and shop_id = p_shop_id for update;
  if not found then return jsonb_build_object('status', 'card_not_found'); end if;
  if v_card.status <> 'active' then return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id); end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_idempotency_key, 0));
  select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
  if found then
    if v_existing.shop_id is distinct from p_shop_id or v_existing.card_id is distinct from v_card.id
      or v_existing.type <> 'earn' or v_existing.points_delta is distinct from p_delta
      or v_existing.performed_by is distinct from p_user_id or v_existing.note is distinct from p_note
      or v_existing.purchase_amount is distinct from p_purchase_amount or v_existing.bill_reference is distinct from v_bill then
      return jsonb_build_object('status', 'idempotency_conflict');
    end if;
    return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_card.points_balance,
      'purchase_at', v_existing.created_at, 'issued_vouchers', '[]'::jsonb);
  end if;
  if exists (select 1 from public.point_event_idempotency where idempotency_key = p_idempotency_key) then
    return jsonb_build_object('status', 'idempotency_conflict');
  end if;
  begin
    v_time := clock_timestamp();
    insert into public.point_transactions (shop_id, card_id, type, points_delta, idempotency_key, performed_by, note, purchase_amount, currency, bill_reference, created_at)
      values (p_shop_id, v_card.id, 'earn', p_delta, p_idempotency_key, p_user_id, p_note, p_purchase_amount, 'EUR', v_bill, v_time);
    update public.loyalty_cards set points_balance = points_balance + p_delta where id = v_card.id returning points_balance into v_balance;
  exception when unique_violation then
    get stacked diagnostics v_constraint = constraint_name;
    if v_constraint = 'idx_point_transactions_purchase_bill' then return jsonb_build_object('status', 'duplicate_bill_reference'); end if;
    raise;
  end;
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_balance,
    'purchase_at', v_time, 'issued_vouchers', '[]'::jsonb);
end;
$$;

create or replace function public.slice2d_redeem_voucher(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_voucher_id uuid
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_shop public.shops%rowtype; v_card public.loyalty_cards%rowtype;
  v_voucher public.customer_vouchers%rowtype; v_now timestamptz; v_email text;
begin
  select * into v_shop from public.shops where id = p_shop_id for share;
  if not found or v_shop.brand_id is null then return jsonb_build_object('status', 'forbidden'); end if;
  if not v_shop.is_active then return jsonb_build_object('status', 'branch_not_active'); end if;
  perform 1 from public.brand_members where brand_id = v_shop.brand_id and user_id = p_user_id and is_active
    and (role = 'owner' or (role = 'manager' and assigned_shop_id = p_shop_id)) for share;
  if not found then return jsonb_build_object('status', 'forbidden'); end if;
  select c.* into v_card from public.loyalty_cards c join public.shops s on s.id = c.shop_id
    where c.card_code = p_card_code and s.brand_id = v_shop.brand_id for share of c, s;
  if not found then return jsonb_build_object('status', 'card_not_found'); end if;
  if v_card.status <> 'active' then return jsonb_build_object('status', 'card_not_active'); end if;
  select * into v_voucher from public.customer_vouchers
    where id = p_voucher_id and brand_id = v_shop.brand_id and customer_id = v_card.customer_id for update;
  if not found then return jsonb_build_object('status', 'voucher_not_found'); end if;
  v_now := clock_timestamp();
  if v_voucher.status <> 'active' then return jsonb_build_object('status', 'voucher_not_active'); end if;
  if v_voucher.expires_at <= v_now then return jsonb_build_object('status', 'voucher_expired'); end if;
  update public.customer_vouchers set status = 'redeemed', redeemed_at = v_now, redeemed_shop_id = p_shop_id where id = v_voucher.id;
  select email into v_email from auth.users where id = p_user_id;
  insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
    values (v_shop.brand_id, p_shop_id, p_user_id, v_email, 'voucher_redeemed', jsonb_build_object('voucher_id', v_voucher.id));
  return jsonb_build_object('status', 'success', 'redeemed_at', v_now);
end;
$$;

revoke all on function public.slice2d_save_voucher_rule(uuid, uuid, text, uuid, text, numeric, integer, text, numeric, integer, boolean) from public, anon, authenticated;
revoke all on function public.slice2d_redeem_voucher(uuid, uuid, text, uuid) from public, anon, authenticated;
revoke all on function public.slice2d_unbranded_purchase(uuid, uuid, text, integer, text, text, numeric, text) from public, anon, authenticated;
revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) from public, anon, authenticated;
grant execute on function public.slice2d_save_voucher_rule(uuid, uuid, text, uuid, text, numeric, integer, text, numeric, integer, boolean) to service_role;
grant execute on function public.slice2d_redeem_voucher(uuid, uuid, text, uuid) to service_role;
grant execute on function public.slice2d_unbranded_purchase(uuid, uuid, text, integer, text, text, numeric, text) to service_role;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) to service_role;

commit;
