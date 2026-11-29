-- Apply after Slice 2G. Historical discount amounts remain unknown.
begin;

alter table public.point_transactions add column if not exists discount_amount_eur numeric(10,2);
alter table public.customer_vouchers add column if not exists discount_amount_eur numeric(10,2);

do $$
begin
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.point_transactions'::regclass and conname = 'point_discount_nonnegative') then
    alter table public.point_transactions add constraint point_discount_nonnegative check (discount_amount_eur >= 0);
  end if;
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.customer_vouchers'::regclass and conname = 'voucher_discount_nonnegative') then
    alter table public.customer_vouchers add constraint voucher_discount_nonnegative check (discount_amount_eur >= 0);
  end if;
end;
$$;

create or replace function public.slice2h_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid, p_note text, p_purchase_amount numeric,
  p_bill_reference text, p_receipt_reference text, p_discount_amount_eur numeric
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_result jsonb; v_existing numeric;
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    return jsonb_build_object('status', 'invalid_type');
  end if;
  if (p_type = 'redeem' and (p_discount_amount_eur is null or p_discount_amount_eur = 'NaN'::numeric
      or p_discount_amount_eur < 0 or p_discount_amount_eur > 99999999.99 or p_discount_amount_eur <> round(p_discount_amount_eur, 2)))
    or (p_type <> 'redeem' and p_discount_amount_eur is not null) then
    return jsonb_build_object('status', 'invalid_discount_amount');
  end if;
  v_result := public.process_brand_scan(p_user_id, p_shop_id, p_card_code, p_type, p_delta, p_idempotency_key,
    p_reward_id, p_note, p_purchase_amount, p_bill_reference, p_receipt_reference);
  if p_type = 'redeem' and v_result->>'status' = 'success' then
    update public.point_transactions set discount_amount_eur = p_discount_amount_eur where idempotency_key = p_idempotency_key;
  elsif p_type = 'redeem' and v_result->>'status' = 'duplicate' then
    select discount_amount_eur into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
    if v_existing is distinct from p_discount_amount_eur then return jsonb_build_object('status', 'idempotency_conflict'); end if;
  end if;
  return v_result;
end;
$$;

create or replace function public.slice2h_loyalty_transaction(
  p_card_code text, p_type text, p_points_delta integer, p_reward_id uuid, p_idempotency_key text,
  p_note text, p_performed_by uuid, p_receipt_reference text, p_discount_amount_eur numeric
)
returns jsonb language plpgsql set search_path = ''
as $$
declare v_result jsonb; v_existing numeric;
begin
  if p_idempotency_key is null or btrim(p_idempotency_key) = '' then
    return jsonb_build_object('status', 'invalid_type');
  end if;
  if (p_type = 'redeem' and (p_discount_amount_eur is null or p_discount_amount_eur = 'NaN'::numeric
      or p_discount_amount_eur < 0 or p_discount_amount_eur > 99999999.99 or p_discount_amount_eur <> round(p_discount_amount_eur, 2)))
    or (p_type <> 'redeem' and p_discount_amount_eur is not null) then
    return jsonb_build_object('status', 'invalid_discount_amount');
  end if;
  v_result := public.process_loyalty_transaction(p_card_code, p_type, p_points_delta, p_reward_id,
    p_idempotency_key, p_note, p_performed_by, p_receipt_reference);
  if p_type = 'redeem' and v_result->>'status' = 'success' then
    update public.point_transactions set discount_amount_eur = p_discount_amount_eur where idempotency_key = p_idempotency_key;
  elsif p_type = 'redeem' and v_result->>'status' = 'duplicate' then
    select discount_amount_eur into v_existing from public.point_transactions where idempotency_key = p_idempotency_key;
    if v_existing is distinct from p_discount_amount_eur then return jsonb_build_object('status', 'idempotency_conflict'); end if;
  end if;
  return v_result;
end;
$$;

create or replace function public.slice2h_redeem_voucher(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_voucher_id uuid, p_receipt_reference text, p_discount_amount_eur numeric
)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if p_discount_amount_eur is null or p_discount_amount_eur = 'NaN'::numeric or p_discount_amount_eur < 0
    or p_discount_amount_eur > 99999999.99 or p_discount_amount_eur <> round(p_discount_amount_eur, 2) then
    return jsonb_build_object('status', 'invalid_discount_amount');
  end if;
  v_result := public.slice2d_redeem_voucher(p_user_id, p_shop_id, p_card_code, p_voucher_id, p_receipt_reference);
  if v_result->>'status' = 'success' then
    update public.customer_vouchers set discount_amount_eur = p_discount_amount_eur where id = p_voucher_id;
  end if;
  return v_result;
end;
$$;

