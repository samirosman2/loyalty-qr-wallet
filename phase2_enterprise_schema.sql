-- Phase 2 migration. Review and reconcile existing membership data before applying.
-- Requires the Phase 1 tables and apply_brand_point_event from schema.sql.
begin;

lock table public.loyalty_brands, public.brand_members, public.shops in share row exclusive mode;

do $$
begin
  if exists (
    select 1 from public.loyalty_brands b
    where b.owner_user_id is null
      or (select count(*) from public.brand_members m where m.brand_id = b.id and m.role = 'owner') <> 1
      or not exists (
        select 1 from public.brand_members m
        where m.brand_id = b.id and m.role = 'owner' and m.user_id = b.owner_user_id
      )
  ) then
    raise exception 'Phase 2 requires exactly one owner membership matching owner_user_id for every brand';
  end if;
  if exists (
    select 1 from public.brand_members m
    left join public.shops s on s.id = m.assigned_shop_id
    where (m.role = 'manager' and m.assigned_shop_id is null)
       or (m.assigned_shop_id is not null and s.brand_id is distinct from m.brand_id)
  ) then
    raise exception 'Phase 2 requires managers to have an assigned shop and all assigned shops to belong to the same brand';
  end if;
end;
$$;

alter table public.loyalty_brands
  add column if not exists legal_name text,
  add column if not exists address text,
  add column if not exists phone text,
  add column if not exists contact_email text,
  add column if not exists logo_url text,
  add column if not exists primary_color text default '#111827',
  add column if not exists secondary_color text default '#2563eb',
  add column if not exists onboarding_completed boolean not null default false;

alter table public.loyalty_brands
  alter column owner_user_id set not null,
  alter column primary_color set default '#111827',
  alter column secondary_color set default '#2563eb',
  alter column onboarding_completed set default false,
  alter column onboarding_completed set not null;

create unique index if not exists idx_brand_members_one_owner
  on public.brand_members (brand_id) where role = 'owner';
create unique index if not exists idx_shops_id_brand
  on public.shops (id, brand_id);

do $$
begin
  if not exists (select 1 from pg_catalog.pg_constraint
                 where conrelid = 'public.brand_members'::regclass and conname = 'brand_members_manager_shop_required') then
    alter table public.brand_members add constraint brand_members_manager_shop_required
      check (role <> 'manager' or assigned_shop_id is not null);
  end if;
  if not exists (select 1 from pg_catalog.pg_constraint
                 where conrelid = 'public.brand_members'::regclass and conname = 'brand_members_assigned_shop_brand_fk') then
    alter table public.brand_members add constraint brand_members_assigned_shop_brand_fk
      foreign key (assigned_shop_id, brand_id) references public.shops (id, brand_id);
  end if;
end;
$$;

