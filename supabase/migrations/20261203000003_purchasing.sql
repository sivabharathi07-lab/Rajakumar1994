-- =============================================================================
-- 0003 PURCHASING: vendor directory, purchase orders, approval workflow
-- =============================================================================
-- PO lifecycle (enforced in trigger, every change logged to po_approval_events):
--
--   draft ──submit──▶ pending_approval ──approve──▶ approved ──▶ closed
--     ▲  │                 │      │                     │
--     │  └─cancel─▶ cancelled◀────┼─────────────────────┘ (cancel)
--     │                    │      └─reject──▶ rejected ──▶ draft (revise)
--     └────── recall ──────┘                     └──────▶ cancelled
--
-- Approve / reject require role owner or admin. Line items are editable only
-- in draft or rejected.
-- =============================================================================

create type public.po_status as enum
  ('draft', 'pending_approval', 'approved', 'rejected', 'cancelled', 'closed');

-- ---------------------------------------------------------------- vendors ---
create table public.vendors (
  id                  uuid primary key default gen_random_uuid(),
  org_id              uuid not null references public.organizations (id) on delete cascade,
  name                text not null check (length(trim(name)) > 0),
  category            text,                       -- e.g. Cement, Aggregates, Admixtures, Spares
  contact_person      text,
  email               text,
  phone               text,
  alt_phone           text,
  address             text,
  payment_terms_days  integer check (payment_terms_days between 0 and 365),
  bank_details        jsonb not null default '{}'::jsonb,
  notes               text,
  is_active           boolean not null default true,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  unique (org_id, id)
);
create unique index uq_vendors_org_name on public.vendors (org_id, lower(name));
create index idx_vendors_org_active on public.vendors (org_id, is_active, name);
create trigger trg_vendors_updated before update on public.vendors
  for each row execute function public.set_updated_at();

-- -------------------------------------------------------- purchase orders ---
create table public.purchase_orders (
  id                      uuid primary key default gen_random_uuid(),
  org_id                  uuid not null references public.organizations (id) on delete cascade,
  po_number               text not null,                 -- PO/2026-27/0001 (auto)
  vendor_id               uuid not null,
  status                  public.po_status not null default 'draft',
  order_date              date not null default current_date,
  expected_delivery_date  date,
  delivery_address        text,
  notes                   text,
  terms                   text,
  subtotal                numeric(14,2) not null default 0,   -- computed
  discount_total          numeric(14,2) not null default 0,   -- computed
  total                   numeric(14,2) not null default 0,   -- computed
  submitted_by            uuid references auth.users (id) on delete set null,
  submitted_at            timestamptz,
  decided_by              uuid references auth.users (id) on delete set null,
  decided_at              timestamptz,
  rejection_reason        text,
  created_by              uuid references auth.users (id) on delete set null,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),
  unique (org_id, id),
  unique (org_id, po_number),
  foreign key (org_id, vendor_id) references public.vendors (org_id, id),
  check (expected_delivery_date is null or expected_delivery_date >= order_date)
);
create index idx_po_org_status on public.purchase_orders (org_id, status, order_date desc);
create index idx_po_vendor     on public.purchase_orders (vendor_id);

create table public.purchase_order_items (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null,
  purchase_order_id  uuid not null,
  position           integer not null default 0,
  catalog_item_id    uuid,
  description        text not null check (length(trim(description)) > 0),
  unit               text not null default 'nos',
  quantity           numeric(14,3) not null check (quantity > 0),
  unit_price         numeric(14,2) not null check (unit_price >= 0),
  discount           numeric(14,2) not null default 0 check (discount >= 0),
  amount             numeric(14,2) generated always as (round(quantity * unit_price - discount, 2)) stored,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (discount <= round(quantity * unit_price, 2)),
  foreign key (org_id, purchase_order_id) references public.purchase_orders (org_id, id) on delete cascade,
  foreign key (org_id, catalog_item_id)   references public.catalog_items (org_id, id) on delete set null (catalog_item_id)
);
create index idx_po_items_parent on public.purchase_order_items (purchase_order_id, position);

create trigger trg_po_items_guard
  before insert or update or delete on public.purchase_order_items
  for each row execute function public.guard_line_item(
    'purchase_orders', 'purchase_order_id', '{draft,rejected}', 'purchase order');

create trigger trg_po_items_totals
  after insert or update or delete on public.purchase_order_items
  for each row execute function public.recalc_document_totals('purchase_orders', 'purchase_order_id');

