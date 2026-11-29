-- Apply after slice2d_spend_vouchers.sql.
begin;

create index if not exists idx_point_transactions_shop_time
  on public.point_transactions (shop_id, created_at desc, id desc);

create or replace function public.slice2e_customers(
  p_brand_id uuid, p_user_id uuid, p_shop_id uuid, p_from timestamptz, p_to timestamptz,
  p_min_visits integer, p_min_spend numeric, p_search text, p_page integer, p_limit integer
)
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare v_result jsonb;
begin
  if not public.slice2c_is_owner(p_brand_id, p_user_id) then return null; end if;
  if p_page is null or p_page < 0 or p_page > 10000 or p_limit is null or p_limit < 1 or p_limit > 100 then raise exception 'INVALID_REPORT_PAGE'; end if;
  with brand_cards as (
    select c.customer_id, array_agg(c.card_code order by c.card_code) as card_codes
    from public.loyalty_cards c join public.shops s on s.id = c.shop_id
    where s.brand_id = p_brand_id group by c.customer_id
  ), activity as (
    select c.customer_id,
      count(*) filter (where t.type = 'earn' and t.purchase_amount > 0) as visit_count,
      coalesce(sum(t.purchase_amount) filter (where t.type = 'earn' and t.currency = 'EUR' and t.purchase_amount > 0), 0) as total_spent,
      max(t.created_at) filter (where t.type = 'earn' and t.purchase_amount > 0) as last_visit
    from public.point_transactions t join public.shops s on s.id = t.shop_id
      join public.loyalty_cards c on c.id = t.card_id join public.shops cs on cs.id = c.shop_id
    where s.brand_id = p_brand_id and cs.brand_id = p_brand_id
      and (p_shop_id is null or t.shop_id = p_shop_id)
      and (p_from is null or t.created_at >= p_from) and (p_to is null or t.created_at < p_to)
    group by c.customer_id
  ), vouchers as (
    select customer_id, count(*) filter (where status = 'active' and expires_at > statement_timestamp()) as active_vouchers,
      count(*) filter (where status = 'redeemed') as redeemed_vouchers
    from public.customer_vouchers where brand_id = p_brand_id group by customer_id
  ), filtered as (
    select c.id, c.full_name, c.email, bc.card_codes, coalesce(a.visit_count, 0) as visit_count,
      coalesce(a.total_spent, 0)::text as total_spent, coalesce(b.points_balance, 0) as points_balance,
      coalesce(v.active_vouchers, 0) as active_vouchers, coalesce(v.redeemed_vouchers, 0) as redeemed_vouchers,
      to_char(a.last_visit at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') as last_visit
    from brand_cards bc join public.customers c on c.id = bc.customer_id
      left join activity a on a.customer_id = c.id
      left join vouchers v on v.customer_id = c.id
      left join public.customer_brand_balances b on b.brand_id = p_brand_id and b.customer_id = c.id
    where ((p_shop_id is null and p_from is null and p_to is null) or a.customer_id is not null)
      and coalesce(a.visit_count, 0) >= coalesce(p_min_visits, 0)
      and coalesce(a.total_spent, 0) >= coalesce(p_min_spend, 0)
      and (coalesce(p_search, '') = '' or strpos(lower(c.full_name), lower(p_search)) > 0
        or strpos(lower(coalesce(c.email, '')), lower(p_search)) > 0
        or exists (select 1 from unnest(bc.card_codes) code where strpos(lower(code), lower(p_search)) > 0))
  ), page_rows as (
    select * from filtered order by full_name, id limit p_limit offset (p_page::bigint * p_limit)
  )
  select jsonb_build_object('count', (select count(*) from filtered),
    'rows', coalesce((select jsonb_agg(to_jsonb(r) order by r.full_name, r.id) from page_rows r), '[]'::jsonb))
    into v_result;
  return v_result;
end;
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
  with filtered as (
    select t.id, t.created_at, s.name as branch_name, c.full_name as customer_name, c.email as customer_email,
      lc.card_code, t.bill_reference, t.purchase_amount::text as purchase_amount, t.currency,
      t.type, t.points_delta, t.performed_by, u.email as processed_by
    from public.point_transactions t join public.shops s on s.id = t.shop_id
      join public.loyalty_cards lc on lc.id = t.card_id join public.shops cs on cs.id = lc.shop_id
      join public.customers c on c.id = lc.customer_id left join auth.users u on u.id = t.performed_by
    where s.brand_id = p_brand_id and cs.brand_id = p_brand_id
      and (p_shop_id is null or t.shop_id = p_shop_id)
      and (p_from is null or t.created_at >= p_from) and (p_to is null or t.created_at < p_to)
      and (coalesce(p_bill, '') = '' or strpos(lower(coalesce(t.bill_reference, '')), lower(p_bill)) > 0)
      and (p_type is null or t.type = p_type)
  ), page_rows as (
    select * from filtered order by created_at desc, id desc
      limit case when p_export then null else p_limit end
      offset case when p_export then 0 else p_page::bigint * p_limit end
  )
  select jsonb_build_object('count', (select count(*) from filtered),
    'rows', coalesce((select jsonb_agg(to_jsonb(r) || jsonb_build_object('created_at',
      to_char(r.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) order by r.created_at desc, r.id desc) from page_rows r), '[]'::jsonb))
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
    where c.customer_id = p_customer_id and s.brand_id = p_brand_id) then
    return jsonb_build_object('status', 'not_found');
  end if;
  with events as (
    select t.id, t.created_at, 'transaction'::text as kind, s.id as shop_id, s.name as branch_name,
      t.bill_reference, t.purchase_amount::text as purchase_amount, t.currency, t.type, t.points_delta,
      null::text as voucher_description
    from public.point_transactions t join public.shops s on s.id = t.shop_id
      join public.loyalty_cards c on c.id = t.card_id join public.shops cs on cs.id = c.shop_id
    where s.brand_id = p_brand_id and cs.brand_id = p_brand_id and c.customer_id = p_customer_id
    union all
    select v.id, v.issued_at, 'voucher_issued', s.id, s.name, null, null, null, null, null,
      v.discount_value::text || case when v.discount_type = 'percent' then '%' else ' EUR' end
    from public.customer_vouchers v left join public.point_transactions t on t.id = v.source_transaction_id
      left join public.shops s on s.id = t.shop_id and s.brand_id = p_brand_id
    where v.brand_id = p_brand_id and v.customer_id = p_customer_id
    union all
    select v.id, v.redeemed_at, 'voucher_redeemed', s.id, s.name, null, null, null, null, null,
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

revoke all on function public.slice2e_customers(uuid, uuid, uuid, timestamptz, timestamptz, integer, numeric, text, integer, integer) from public, anon, authenticated;
revoke all on function public.slice2e_transactions(uuid, uuid, uuid, timestamptz, timestamptz, text, text, integer, integer, boolean) from public, anon, authenticated;
revoke all on function public.slice2e_customer_ledger(uuid, uuid, uuid, uuid, timestamptz, timestamptz, integer, integer) from public, anon, authenticated;
grant execute on function public.slice2e_customers(uuid, uuid, uuid, timestamptz, timestamptz, integer, numeric, text, integer, integer) to service_role;
grant execute on function public.slice2e_transactions(uuid, uuid, uuid, timestamptz, timestamptz, text, text, integer, integer, boolean) to service_role;
grant execute on function public.slice2e_customer_ledger(uuid, uuid, uuid, uuid, timestamptz, timestamptz, integer, integer) to service_role;

commit;
