-- =============================================================================
-- 0002 SALES: clients, catalog, quotations, invoices, payments
-- =============================================================================
-- DESIGN RULE: quotations and their line items carry NO tax / GST fields of any
-- kind (no tax rate, HSN/SAC, CGST/SGST/IGST, cess, tax totals). Invoices are
-- created from quotations one-to-one, so they follow the same tax-free shape
-- and the converted invoice total always equals the quotation total.
-- A smoke test (supabase/tests/smoke_test.sql) fails if a tax-like column ever
-- appears on these tables.
--
-- Totals are never written by the client: they are recomputed from line items
-- by triggers. Header triggers reject direct writes to computed columns
-- (pg_trigger_depth() < 2 means "not coming from one of our own triggers").
-- =============================================================================

create type public.quotation_status as enum ('draft', 'sent', 'accepted', 'rejected', 'expired', 'converted');
create type public.invoice_status   as enum ('draft', 'issued', 'cancelled');
create type public.payment_status   as enum ('unpaid', 'partially_paid', 'paid');

-- ---------------------------------------------------------------- clients ---
create table public.clients (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references public.organizations (id) on delete cascade,
  name            text not null check (length(trim(name)) > 0),
  contact_person  text,
  email           text,
  phone           text,
  billing_address text,
  site_address    text,
  notes           text,
  is_active       boolean not null default true,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (org_id, id)
);
create unique index uq_clients_org_name on public.clients (org_id, lower(name));
create trigger trg_clients_updated before update on public.clients
  for each row execute function public.set_updated_at();

-- ---------------------------------------------- catalog (products/services) -
create table public.catalog_items (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null references public.organizations (id) on delete cascade,
  name           text not null check (length(trim(name)) > 0),
  description    text,
  unit           text not null default 'nos',   -- nos, cum, sqft, sqm, bag, kg, ltr, hr ...
  default_price  numeric(14,2) not null default 0 check (default_price >= 0),
  is_active      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  unique (org_id, id)
);
create unique index uq_catalog_items_org_name on public.catalog_items (org_id, lower(name));
create trigger trg_catalog_items_updated before update on public.catalog_items
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------- line-item guard ----
-- Shared BEFORE trigger for every *_items table:
--   * copies org_id from the parent document (clients cannot cross orgs)
--   * blocks edits when the parent is in a locked status
--   TG_ARGV: [0] parent table, [1] FK column, [2] editable statuses '{a,b}', [3] label
create or replace function public.guard_line_item()
returns trigger language plpgsql as $$
declare
  v_parent   text   := tg_argv[0];
  v_fk       text   := tg_argv[1];
  v_editable text[] := tg_argv[2]::text[];
  v_label    text   := tg_argv[3];
  v_org      uuid;
  v_status   text;
begin
  if tg_op in ('UPDATE', 'DELETE') then
    execute format('select org_id, status::text from public.%I where id = $1', v_parent)
      into v_org, v_status using (to_jsonb(old) ->> v_fk)::uuid;
    -- v_status is null when the parent itself is being deleted (cascade)
    if v_status is not null and not (v_status = any (v_editable)) then
      raise exception 'Line items cannot be changed while the % is %', v_label, v_status;
    end if;
  end if;

  if tg_op in ('INSERT', 'UPDATE') then
    execute format('select org_id, status::text from public.%I where id = $1', v_parent)
      into v_org, v_status using (to_jsonb(new) ->> v_fk)::uuid;
    if v_org is null then
      raise exception '% not found', initcap(v_label);
    end if;
    if not (v_status = any (v_editable)) then
      raise exception 'Line items cannot be changed while the % is %', v_label, v_status;
    end if;
    new.org_id := v_org;
    if tg_op = 'UPDATE' then
      new.updated_at := now();
    end if;
    return new;
  end if;

  return old;
end $$;

