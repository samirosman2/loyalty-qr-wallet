-- Apply after Slice 2F. Existing redemptions remain unchanged.
begin;

alter table public.point_transactions add column if not exists receipt_reference text;
alter table public.customer_vouchers
  add column if not exists receipt_reference text,
  add column if not exists redeemed_by uuid references auth.users(id) on delete set null,
  add column if not exists redeemed_card_id uuid references public.loyalty_cards(id) on delete set null;

-- NOT VALID preserves historical redemptions without a reference while enforcing
-- the requirement on new or updated rows.
do $$
begin
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.point_transactions'::regclass and conname = 'point_redemption_receipt_required') then
    alter table public.point_transactions add constraint point_redemption_receipt_required
      check (type <> 'redeem' or (receipt_reference is not null and length(receipt_reference) between 1 and 200
        and receipt_reference = regexp_replace(receipt_reference, '^[[:space:]]+|[[:space:]]+$', '', 'g'))) not valid;
  end if;
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.customer_vouchers'::regclass and conname = 'voucher_redemption_receipt_required') then
    alter table public.customer_vouchers add constraint voucher_redemption_receipt_required
      check (status <> 'redeemed' or (receipt_reference is not null and length(receipt_reference) between 1 and 200
        and receipt_reference = regexp_replace(receipt_reference, '^[[:space:]]+|[[:space:]]+$', '', 'g'))) not valid;
  end if;
end;
$$;

create or replace function public.slice2c_audit_point_transaction()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare v_brand uuid; v_email text;
begin
  select brand_id into v_brand from public.shops where id = new.shop_id;
  if v_brand is null and new.type <> 'redeem' then return new; end if;
  if new.type in ('earn', 'redeem') then
    select email into v_email from auth.users where id = new.performed_by;
    insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
      values (v_brand, new.shop_id, new.performed_by, v_email,
        case when new.type = 'earn' then 'point_earn' else 'point_redeem' end,
        jsonb_build_object('transaction_id', new.id, 'points_delta', new.points_delta, 'receipt_reference', new.receipt_reference));
  end if;
  return new;
end;
$$;

create or replace function public.process_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid, p_note text,
  p_purchase_amount numeric, p_bill_reference text, p_receipt_reference text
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
  v_receipt text := nullif(regexp_replace(p_receipt_reference, '^[[:space:]]+|[[:space:]]+$', '', 'g'), '');
  v_now timestamptz;
  v_spend numeric;
  v_email text;
  v_constraint text;
  v_issued jsonb := '[]'::jsonb;
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then raise exception 'INVALID_POINT_EVENT'; end if;
  if p_type = 'redeem' and (v_receipt is null or length(v_receipt) > 200) then
    return jsonb_build_object('status', 'receipt_reference_required');
  end if;
  if p_type <> 'redeem' and v_receipt is not null then return jsonb_build_object('status', 'invalid_type'); end if;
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
      or v_existing.bill_reference is distinct from v_bill or v_existing.receipt_reference is distinct from v_receipt then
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
      (shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note, purchase_amount, currency, bill_reference, receipt_reference, created_at)
    values
      (p_shop_id, v_card.id, p_reward_id, p_type, p_delta, p_idempotency_key, p_user_id, p_note, v_amount, 'EUR', v_bill, v_receipt, v_now)
    returning id into v_transaction;
    if p_type = 'earn' then
      select email into v_email from auth.users where id = p_user_id;
      for v_rule in select * from public.spend_voucher_rules where brand_id = v_shop.brand_id and is_active order by id for share
      loop
        select coalesce(sum(t.purchase_amount), 0) into v_spend
        from public.point_transactions t join public.loyalty_cards c on c.id = t.card_id join public.shops s on s.id = t.shop_id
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
      if v_constraint = 'idx_point_transactions_purchase_bill' then return jsonb_build_object('status', 'duplicate_bill_reference'); end if;
      raise;
    when raise_exception then
      if sqlerrm = 'INSUFFICIENT_POINTS' then return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id); end if;
      raise;
  end;
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_balance,
    'purchase_at', v_now, 'issued_vouchers', v_issued);
