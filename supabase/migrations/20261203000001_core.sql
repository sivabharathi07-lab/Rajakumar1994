-- =============================================================================
-- 0001 CORE: organizations, members, profiles, numbering, shared helpers
-- =============================================================================
-- Multi-tenant model: every business row carries org_id. Users belong to one or
-- more organizations through org_members. RLS (migration 0005) scopes all reads
-- and writes to the caller's organizations.
-- =============================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- enums ------
create type public.org_role        as enum ('owner', 'admin', 'member', 'viewer');
create type public.document_type   as enum ('quotation', 'invoice', 'purchase_order');
create type public.payment_method  as enum ('cash', 'bank_transfer', 'upi', 'cheque', 'card', 'other');

-- ------------------------------------------------------- shared triggers -----
create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- --------------------------------------------------------- organizations ----
create table public.organizations (
  id                       uuid primary key default gen_random_uuid(),
  name                     text not null check (length(trim(name)) > 0),
  legal_name               text,
  address                  text,
  phone                    text,
  email                    text,
  website                  text,
  logo_path                text,                -- object path in 'org-assets' bucket
  currency                 char(3) not null default 'INR',
  fiscal_year_start_month  smallint not null default 4 check (fiscal_year_start_month between 1 and 12),
  quotation_prefix         text not null default 'QT'  check (quotation_prefix ~ '^[A-Za-z0-9-]{1,10}$'),
  invoice_prefix           text not null default 'INV' check (invoice_prefix   ~ '^[A-Za-z0-9-]{1,10}$'),
  po_prefix                text not null default 'PO'  check (po_prefix        ~ '^[A-Za-z0-9-]{1,10}$'),
  default_payment_terms_days integer not null default 30 check (default_payment_terms_days between 0 and 365),
  bank_details             jsonb not null default '{}'::jsonb,  -- {account_name, account_no, ifsc, bank, upi_id}
  invoice_footer           text,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);
create trigger trg_organizations_updated before update on public.organizations
  for each row execute function public.set_updated_at();

-- -------------------------------------------------------------- profiles ----
create table public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  full_name   text,
  phone       text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create trigger trg_profiles_updated before update on public.profiles
  for each row execute function public.set_updated_at();

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ----------------------------------------------------------- org_members ----
create table public.org_members (
  org_id      uuid not null references public.organizations (id) on delete cascade,
  user_id     uuid not null references auth.users (id) on delete cascade,
  role        public.org_role not null default 'member',
  created_at  timestamptz not null default now(),
  primary key (org_id, user_id)
);
create index idx_org_members_user on public.org_members (user_id);

-- --------------------------------------------------- membership helpers -----
-- SECURITY DEFINER so RLS policies can call them without recursive RLS checks.
create or replace function public.is_org_member(p_org uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.org_members
    where org_id = p_org and user_id = auth.uid()
  );
$$;

create or replace function public.has_org_role(p_org uuid, p_roles public.org_role[])
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.org_members
    where org_id = p_org and user_id = auth.uid() and role = any (p_roles)
  );
$$;