-- ------------------------------------------------------------- quotations ---
create table public.quotations (
  id                    uuid primary key default gen_random_uuid(),
  org_id                uuid not null references public.organizations (id) on delete cascade,
  quotation_number      text not null,                       -- QT/2026-27/0001 (auto)
  client_id             uuid not null,
  status                public.quotation_status not null default 'draft',
  issue_date            date not null default current_date,
  valid_until           date,
  subject               text,
  notes                 text,
  terms                 text,
  subtotal              numeric(14,2) not null default 0,    -- computed
  discount_total        numeric(14,2) not null default 0,    -- computed
  total                 numeric(14,2) not null default 0,    -- computed
  converted_invoice_id  uuid,                                -- FK added after invoices
  converted_at          timestamptz,
  created_by            uuid references auth.users (id) on delete set null,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  unique (org_id, id),
  unique (org_id, quotation_number),
  foreign key (org_id, client_id) references public.clients (org_id, id),
  check (valid_until is null or valid_until >= issue_date),
  check ((status = 'converted') = (converted_invoice_id is not null))
);
comment on table public.quotations is 'Quotations. Intentionally tax-free: no GST/tax columns.';
create index idx_quotations_org_status on public.quotations (org_id, status, issue_date desc);
create index idx_quotations_client     on public.quotations (client_id);

create table public.quotation_items (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  quotation_id     uuid not null,
  position         integer not null default 0,
  catalog_item_id  uuid,
  description      text not null check (length(trim(description)) > 0),
  unit             text not null default 'nos',
  quantity         numeric(14,3) not null check (quantity > 0),
  unit_price       numeric(14,2) not null check (unit_price >= 0),
  discount         numeric(14,2) not null default 0 check (discount >= 0),
  amount           numeric(14,2) generated always as (round(quantity * unit_price - discount, 2)) stored,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  check (discount <= round(quantity * unit_price, 2)),
  foreign key (org_id, quotation_id)    references public.quotations (org_id, id) on delete cascade,
  foreign key (org_id, catalog_item_id) references public.catalog_items (org_id, id) on delete set null (catalog_item_id)
);
comment on table public.quotation_items is 'Quotation lines. Intentionally tax-free: no GST/tax columns.';
create index idx_quotation_items_parent on public.quotation_items (quotation_id, position);

create trigger trg_quotation_items_guard
  before insert or update or delete on public.quotation_items
  for each row execute function public.guard_line_item(
    'quotations', 'quotation_id', '{draft,sent,accepted,rejected,expired}', 'quotation');

create trigger trg_quotation_items_totals
  after insert or update or delete on public.quotation_items
  for each row execute function public.recalc_document_totals('quotations', 'quotation_id');

