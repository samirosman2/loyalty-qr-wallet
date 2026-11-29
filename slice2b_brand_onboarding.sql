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