create or replace function public.slice2h_overview(p_brand_id uuid, p_user_id uuid)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if not public.slice2c_is_owner(p_brand_id, p_user_id) then return null; end if;
  with
  brand_shops as (select id, name from public.shops where brand_id = p_brand_id),
  brand_customers as (
    select c.customer_id, min(c.created_at) as joined_at
    from public.loyalty_cards c join brand_shops s on s.id = c.shop_id group by c.customer_id
  ),
  transactions as (
    select t.*, c.customer_id from public.point_transactions t join brand_shops s on s.id = t.shop_id
      join public.loyalty_cards c on c.id = t.card_id join brand_shops cs on cs.id = c.shop_id
  ),
  visit_days as (
    select distinct t.customer_id, (t.created_at at time zone 'UTC')::date as day
    from transactions t join brand_customers c on c.customer_id = t.customer_id where t.created_at >= c.joined_at
  ),
  visits as (select customer_id, day, row_number() over (partition by customer_id order by day) as visit_number from visit_days),
  cohort_members as (
    select customer_id, date_trunc('month', joined_at at time zone 'UTC')::date as cohort from brand_customers
  ),
  month_now as (select date_trunc('month', now() at time zone 'UTC')::date as month),
  cohort_sizes as (select cohort, count(*) as size from cohort_members, month_now where cohort >= month - interval '5 months' and cohort <= month group by cohort),
  cohort_cells as (
    select s.cohort, s.size, n.i,
      case when (s.cohort + make_interval(months => n.i))::date > m.month then null
      else count(distinct v.customer_id) end as retained
    from cohort_sizes s cross join generate_series(0, 5) n(i) cross join month_now m
      left join cohort_members c on c.cohort = s.cohort
      left join visits v on v.customer_id = c.customer_id and v.visit_number > 1
        and date_trunc('month', v.day::timestamp)::date = (s.cohort + make_interval(months => n.i))::date
    group by s.cohort, s.size, n.i, m.month
  ),
  cohorts as (
    select cohort, size, jsonb_agg(retained order by i) as retained from cohort_cells group by cohort, size
  ),
  discount_events as (
    select created_at as event_at, discount_amount_eur from transactions where type = 'redeem'
    union all
    select redeemed_at, discount_amount_eur from public.customer_vouchers where brand_id = p_brand_id
      and status = 'redeemed' and redeemed_at is not null
  ),
  periods as (
    select 'daily'::text as kind, g::date as start_at, (g + interval '1 day')::date as end_at
      from generate_series(date_trunc('day', now() at time zone 'UTC') - interval '29 days', date_trunc('day', now() at time zone 'UTC'), interval '1 day') g
    union all
    select 'weekly', g::date, (g + interval '1 week')::date
      from generate_series(date_trunc('week', now() at time zone 'UTC') - interval '11 weeks', date_trunc('week', now() at time zone 'UTC'), interval '1 week') g
    union all
    select 'monthly', g::date, (g + interval '1 month')::date
      from generate_series(date_trunc('month', now() at time zone 'UTC') - interval '11 months', date_trunc('month', now() at time zone 'UTC'), interval '1 month') g
  ),
  chart as (
    select p.kind, p.start_at,
      (select coalesce(sum(t.purchase_amount), 0) from transactions t where t.type = 'earn' and t.currency = 'EUR'
        and t.created_at >= p.start_at::timestamp at time zone 'UTC' and t.created_at < p.end_at::timestamp at time zone 'UTC') as spend,
      (select coalesce(sum(d.discount_amount_eur), 0) from discount_events d
        where d.event_at >= p.start_at::timestamp at time zone 'UTC' and d.event_at < p.end_at::timestamp at time zone 'UTC') as discounts,
      (select count(*) from discount_events d where d.discount_amount_eur is null
        and d.event_at >= p.start_at::timestamp at time zone 'UTC' and d.event_at < p.end_at::timestamp at time zone 'UTC') as missing_discounts
    from periods p
  ),
  branches as (
    select s.id, s.name,
      coalesce(sum(t.purchase_amount) filter (where t.type = 'earn' and t.currency = 'EUR'), 0) as spend,
      count(t.id) as scans
    from brand_shops s left join transactions t on t.shop_id = s.id group by s.id, s.name
  ),
  top_rewards as (
    select r.title, count(*) as redemptions from transactions t join public.rewards r on r.id = t.reward_id
      join brand_shops rs on rs.id = r.shop_id
      where t.type = 'redeem' and t.points_delta < 0 group by r.id, r.title order by count(*) desc, r.title, r.id limit 5
  )
  select jsonb_build_object(
    'series', (select jsonb_object_agg(kind, rows) from (
      select kind, jsonb_agg(jsonb_build_object('start', start_at, 'spend', spend, 'discounts', discounts, 'missing_discounts', missing_discounts) order by start_at) as rows from chart group by kind
    ) grouped),
    'cohorts', coalesce((select jsonb_agg(jsonb_build_object('month', cohort, 'size', size, 'retained', retained) order by cohort desc) from cohorts), '[]'::jsonb),
    'visited_customers', (select count(distinct customer_id) from visits),
    'repeat_customers', (select count(distinct customer_id) from visits where visit_number > 1),
    'branches', coalesce((select jsonb_agg(to_jsonb(b) order by spend desc, name, id) from branches b), '[]'::jsonb),
    'top_rewards', coalesce((select jsonb_agg(to_jsonb(r)) from top_rewards r), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;

revoke all on function public.slice2h_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text, text, numeric) from public, anon, authenticated;
revoke all on function public.slice2h_redeem_voucher(uuid, uuid, text, uuid, text, numeric) from public, anon, authenticated;
revoke all on function public.slice2h_overview(uuid, uuid) from public, anon, authenticated;
grant execute on function public.slice2h_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text, text, numeric) to service_role;
grant execute on function public.slice2h_redeem_voucher(uuid, uuid, text, uuid, text, numeric) to service_role;
grant execute on function public.slice2h_overview(uuid, uuid) to service_role;
commit;
