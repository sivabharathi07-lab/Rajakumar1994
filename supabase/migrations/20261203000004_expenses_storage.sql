-- =============================================================================
-- 0004 EXPENSES + STORAGE: categories, expenses, receipt images
-- =============================================================================
-- Receipt files live in the private Storage bucket 'receipts' at
--     {org_id}/expenses/{expense_id}/{random}.{ext}
-- The first path segment is the org id; storage policies check membership
-- against it. expense_receipts holds the metadata row for each file.
-- =============================================================================

-- ----------------------------------------------------- expense categories ---
create table public.expense_categories (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations (id) on delete cascade,
  name        text not null check (length(trim(name)) > 0),
  color       text not null default '#64748b' check (color ~ '^#[0-9a-fA-F]{6}$'),
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (org_id, id)
);
create unique index uq_expense_categories_org_name on public.expense_categories (org_id, lower(name));
create trigger trg_expense_categories_updated before update on public.expense_categories
  for each row execute function public.set_updated_at();

-- --------------------------------------------------------------- expenses ---
create table public.expenses (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null references public.organizations (id) on delete cascade,
  expense_date       date not null default current_date,
  amount             numeric(14,2) not null check (amount > 0),
  category_id        uuid not null,
  vendor_id          uuid,                    -- optional link to vendor directory
  purchase_order_id  uuid,                    -- optional link to an approved PO
  payment_method     public.payment_method not null default 'cash',
  reference          text,                    -- bill no. / UTR / cheque no.
  description        text,
  created_by         uuid references auth.users (id) on delete set null default auth.uid(),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  unique (org_id, id),
  foreign key (org_id, category_id)       references public.expense_categories (org_id, id),
  foreign key (org_id, vendor_id)         references public.vendors (org_id, id),
  foreign key (org_id, purchase_order_id) references public.purchase_orders (org_id, id)
);
create index idx_expenses_org_date     on public.expenses (org_id, expense_date desc);
create index idx_expenses_org_category on public.expenses (org_id, category_id, expense_date desc);
create index idx_expenses_vendor       on public.expenses (vendor_id) where vendor_id is not null;
create index idx_expenses_po           on public.expenses (purchase_order_id) where purchase_order_id is not null;
create trigger trg_expenses_updated before update on public.expenses
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------- expense receipts ---
create table public.expense_receipts (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null,
  expense_id    uuid not null,
  storage_path  text not null unique,
  file_name     text not null,
  mime_type     text not null check (mime_type in
                  ('image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif')),
  size_bytes    integer not null check (size_bytes > 0 and size_bytes <= 10485760),
  uploaded_by   uuid references auth.users (id) on delete set null default auth.uid(),
  created_at    timestamptz not null default now(),
  foreign key (org_id, expense_id) references public.expenses (org_id, id) on delete cascade
);
create index idx_expense_receipts_expense on public.expense_receipts (expense_id);

create or replace function public.expense_receipt_before_insert()
returns trigger language plpgsql set search_path = public as $$
declare
  v_org uuid;
begin
  select org_id into v_org from public.expenses where id = new.expense_id;
  if v_org is null then
    raise exception 'Expense not found';
  end if;
  new.org_id := v_org;
  if new.storage_path not like v_org::text || '/expenses/' || new.expense_id::text || '/%' then
    raise exception 'Receipt path must be {org_id}/expenses/{expense_id}/<file>';
  end if;
  return new;
end $$;

create trigger trg_expense_receipts_before_insert
  before insert on public.expense_receipts
  for each row execute function public.expense_receipt_before_insert();

-- ------------------------------------------------------- reporting view -----
create or replace view public.expense_overview
with (security_invoker = true) as
select
  e.*,
  c.name  as category_name,
  c.color as category_color,
  v.name  as vendor_name,
  po.po_number,
  (select count(*) from public.expense_receipts r where r.expense_id = e.id) as receipt_count
from public.expenses e
join public.expense_categories c on c.id = e.category_id
left join public.vendors v         on v.id = e.vendor_id
left join public.purchase_orders po on po.id = e.purchase_order_id;

-- ---------------------------------------------------------------- storage ---
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('receipts',   'receipts',   false, 10485760,
     array['image/jpeg','image/png','image/webp','image/heic','image/heif']),
  ('org-assets', 'org-assets', false, 2097152,
     array['image/png','image/jpeg','image/webp','image/svg+xml'])
on conflict (id) do nothing;

-- First path segment as uuid, or null if it is not a uuid.
create or replace function public.storage_path_org(p_name text)
returns uuid language sql immutable as $$
  select case
    when split_part(p_name, '/', 1) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then split_part(p_name, '/', 1)::uuid
  end;
$$;

create policy "org files: members read"
  on storage.objects for select to authenticated
  using (bucket_id in ('receipts', 'org-assets')
         and public.is_org_member(public.storage_path_org(name)));

create policy "org files: writers upload"
  on storage.objects for insert to authenticated
  with check (bucket_id in ('receipts', 'org-assets')
              and public.can_write_org(public.storage_path_org(name)));

create policy "org files: writers update"
  on storage.objects for update to authenticated
  using      (bucket_id in ('receipts', 'org-assets') and public.can_write_org(public.storage_path_org(name)))
  with check (bucket_id in ('receipts', 'org-assets') and public.can_write_org(public.storage_path_org(name)));

create policy "org files: writers delete"
  on storage.objects for delete to authenticated
  using (bucket_id in ('receipts', 'org-assets')
         and public.can_write_org(public.storage_path_org(name)));