-- -------------------------------------------------------------- invoices ----
create table public.invoices (
  id              uuid primary key default gen_random_uuid(),
  org_id          uuid not null references public.organizations (id) on delete cascade,
  invoice_number  text,                                      -- INV/2026-27/0001, assigned on issue
  quotation_id    uuid unique,                               -- one invoice per quotation
  client_id       uuid not null,
  status          public.invoice_status not null default 'draft',
  issue_date      date not null default current_date,
  due_date        date,
  subject         text,
  notes           text,
  terms           text,
  subtotal        numeric(14,2) not null default 0,          -- computed
  discount_total  numeric(14,2) not null default 0,          -- computed
  total           numeric(14,2) not null default 0,          -- computed
  amount_paid     numeric(14,2) not null default 0,          -- computed from payments
  balance_due     numeric(14,2) generated always as (total - amount_paid) stored,
  payment_status  public.payment_status not null default 'unpaid', -- computed
  issued_at       timestamptz,
  cancelled_at    timestamptz,
  cancel_reason   text,
  created_by      uuid references auth.users (id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (org_id, id),
  unique (org_id, invoice_number),
  foreign key (org_id, client_id)    references public.clients (org_id, id),
  foreign key (org_id, quotation_id) references public.quotations (org_id, id),
  check (status = 'draft' or (invoice_number is not null and due_date is not null)),
  check (due_date is null or due_date >= issue_date),
  check (amount_paid >= 0 and amount_paid <= total)
);
create index idx_invoices_org_status on public.invoices (org_id, status, issue_date desc);
create index idx_invoices_org_payment on public.invoices (org_id, payment_status, due_date);
create index idx_invoices_client      on public.invoices (client_id);

alter table public.quotations
  add constraint fk_quotations_converted_invoice
  foreign key (converted_invoice_id) references public.invoices (id);

create table public.invoice_items (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null,
  invoice_id       uuid not null,
  position         integer not null default 0,
  catalog_item_id  uuid,
  description      text not null check (length(trim(description)) > 0),
  unit             text not null default 'nos',
  quantity         numeric(14,3) not null check (quantity > 0),
  unit_price       numeric(14,2) not null check (unit_price >= 0),
  discount         numeric(14,2) not null default 0 check (discount >= 0),
  amount           numeric(14,2) generated always as (round(quantity * unit_price - discount, 2)) stored,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  check (discount <= round(quantity * unit_price, 2)),
  foreign key (org_id, invoice_id)      references public.invoices (org_id, id) on delete cascade,
  foreign key (org_id, catalog_item_id) references public.catalog_items (org_id, id) on delete set null (catalog_item_id)
);
create index idx_invoice_items_parent on public.invoice_items (invoice_id, position);

create trigger trg_invoice_items_guard
  before insert or update or delete on public.invoice_items
  for each row execute function public.guard_line_item('invoices', 'invoice_id', '{draft}', 'invoice');

create trigger trg_invoice_items_totals
  after insert or update or delete on public.invoice_items
  for each row execute function public.recalc_document_totals('invoices', 'invoice_id');

-- ------------------------------------------------------- quotation rules ----
create or replace function public.quotation_before_write()
returns trigger language plpgsql set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.status = 'converted' then
      raise exception 'Use convert_quotation_to_invoice() to convert a quotation';
    end if;
    new.quotation_number     := public.next_document_number(new.org_id, 'quotation', new.issue_date);
    new.subtotal             := 0;
    new.discount_total       := 0;
    new.total                := 0;
    new.converted_invoice_id := null;
    new.converted_at         := null;
    new.created_by           := coalesce(new.created_by, auth.uid());
    return new;
  end if;

  -- UPDATE
  if new.quotation_number is distinct from old.quotation_number then
    raise exception 'Quotation numbers cannot be changed';
  end if;
  if new.org_id is distinct from old.org_id then
    raise exception 'Documents cannot be moved between organizations';
  end if;
  if pg_trigger_depth() < 2
     and (new.subtotal, new.discount_total, new.total)
         is distinct from (old.subtotal, old.discount_total, old.total) then
    raise exception 'Quotation totals are calculated from line items';
  end if;

  if old.status = 'converted' then
    -- only allowed change: revert issued by deleting its draft invoice
    if not (pg_trigger_depth() >= 2 and new.status = 'accepted' and new.converted_invoice_id is null) then
      raise exception 'Quotation % has been converted to an invoice and is read-only', old.quotation_number;
    end if;
  elsif new.status = 'converted' then
    if new.converted_invoice_id is null
       or not exists (select 1 from public.invoices
                      where id = new.converted_invoice_id and quotation_id = new.id) then
      raise exception 'Use convert_quotation_to_invoice() to convert a quotation';
    end if;
  end if;

  new.updated_at := now();
  return new;
end $$;

create trigger trg_quotations_before_write
  before insert or update on public.quotations
  for each row execute function public.quotation_before_write();

-- --------------------------------------------------------- invoice rules ----
-- Lifecycle: draft -> issued -> cancelled. Numbers are assigned at the moment
-- of issue (so deleted drafts never leave gaps). Issued invoices are never
-- deleted; cancel them instead.
create or replace function public.invoice_before_write()
returns trigger language plpgsql set search_path = public as $$
declare
  v_terms integer;
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'Invoices are created as draft, then issued';
    end if;
    new.invoice_number := null;
    new.subtotal       := 0;
    new.discount_total := 0;
    new.total          := 0;
    new.amount_paid    := 0;
    new.payment_status := 'unpaid';
    new.issued_at      := null;
    new.cancelled_at   := null;
    new.created_by     := coalesce(new.created_by, auth.uid());
    return new;
  end if;

  -- UPDATE
  if old.status = 'cancelled' then
    raise exception 'Invoice % is cancelled and read-only', old.invoice_number;
  end if;
  if new.org_id is distinct from old.org_id then
    raise exception 'Documents cannot be moved between organizations';
  end if;
  if old.invoice_number is not null and new.invoice_number is distinct from old.invoice_number then
    raise exception 'Invoice numbers cannot be changed';
  end if;
  if old.invoice_number is null then
    new.invoice_number := null;  -- only the issue step below may assign it
  end if;
  if pg_trigger_depth() < 2
     and (new.subtotal, new.discount_total, new.total, new.amount_paid, new.payment_status)
         is distinct from (old.subtotal, old.discount_total, old.total, old.amount_paid, old.payment_status) then
    raise exception 'Invoice totals and payment status are calculated automatically';
  end if;

  if new.status <> old.status then
    if not ((old.status = 'draft'  and new.status = 'issued')
         or (old.status = 'issued' and new.status = 'cancelled')) then
      raise exception 'Invalid invoice status change: % -> %', old.status, new.status;
    end if;
  elsif old.status = 'issued'
        and (new.client_id, new.issue_date, new.due_date, new.quotation_id)
            is distinct from (old.client_id, old.issue_date, old.due_date, old.quotation_id) then
    raise exception 'Issued invoices cannot be edited; cancel and re-issue instead';
  end if;

  if new.status = 'issued' and old.status = 'draft' then
    if not exists (select 1 from public.invoice_items where invoice_id = new.id) then
      raise exception 'Add at least one line item before issuing the invoice';
    end if;
    select default_payment_terms_days into v_terms from public.organizations where id = new.org_id;
    new.due_date       := coalesce(new.due_date, new.issue_date + v_terms);
    new.invoice_number := public.next_document_number(new.org_id, 'invoice', new.issue_date);
    new.issued_at      := now();
  end if;

  if new.status = 'cancelled' and old.status = 'issued' then
    if old.amount_paid > 0 then
      raise exception 'Cannot cancel an invoice with recorded payments; remove the payments first';
    end if;
    new.cancelled_at := now();
  end if;

  new.updated_at := now();
  return new;
end $$;

create trigger trg_invoices_before_write
  before insert or update on public.invoices
  for each row execute function public.invoice_before_write();

create or replace function public.invoice_before_delete()
returns trigger language plpgsql set search_path = public as $$
begin
  if old.status <> 'draft' then
    raise exception 'Only draft invoices can be deleted; cancel issued invoices instead';
  end if;
  -- Release the source quotation so it can be converted again.
  update public.quotations
     set status = 'accepted', converted_invoice_id = null, converted_at = null
   where converted_invoice_id = old.id;
  return old;
end $$;

create trigger trg_invoices_before_delete
  before delete on public.invoices
  for each row execute function public.invoice_before_delete();

-- -------------------------------------------------------------- payments ----
create table public.payments (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null,
  invoice_id  uuid not null,
  amount      numeric(14,2) not null check (amount > 0),
  paid_on     date not null default current_date,
  method      public.payment_method not null default 'bank_transfer',
  reference   text,                         -- UTR / cheque no. / UPI ref
  notes       text,
  created_by  uuid references auth.users (id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  foreign key (org_id, invoice_id) references public.invoices (org_id, id)
);
create index idx_payments_invoice on public.payments (invoice_id);
create index idx_payments_org_date on public.payments (org_id, paid_on desc);

create or replace function public.payment_before_write()
returns trigger language plpgsql set search_path = public as $$
declare
  v_org    uuid;
  v_status public.invoice_status;
begin
  select org_id, status into v_org, v_status from public.invoices where id = new.invoice_id;
  if v_org is null then
    raise exception 'Invoice not found';
  end if;
  if v_status <> 'issued' then
    raise exception 'Payments can only be recorded against issued invoices (invoice is %)', v_status;
  end if;
  new.org_id := v_org;
  if tg_op = 'UPDATE' then
    new.updated_at := now();
  end if;
  return new;
end $$;

create trigger trg_payments_before_write
  before insert or update on public.payments
  for each row execute function public.payment_before_write();

create or replace function public.sync_invoice_payments()
returns trigger language plpgsql set search_path = public as $$
declare
  v_id    uuid;
  v_paid  numeric(14,2);
  v_total numeric(14,2);
begin
  for v_id in
    select distinct x from unnest(array[old.invoice_id, new.invoice_id]) as x where x is not null
  loop
    select coalesce(sum(amount), 0) into v_paid  from public.payments where invoice_id = v_id;
    select total                    into v_total from public.invoices where id = v_id;
    if v_paid > v_total then
      raise exception 'Payments (%) would exceed the invoice total (%)', v_paid, v_total;
    end if;
    update public.invoices
       set amount_paid    = v_paid,
           payment_status = case
                              when v_paid = 0       then 'unpaid'::public.payment_status
                              when v_paid < v_total then 'partially_paid'::public.payment_status
                              else                       'paid'::public.payment_status
                            end
     where id = v_id;
  end loop;
  return null;
end $$;

create trigger trg_payments_sync
  after insert or update or delete on public.payments
  for each row execute function public.sync_invoice_payments();

-- ------------------------------------------------ one-click conversion ------
-- Copies the quotation + its lines into a new invoice in one transaction,
-- marks the quotation 'converted', and (by default) issues the invoice so it
-- receives its sequential number immediately. Runs as the caller => RLS applies.
create or replace function public.convert_quotation_to_invoice(
  p_quotation_id uuid,
  p_issue        boolean default true
) returns uuid
language plpgsql set search_path = public as $$
declare
  q       public.quotations%rowtype;
  v_terms integer;
  v_inv   uuid;
begin
  select * into q from public.quotations where id = p_quotation_id for update;
  if not found then
    raise exception 'Quotation not found';
  end if;
  if q.status = 'converted' then
    raise exception 'Quotation % has already been converted to an invoice', q.quotation_number;
  end if;
  if q.status = 'rejected' then
    raise exception 'Rejected quotations cannot be converted';
  end if;
  if not exists (select 1 from public.quotation_items where quotation_id = q.id) then
    raise exception 'Quotation % has no line items', q.quotation_number;
  end if;

  select default_payment_terms_days into v_terms from public.organizations where id = q.org_id;

  insert into public.invoices (org_id, quotation_id, client_id, status, issue_date, due_date,
                               subject, notes, terms)
  values (q.org_id, q.id, q.client_id, 'draft', current_date, current_date + v_terms,
          q.subject, q.notes, q.terms)
  returning id into v_inv;

  insert into public.invoice_items (org_id, invoice_id, position, catalog_item_id,
                                    description, unit, quantity, unit_price, discount)
  select org_id, v_inv, position, catalog_item_id, description, unit, quantity, unit_price, discount
    from public.quotation_items
   where quotation_id = q.id
   order by position;

  update public.quotations
     set status = 'converted', converted_invoice_id = v_inv, converted_at = now()
   where id = q.id;

  if p_issue then
    update public.invoices set status = 'issued' where id = v_inv;
  end if;

  return v_inv;
end $$;

-- ------------------------------------------------------- reporting view -----
-- 'overdue' is derived from due_date at read time, so it never goes stale and
-- needs no scheduled job.
create or replace view public.invoice_overview
with (security_invoker = true) as
select
  i.*,
  c.name as client_name,
  q.quotation_number,
  (i.status = 'issued' and i.payment_status <> 'paid' and i.due_date < current_date) as is_overdue,
  case
    when i.status <> 'issued' then i.status::text
    when i.payment_status <> 'paid' and i.due_date < current_date then 'overdue'
    else i.payment_status::text
  end as collection_status,
  case
    when i.status = 'issued' and i.payment_status <> 'paid' and i.due_date < current_date
      then current_date - i.due_date
    else 0
  end as days_overdue
from public.invoices i
join public.clients c on c.id = i.client_id
left join public.quotations q on q.id = i.quotation_id;