-- ------------------------------------------------------ approval history ----
create table public.po_approval_events (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null references public.organizations (id) on delete cascade,
  purchase_order_id  uuid not null references public.purchase_orders (id) on delete cascade,
  from_status        public.po_status,
  to_status          public.po_status not null,
  actor_id           uuid references auth.users (id) on delete set null,
  comment            text,
  created_at         timestamptz not null default now()
);
create index idx_po_events_po on public.po_approval_events (purchase_order_id, created_at);

-- ---------------------------------------------------------- workflow rules --
create or replace function public.po_before_write()
returns trigger language plpgsql set search_path = public as $$
declare
  v_ok boolean;
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'Purchase orders are created as draft';
    end if;
    new.po_number        := public.next_document_number(new.org_id, 'purchase_order', new.order_date);
    new.subtotal         := 0;
    new.discount_total   := 0;
    new.total            := 0;
    new.submitted_by     := null;
    new.submitted_at     := null;
    new.decided_by       := null;
    new.decided_at       := null;
    new.rejection_reason := null;
    new.created_by       := coalesce(new.created_by, auth.uid());
    return new;
  end if;

  -- UPDATE
  if new.po_number is distinct from old.po_number then
    raise exception 'PO numbers cannot be changed';
  end if;
  if new.org_id is distinct from old.org_id then
    raise exception 'Documents cannot be moved between organizations';
  end if;
  if pg_trigger_depth() < 2
     and (new.subtotal, new.discount_total, new.total)
         is distinct from (old.subtotal, old.discount_total, old.total) then
    raise exception 'PO totals are calculated from line items';
  end if;
  if old.status in ('cancelled', 'closed') then
    raise exception 'Purchase order % is % and read-only', old.po_number, old.status;
  end if;

  if new.status is distinct from old.status then
    v_ok := (old.status, new.status) in (
      ('draft'::public.po_status,            'pending_approval'::public.po_status),
      ('draft',            'cancelled'),
      ('pending_approval', 'approved'),
      ('pending_approval', 'rejected'),
      ('pending_approval', 'draft'),       -- recall for edits
      ('rejected',         'draft'),       -- revise after rejection
      ('rejected',         'cancelled'),
      ('approved',         'closed'),
      ('approved',         'cancelled')
    );
    if not v_ok then
      raise exception 'Invalid purchase order status change: % -> %', old.status, new.status;
    end if;

    if new.status = 'pending_approval' then
      if not exists (select 1 from public.purchase_order_items where purchase_order_id = new.id) then
        raise exception 'Add at least one line item before submitting for approval';
      end if;
      new.submitted_by     := auth.uid();
      new.submitted_at     := now();
      new.decided_by       := null;
      new.decided_at       := null;
      new.rejection_reason := null;
    end if;

    if new.status in ('approved', 'rejected') then
      if not public.has_org_role(new.org_id, array['owner','admin']::public.org_role[]) then
        raise exception 'Only an owner or admin can approve or reject purchase orders';
      end if;
      if new.status = 'rejected' and coalesce(trim(new.rejection_reason), '') = '' then
        raise exception 'A rejection reason is required';
      end if;
      new.decided_by := auth.uid();
      new.decided_at := now();
    end if;

    if old.status = 'approved' and new.status = 'cancelled'
       and not public.has_org_role(new.org_id, array['owner','admin']::public.org_role[]) then
      raise exception 'Only an owner or admin can cancel an approved purchase order';
    end if;

  elsif old.status not in ('draft', 'rejected')
        and (new.vendor_id, new.order_date, new.expected_delivery_date, new.delivery_address, new.terms)
            is distinct from (old.vendor_id, old.order_date, old.expected_delivery_date, old.delivery_address, old.terms) then
    raise exception 'Purchase order % is % — recall it to draft before editing', old.po_number, old.status;
  end if;

  new.updated_at := now();
  return new;
end $$;

create trigger trg_po_before_write
  before insert or update on public.purchase_orders
  for each row execute function public.po_before_write();

create or replace function public.po_before_delete()
returns trigger language plpgsql as $$
begin
  if old.status <> 'draft' then
    raise exception 'Only draft purchase orders can be deleted; cancel it instead';
  end if;
  return old;
end $$;

create trigger trg_po_before_delete
  before delete on public.purchase_orders
  for each row execute function public.po_before_delete();

-- History is written by a SECURITY DEFINER trigger so users can read it but
-- never insert or alter it directly (no write policies in 0005).
create or replace function public.log_po_status_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into public.po_approval_events (org_id, purchase_order_id, from_status, to_status, actor_id, comment)
    values (new.org_id, new.id,
            case when tg_op = 'UPDATE' then old.status end,
            new.status, auth.uid(),
            case when new.status = 'rejected' then new.rejection_reason end);
  end if;
  return null;
end $$;

create trigger trg_po_log_status
  after insert or update of status on public.purchase_orders
  for each row execute function public.log_po_status_change();
