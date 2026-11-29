create extension if not exists "pgcrypto";

-- ==========================================
-- 1. CORE TABLES (EXISTING SCHEMA)
-- ==========================================

create table if not exists public.shops (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid references auth.users(id) on delete cascade,
  name text not null,
  slug text unique not null,
  description text,
  require_card_approval boolean not null default false,
  points_per_purchase int not null default 1,
  currency text not null default 'EUR',
  created_at timestamptz not null default now()
);

-- For databases created before `description` existed:
alter table public.shops add column if not exists description text;

create table if not exists public.customers (
  id uuid primary key default gen_random_uuid(),
  full_name text not null,
  email text,
  phone text,
  created_at timestamptz not null default now(),
  constraint email_or_phone_required check (email is not null or phone is not null)
);

create table if not exists public.loyalty_cards (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  card_code text unique not null,
  status text not null default 'active' check (status in ('pending', 'active', 'blocked')),
  points_balance int not null default 0 check (points_balance >= 0),
  wallet_platform text check (wallet_platform in ('apple', 'google', 'samsung', 'web')),
  wallet_pass_serial text unique,
  created_at timestamptz not null default now(),
  unique (shop_id, customer_id)
);

create table if not exists public.rewards (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  title text not null,
  description text,
  points_required int not null check (points_required > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.point_transactions (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  card_id uuid not null references public.loyalty_cards(id) on delete cascade,
  reward_id uuid references public.rewards(id) on delete set null,
  type text not null check (type in ('earn', 'redeem', 'adjust')),
  points_delta int not null,
  idempotency_key text unique,
  performed_by uuid references auth.users(id),
  note text,
  created_at timestamptz not null default now()
);

create index if not exists idx_loyalty_cards_card_code on public.loyalty_cards(card_code);
create index if not exists idx_loyalty_cards_shop_id on public.loyalty_cards(shop_id);
create index if not exists idx_point_transactions_card_id on public.point_transactions(card_id);
create index if not exists idx_rewards_shop_id on public.rewards(shop_id);

drop function if exists public.process_loyalty_transaction(text, text, int, uuid, text, text);

create or replace function public.process_loyalty_transaction(
  p_card_code text,
  p_type text,
  p_points_delta int,
  p_reward_id uuid default null,
  p_idempotency_key text default null,
  p_note text default null,
  p_performed_by uuid default null
)
returns jsonb
language plpgsql
as $$
declare
  v_card public.loyalty_cards%rowtype;
  v_existing public.point_transactions%rowtype;
  v_new_balance int;
begin
  -- Lock the card first so concurrent retries with the same key are serialized.
  select * into v_card
  from public.loyalty_cards
  where card_code = p_card_code
  for update;

  if not found then
    return jsonb_build_object('status', 'card_not_found', 'card_id', null, 'new_balance', null);
  end if;

  if p_idempotency_key is not null then
    select * into v_existing
    from public.point_transactions
    where idempotency_key = p_idempotency_key;

    if found then
      if v_existing.card_id <> v_card.id then
        return jsonb_build_object('status', 'idempotency_conflict', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
      end if;
      return jsonb_build_object('status', 'duplicate', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
    end if;
  end if;

  if p_type not in ('earn', 'redeem', 'adjust') then
    return jsonb_build_object('status', 'invalid_type', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
  end if;

  if v_card.status <> 'active' then
    return jsonb_build_object('status', 'card_not_active', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
  end if;

  if v_card.points_balance + p_points_delta < 0 then
    return jsonb_build_object('status', 'insufficient_points', 'card_id', v_card.id, 'new_balance', v_card.points_balance);
  end if;

  insert into public.point_transactions (
    shop_id, card_id, reward_id, type, points_delta, idempotency_key, performed_by, note
  ) values (
    v_card.shop_id, v_card.id, p_reward_id, p_type, p_points_delta, p_idempotency_key, coalesce(p_performed_by, auth.uid()), p_note
  );

  update public.loyalty_cards
  set points_balance = points_balance + p_points_delta
  where id = v_card.id
  returning points_balance into v_new_balance;

  return jsonb_build_object('status', 'success', 'card_id', v_card.id, 'new_balance', v_new_balance);
end;
$$;

-- ==========================================
-- 2. PHASE 1: MULTI-BRANCH SAAS & GDPR CONSENT
-- ==========================================

create table if not exists public.loyalty_brands (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid references auth.users(id) on delete cascade,
  name text not null,
  slug text unique not null,
  plan_tier text not null default 'starter', -- 'starter' | 'growth' | 'pro'
  plan_status text not null default 'active', -- 'active' | 'trialing' | 'past_due' | 'canceled'
  max_branches integer not null default 1,
  ads_enabled boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists idx_loyalty_brands_owner
  on public.loyalty_brands(owner_user_id);

alter table public.shops
  add column if not exists brand_id uuid references public.loyalty_brands(id) on delete cascade,
  add column if not exists branch_code text,
  add column if not exists is_active boolean not null default true;

create index if not exists idx_shops_brand_id
  on public.shops(brand_id);

create table if not exists public.brand_members (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('owner', 'manager', 'cashier')),
  assigned_shop_id uuid references public.shops(id) on delete set null,
  created_at timestamptz not null default now(),
  unique (brand_id, user_id)
);

create index if not exists idx_brand_members_user
  on public.brand_members(user_id);

create table if not exists public.customer_brand_balances (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  points_balance integer not null default 0 check (points_balance >= 0),
  lifetime_points integer not null default 0,
  updated_at timestamptz not null default now(),
  unique (brand_id, customer_id)
);

create index if not exists idx_customer_brand_balances_lookup
  on public.customer_brand_balances(brand_id, customer_id);

create table if not exists public.customer_consents (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  consent_type text not null, -- e.g. 'loyalty_core', 'marketing_ads'
  granted boolean not null,
  consent_version text not null, -- e.g. 'v1.0-de'
  consent_text_snapshot text not null,
  source_shop_id uuid references public.shops(id) on delete set null,
  created_at timestamptz not null default now()
);

create index if not exists idx_customer_consents_latest
  on public.customer_consents(brand_id, customer_id, consent_type, created_at desc);

create table if not exists public.point_event_idempotency (
  idempotency_key text primary key,
  brand_id uuid not null references public.loyalty_brands(id) on delete cascade,
  shop_id uuid references public.shops(id) on delete set null,
  customer_id uuid not null references public.customers(id) on delete cascade,
  delta integer not null,
  resulting_balance integer not null,
  created_at timestamptz not null default now()
);

-- ==========================================
-- 3. SLICE A & SLICE B FUNCTIONS
-- ==========================================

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

-- ==========================================
-- 4. PHASE 2: ENTERPRISE SCHEMA
-- ==========================================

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


-- ==========================================
-- 5. SLICE 2B: BRAND ONBOARDING
-- ==========================================

-- Apply after phase2_enterprise_schema.sql.
begin;

-- A newly authenticated merchant may not yet belong to a brand.
alter table public.audit_logs alter column brand_id drop not null;

create or replace function public.complete_brand_onboarding(
  p_brand_id uuid, p_user_id uuid, p_actor_email text,
  p_legal_name text, p_address text, p_phone text, p_contact_email text,
  p_logo_url text, p_primary_color text, p_secondary_color text
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_completed boolean;
begin
  select onboarding_completed into v_completed
  from public.loyalty_brands
  where id = p_brand_id and owner_user_id = p_user_id
  for update;
  if not found then return 'forbidden'; end if;

  perform 1 from public.brand_members
  where brand_id = p_brand_id and user_id = p_user_id and role = 'owner'
  for share;
  if not found then return 'forbidden'; end if;
  if v_completed then return 'already_completed'; end if;
  if nullif(btrim(p_legal_name), '') is null
    or nullif(btrim(p_address), '') is null
    or nullif(btrim(p_phone), '') is null
    or nullif(btrim(p_contact_email), '') is null
    or p_primary_color !~ '^#[0-9A-Fa-f]{6}$'
    or p_secondary_color !~ '^#[0-9A-Fa-f]{6}$'
    or p_primary_color is null or p_secondary_color is null then
    return 'invalid';
  end if;

  update public.loyalty_brands set
    legal_name = p_legal_name, address = p_address, phone = p_phone,
    contact_email = p_contact_email, logo_url = p_logo_url,
    primary_color = p_primary_color, secondary_color = p_secondary_color,
    onboarding_completed = true
  where id = p_brand_id;

  insert into public.audit_logs (brand_id, actor_user_id, actor_email, event_type)
  values (p_brand_id, p_user_id, p_actor_email, 'brand_onboarding_completed');
  return 'success';
end;
$$;

revoke all on function public.complete_brand_onboarding(uuid, uuid, text, text, text, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.complete_brand_onboarding(uuid, uuid, text, text, text, text, text, text, text, text) to service_role;

commit;


-- ==========================================
-- 6. SLICE 2C: BRAND DASHBOARD
-- ==========================================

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


-- ==========================================
-- 7. SLICE 2D: SPEND VOUCHERS
-- ==========================================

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


-- ==========================================
-- 8. SLICE 2E: ACCOUNTING REPORTS
-- ==========================================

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

-- Slice 2F: one active brand membership per user.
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

-- Slice 2G: redemption receipt references.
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

-- Slice 2H: overview analytics and actual redemption discounts.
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