-- Writers = everyone except viewers.
create or replace function public.can_write_org(p_org uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_org_role(p_org, array['owner','admin','member']::public.org_role[]);
$$;

-- Guards org_members against removing / demoting the last owner.
create or replace function public.protect_last_owner()
returns trigger language plpgsql as $$
declare
  v_org uuid := coalesce(old.org_id, new.org_id);
begin
  if old.role = 'owner' and (tg_op = 'DELETE' or new.role <> 'owner') then
    if (select count(*) from public.org_members where org_id = v_org and role = 'owner') <= 1 then
      raise exception 'An organization must keep at least one owner';
    end if;
  end if;
  return coalesce(new, old);
end $$;

create trigger trg_org_members_last_owner before update or delete on public.org_members
  for each row execute function public.protect_last_owner();

-- ------------------------------------------- sequential document numbers ----
-- One counter row per (org, document type, fiscal year). The UPSERT takes a
-- row lock, so concurrent issuers serialize, and a rolled-back transaction
-- rolls the counter back too => gapless numbering.
create table public.document_sequences (
  org_id       uuid not null references public.organizations (id) on delete cascade,
  doc_type     public.document_type not null,
  fiscal_year  text not null,
  last_value   integer not null check (last_value > 0),
  primary key (org_id, doc_type, fiscal_year)
);

-- '2026-27' for an April start; '2026' when the fiscal year is the calendar year.
create or replace function public.fiscal_year_label(p_date date, p_start_month int)
returns text language plpgsql immutable as $$
declare
  y int := extract(year from p_date)::int;
begin
  if p_start_month = 1 then
    return y::text;
  end if;
  if extract(month from p_date)::int < p_start_month then
    y := y - 1;
  end if;
  return y::text || '-' || lpad(((y + 1) % 100)::text, 2, '0');
end $$;

-- Returns e.g. 'INV/2026-27/0001'.
create or replace function public.next_document_number(
  p_org  uuid,
  p_type public.document_type,
  p_date date default current_date
) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_prefix text;
  v_start  int;
  v_fy     text;
  v_next   int;
begin
  -- Only document triggers may draw numbers; a direct RPC call would burn a
  -- number and leave a gap in the invoice series.
  if pg_trigger_depth() = 0 then
    raise exception 'Document numbers are assigned automatically';
  end if;
  if not public.can_write_org(p_org) then
    raise exception 'Not allowed to issue documents for this organization';
  end if;

  select case p_type
           when 'quotation'      then quotation_prefix
           when 'invoice'        then invoice_prefix
           when 'purchase_order' then po_prefix
         end,
         fiscal_year_start_month
    into v_prefix, v_start
    from public.organizations where id = p_org;

  if v_prefix is null then
    raise exception 'Organization % not found', p_org;
  end if;

  v_fy := public.fiscal_year_label(p_date, v_start);

  insert into public.document_sequences as s (org_id, doc_type, fiscal_year, last_value)
  values (p_org, p_type, v_fy, 1)
  on conflict (org_id, doc_type, fiscal_year)
    do update set last_value = s.last_value + 1
  returning last_value into v_next;

  return v_prefix || '/' || v_fy || '/' || lpad(v_next::text, 4, '0');
end $$;

-- ---------------------------------------------- line-item totals helper -----
-- Recomputes subtotal / discount_total / total on a parent document from its
-- items. Attached to quotation_items, invoice_items, purchase_order_items.
--   TG_ARGV[0] = parent table, TG_ARGV[1] = FK column on the item table.
create or replace function public.recalc_document_totals()
returns trigger language plpgsql as $$
declare
  v_parent_table text := tg_argv[0];
  v_fk_col       text := tg_argv[1];
  v_ids          uuid[];
  v_id           uuid;
begin
  if tg_op = 'DELETE' then
    v_ids := array[(to_jsonb(old) ->> v_fk_col)::uuid];
  elsif tg_op = 'INSERT' then
    v_ids := array[(to_jsonb(new) ->> v_fk_col)::uuid];
  else
    v_ids := array[(to_jsonb(old) ->> v_fk_col)::uuid, (to_jsonb(new) ->> v_fk_col)::uuid];
  end if;

  foreach v_id in array (select array_agg(distinct x) from unnest(v_ids) x) loop
    execute format($f$
      update public.%1$I p set
        subtotal       = coalesce(t.subtotal, 0),
        discount_total = coalesce(t.discount_total, 0),
        total          = coalesce(t.total, 0)
      from (
        select round(sum(quantity * unit_price), 2) as subtotal,
               sum(discount)                         as discount_total,
               sum(amount)                           as total
        from public.%2$I where %3$I = $1
      ) t
      where p.id = $1
    $f$, v_parent_table, tg_table_name, v_fk_col)
    using v_id;
  end loop;

  return null;
end $$;

-- ------------------------------------------------ org bootstrap (RPC) -------
-- Called once after sign-up: creates the org, makes the caller owner, seeds
-- default expense categories (table created in 0004; function body is
-- resolved at call time).
create or replace function public.create_organization(p_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_org uuid;
begin
  if auth.uid() is null then
    raise exception 'Not authenticated';
  end if;

  insert into public.organizations (name) values (p_name) returning id into v_org;
  insert into public.org_members (org_id, user_id, role) values (v_org, auth.uid(), 'owner');

  insert into public.expense_categories (org_id, name, color)
  select v_org, c.name, c.color
  from (values
    ('Materials',               '#2563eb'),
    ('Fuel',                    '#dc2626'),
    ('Labour',                  '#16a34a'),
    ('Equipment Rental',        '#9333ea'),
    ('Repairs & Maintenance',   '#ea580c'),
    ('Transport',               '#0891b2'),
    ('Office & Admin',          '#64748b'),
    ('Utilities',               '#ca8a04'),
    ('Travel',                  '#db2777'),
    ('Miscellaneous',           '#475569')
  ) as c(name, color);

  return v_org;
end $$;