end;
$$;

create or replace function public.process_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid, p_note text, p_purchase_amount numeric, p_bill_reference text
)
returns jsonb language sql security definer set search_path = ''
as $$
  select public.process_brand_scan(p_user_id, p_shop_id, p_card_code, p_type, p_delta, p_idempotency_key,
    p_reward_id, p_note, p_purchase_amount, p_bill_reference, null::text);
$$;

create or replace function public.process_loyalty_transaction(
  p_card_code text, p_type text, p_points_delta integer, p_reward_id uuid,
  p_idempotency_key text, p_note text, p_performed_by uuid, p_receipt_reference text
)
returns jsonb language plpgsql set search_path = ''
as $$
declare
  v_card public.loyalty_cards%rowtype; v_existing public.point_transactions%rowtype; v_new_balance integer;
  v_receipt text := nullif(regexp_replace(p_receipt_reference, '^[[:space:]]+|[[:space:]]+$', '', 'g'), '');
begin
  if p_type = 'redeem' and (v_receipt is null or length(v_receipt) > 200) then
    return jsonb_build_object('status', 'receipt_reference_required');
  end if;
  if p_type <> 'redeem' and v_receipt is not null then return jsonb_build_object('status', 'invalid_type'); end if;
  select * into v_card from public.loyalty_cards where card_code = p_card_code for update;
  if not found then return jsonb_build_object('status', 'card_not_found', 'card_id', null, 'new_balance', null); end if;
  if p_idempotency_key is not null then
    select * into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
    if found then
      if v_existing.card_id is distinct from v_card.id or v_existing.type is distinct from p_type
        or v_existing.points_delta is distinct from p_points_delta or v_existing.reward_id is distinct from p_reward_id
        or v_existing.performed_by is distinct from coalesce(p_performed_by, auth.uid())
        or v_existing.note is distinct from p_note or v_existing.receipt_reference is distinct from v_receipt then
        return jsonb_build_object('status', 'idempotency_conflict', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
      end if;
      return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
    end if;
  end if;
  if p_type is null or p_type not in ('earn', 'redeem', 'adjust') then return jsonb_build_object('status', 'invalid_type', 'card_id', v_card.id, 'new_balance', v_card.points_balance); end if;
  if v_card.status <> 'active' then return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id, 'new_balance', v_card.points_balance); end if;
  if v_card.points_balance + p_points_delta < 0 then return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id, 'new_balance', v_card.points_balance); end if;
  if p_type = 'redeem' then
    perform 1 from public.rewards where id = p_reward_id and shop_id = v_card.shop_id and is_active and points_required = -p_points_delta for share;
    if not found then return jsonb_build_object('status', 'invalid_reward'); end if;
  end if;
  insert into public.point_transactions (shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note, receipt_reference)
    values (v_card.shop_id, v_card.id, p_reward_id, p_type, p_points_delta, p_idempotency_key, coalesce(p_performed_by, auth.uid()), p_note, v_receipt);
  update public.loyalty_cards set points_balance = points_balance + p_points_delta where id = v_card.id returning points_balance into v_new_balance;
  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_new_balance);
end;
$$;

create or replace function public.process_loyalty_transaction(
  p_card_code text, p_type text, p_points_delta integer, p_reward_id uuid default null,
  p_idempotency_key text default null, p_note text default null, p_performed_by uuid default null
)
returns jsonb language sql set search_path = ''
as $$
  select public.process_loyalty_transaction(p_card_code, p_type, p_points_delta, p_reward_id,
    p_idempotency_key, p_note, p_performed_by, null::text);
$$;