create or replace function public.phase2_assert_brand_owner(p_brand_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
begin
  select owner_user_id into v_owner from public.loyalty_brands where id = p_brand_id for update;
  if found and not exists (
    select 1 from public.brand_members
    where brand_id = p_brand_id and role = 'owner' and user_id = v_owner
  ) then
    raise exception 'Brand % must have one owner matching owner_user_id', p_brand_id;
  end if;
end;
$$;

create or replace function public.phase2_check_brand_owner()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_table_name = 'loyalty_brands' then
    if tg_op <> 'DELETE' then perform public.phase2_assert_brand_owner(new.id); end if;
  else
    if tg_op <> 'INSERT' then perform public.phase2_assert_brand_owner(old.brand_id); end if;
    if tg_op <> 'DELETE' then perform public.phase2_assert_brand_owner(new.brand_id); end if;
  end if;
  return null;
end;
$$;

revoke all on function public.phase2_assert_brand_owner(uuid) from public, anon, authenticated;
revoke all on function public.phase2_check_brand_owner() from public, anon, authenticated;

do $$
begin
  if not exists (select 1 from pg_catalog.pg_trigger
                 where tgrelid = 'public.loyalty_brands'::regclass and tgname = 'phase2_brand_owner_check' and not tgisinternal) then
    create constraint trigger phase2_brand_owner_check
      after insert or update on public.loyalty_brands
      deferrable initially deferred for each row execute function public.phase2_check_brand_owner();
  end if;
  if not exists (select 1 from pg_catalog.pg_trigger
                 where tgrelid = 'public.brand_members'::regclass and tgname = 'phase2_member_owner_check' and not tgisinternal) then
    create constraint trigger phase2_member_owner_check
      after insert or update or delete on public.brand_members
      deferrable initially deferred for each row execute function public.phase2_check_brand_owner();
  end if;
end;
$$;

create table if not exists public.audit_logs (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id),
  shop_id uuid references public.shops(id) on delete set null,
  actor_user_id uuid references auth.users(id) on delete set null,
  actor_email text,
  event_type text not null,
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists idx_audit_logs_brand_created on public.audit_logs (brand_id, created_at desc);
create index if not exists idx_audit_logs_shop_created on public.audit_logs (shop_id, created_at desc);
alter table public.audit_logs enable row level security;

alter table public.point_transactions
  add column if not exists purchase_amount numeric(10,2) default 0,
  add column if not exists currency text default 'EUR',
  add column if not exists bill_reference text;
alter table public.point_transactions
  alter column purchase_amount set default 0,
  alter column currency set default 'EUR';

create table if not exists public.spend_voucher_rules (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  name text not null,
  min_spend_amount numeric(10,2) not null check (min_spend_amount >= 0),
  window_days integer not null check (window_days > 0),
  discount_type text not null check (discount_type in ('percent', 'fixed')),
  discount_value numeric(10,2) not null check (discount_value > 0),
  voucher_valid_days integer not null check (voucher_valid_days > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  constraint spend_voucher_rules_percent_valid check (discount_type <> 'percent' or discount_value <= 100),
  unique (id, brand_id)
);
create index if not exists idx_spend_voucher_rules_brand on public.spend_voucher_rules (brand_id);
alter table public.spend_voucher_rules enable row level security;

create table if not exists public.customer_vouchers (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  rule_id uuid not null,
  voucher_code text not null unique,
  discount_type text not null check (discount_type in ('percent', 'fixed')),
  discount_value numeric(10,2) not null check (discount_value > 0),
  status text not null default 'active' check (status in ('active', 'redeemed', 'expired')),
  issued_at timestamptz not null default now(),
  expires_at timestamptz not null,
  redeemed_at timestamptz,
  redeemed_shop_id uuid,
  constraint customer_vouchers_rule_brand_fk foreign key (rule_id, brand_id)
    references public.spend_voucher_rules (id, brand_id),
  constraint customer_vouchers_shop_brand_fk foreign key (redeemed_shop_id, brand_id)
    references public.shops (id, brand_id),
  constraint customer_vouchers_percent_valid check (discount_type <> 'percent' or discount_value <= 100),
  constraint customer_vouchers_expiry_valid check (expires_at > issued_at)
);
create index if not exists idx_customer_vouchers_brand_customer on public.customer_vouchers (brand_id, customer_id);
alter table public.customer_vouchers enable row level security;

-- This overload requires all ten arguments; the existing eight-argument RPC remains
-- available below, so existing PostgREST callers are not ambiguous or broken.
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
  where brand_id = v_shop.brand_id and user_id = p_user_id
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

create or replace function public.process_brand_scan(
  p_user_id uuid, p_shop_id uuid, p_card_code text, p_type text, p_delta integer,
  p_idempotency_key text, p_reward_id uuid default null, p_note text default null
)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select public.process_brand_scan(p_user_id, p_shop_id, p_card_code, p_type, p_delta,
    p_idempotency_key, p_reward_id, p_note, 0::numeric, null::text);
$$;

revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) from public, anon, authenticated;
revoke all on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text) from public, anon, authenticated;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text, numeric, text) to service_role;
grant execute on function public.process_brand_scan(uuid, uuid, text, text, integer, text, uuid, text) to service_role;

commit;