create or replace function public.slice2d_redeem_voucher(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_voucher_id uuid, p_receipt_reference text
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_shop public.shops%rowtype; v_card public.loyalty_cards%rowtype;
  v_voucher public.customer_vouchers%rowtype; v_now timestamptz; v_email text;
  v_receipt text := nullif(regexp_replace(p_receipt_reference, '^[[:space:]]+|[[:space:]]+$', '', 'g'), '');
begin
  if v_receipt is null or length(v_receipt) > 200 then return jsonb_build_object('status', 'receipt_reference_required'); end if;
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
  update public.customer_vouchers set status = 'redeemed', redeemed_at = v_now, redeemed_shop_id = p_shop_id,
    receipt_reference = v_receipt, redeemed_by = p_user_id, redeemed_card_id = v_card.id where id = v_voucher.id;
  select email into v_email from auth.users where id = p_user_id;
  insert into public.audit_logs (brand_id, shop_id, actor_user_id, actor_email, event_type, metadata)
    values (v_shop.brand_id, p_shop_id, p_user_id, v_email, 'voucher_redeemed',
      jsonb_build_object('voucher_id', v_voucher.id, 'receipt_reference', v_receipt));
  return jsonb_build_object('status', 'success', 'redeemed_at', v_now);
end;
$$;

create or replace function public.slice2d_redeem_voucher(p_user_id uuid, p_shop_id uuid, p_card_code text, p_voucher_id uuid)
returns jsonb language sql security definer set search_path = ''
as $$
  select public.slice2d_redeem_voucher(p_user_id, p_shop_id, p_card_code, p_voucher_id, null::text);
$$;

create or replace function public.slice2e_transactions(
  p_brand_id uuid, p_user_id uuid, p_shop_id uuid, p_from timestamptz, p_to timestamptz,
  p_bill text, p_type text, p_page integer, p_limit integer, p_export boolean
)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if not public.slice2c_is_owner(p_brand_id, p_user_id) then return null; end if;
  if p_page is null or p_page < 0 or p_page > 10000 or p_limit is null or p_limit < 1 or p_limit > 100 or p_export is null then raise exception 'INVALID_REPORT_PAGE'; end if;
  with events as (
    select t.id, t.created_at, s.id as shop_id, s.name as branch_name, c.full_name as customer_name, c.email as customer_email,
      lc.card_code, t.bill_reference, t.receipt_reference, t.purchase_amount::text as purchase_amount, t.currency,
      t.type, t.points_delta, t.performed_by, u.email as processed_by
    from public.point_transactions t join public.shops s on s.id = t.shop_id
      join public.loyalty_cards lc on lc.id = t.card_id join public.shops cs on cs.id = lc.shop_id
      join public.customers c on c.id = lc.customer_id left join auth.users u on u.id = t.performed_by
    where s.brand_id = p_brand_id and cs.brand_id = p_brand_id
    union all
    select v.id, v.redeemed_at, s.id, s.name, c.full_name, c.email, lc.card_code, null::text, v.receipt_reference,
      null::text, null::text, 'voucher_redeem'::text, 0, v.redeemed_by, u.email
    from public.customer_vouchers v join public.shops s on s.id = v.redeemed_shop_id and s.brand_id = v.brand_id
      join public.customers c on c.id = v.customer_id left join public.loyalty_cards lc on lc.id = v.redeemed_card_id
      left join auth.users u on u.id = v.redeemed_by
    where v.brand_id = p_brand_id and v.status = 'redeemed' and v.redeemed_at is not null
  ), filtered as (
    select * from events
    where (p_shop_id is null or shop_id = p_shop_id)
      and (p_from is null or created_at >= p_from) and (p_to is null or created_at < p_to)
      and (coalesce(p_bill, '') = '' or strpos(lower(coalesce(bill_reference, '')), lower(p_bill)) > 0
        or strpos(lower(coalesce(receipt_reference, '')), lower(p_bill)) > 0)
      and (p_type is null or type = p_type)
  ), page_rows as (
    select * from filtered order by created_at desc, id desc, type desc
      limit case when p_export then null else p_limit end
      offset case when p_export then 0 else p_page::bigint * p_limit end
  )
  select jsonb_build_object('count', (select count(*) from filtered),
    'rows', coalesce((select jsonb_agg(to_jsonb(r) - 'shop_id' || jsonb_build_object('created_at',
      to_char(r.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) order by r.created_at desc, r.id desc, r.type desc) from page_rows r), '[]'::jsonb))
    into v_result;
  return v_result;
end;
$$;

create or replace function public.slice2e_customer_ledger(
  p_brand_id uuid, p_user_id uuid, p_customer_id uuid, p_shop_id uuid,
  p_from timestamptz, p_to timestamptz, p_page integer, p_limit integer
)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if not public.slice2c_is_owner(p_brand_id, p_user_id) then return null; end if;
  if p_page is null or p_page < 0 or p_page > 10000 or p_limit is null or p_limit < 1 or p_limit > 100 then raise exception 'INVALID_REPORT_PAGE'; end if;
  if not exists (select 1 from public.loyalty_cards c join public.shops s on s.id = c.shop_id
    where c.customer_id = p_customer_id and s.brand_id = p_brand_id) then return jsonb_build_object('status', 'not_found'); end if;
  with events as (
    select t.id, t.created_at, 'transaction'::text as kind, s.id as shop_id, s.name as branch_name,
      t.bill_reference, t.receipt_reference, t.purchase_amount::text as purchase_amount, t.currency, t.type, t.points_delta,
      null::text as voucher_description
    from public.point_transactions t join public.shops s on s.id = t.shop_id
      join public.loyalty_cards c on c.id = t.card_id join public.shops cs on cs.id = c.shop_id
    where s.brand_id = p_brand_id and cs.brand_id = p_brand_id and c.customer_id = p_customer_id
    union all
    select v.id, v.issued_at, 'voucher_issued', s.id, s.name, null, null, null, null, null, null,
      v.discount_value::text || case when v.discount_type = 'percent' then '%' else ' EUR' end
    from public.customer_vouchers v left join public.point_transactions t on t.id = v.source_transaction_id
      left join public.shops s on s.id = t.shop_id and s.brand_id = p_brand_id
    where v.brand_id = p_brand_id and v.customer_id = p_customer_id
    union all
    select v.id, v.redeemed_at, 'voucher_redeemed', s.id, s.name, null, v.receipt_reference, null, null, null, null,
      v.discount_value::text || case when v.discount_type = 'percent' then '%' else ' EUR' end
    from public.customer_vouchers v left join public.shops s on s.id = v.redeemed_shop_id and s.brand_id = p_brand_id
    where v.brand_id = p_brand_id and v.customer_id = p_customer_id and v.redeemed_at is not null
  ), filtered as (
    select * from events where (p_shop_id is null or shop_id = p_shop_id)
      and (p_from is null or created_at >= p_from) and (p_to is null or created_at < p_to)
  ), page_rows as (
    select * from filtered order by created_at desc, id desc, kind desc limit p_limit offset (p_page::bigint * p_limit)
  )
  select jsonb_build_object('status', 'success', 'count', (select count(*) from filtered),
    'rows', coalesce((select jsonb_agg(to_jsonb(r) || jsonb_build_object('created_at',
      to_char(r.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) order by r.created_at desc, r.id desc, r.kind desc) from page_rows r), '[]'::jsonb))
    into v_result;
  return v_result;
end;
$$;

revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text, text) from public, anon, authenticated;
revoke all on function public.slice2d_redeem_voucher(uuid, uuid, text, uuid, text) from public, anon, authenticated;
revoke all on function public.process_loyalty_transaction(text, text, integer, uuid, text, text, uuid, text) from public, anon, authenticated;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text, text) to service_role;
grant execute on function public.slice2d_redeem_voucher(uuid, uuid, text, uuid, text) to service_role;
grant execute on function public.process_loyalty_transaction(text, text, integer, uuid, text, text, uuid, text) to public, service_role;

commit;
