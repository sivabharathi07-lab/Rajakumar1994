-- =============================================================================
-- Schema smoke test (psql script). Runs in one transaction, rolls back at end.
--   Local Supabase:
--     psql "postgresql://postgres:postgres@127.0.0.1:54322/postgres" -f supabase/tests/smoke_test.sql
-- Stops with an error on the first failed assertion; prints ALL CHECKS PASSED.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\o /dev/null
begin;

create function pg_temp.expect_error(p_sql text, p_pattern text) returns void
language plpgsql as $$
begin
  execute p_sql;
  raise exception 'EXPECTED FAILURE DID NOT HAPPEN: %', p_sql;
exception when others then
  if sqlerrm like 'EXPECTED FAILURE%' then raise; end if;
  if sqlerrm !~* p_pattern then
    raise exception 'Wrong error for [%]: got "%", expected /%/', p_sql, sqlerrm, p_pattern;
  end if;
end $$;

create function pg_temp.check(p_ok boolean, p_msg text) returns void
language plpgsql as $$
begin
  if p_ok is not true then raise exception 'ASSERTION FAILED: %', p_msg; end if;
  raise notice 'ok - %', p_msg;
end $$;

-- ================================================= 1. no tax on quotations ==
select pg_temp.check(
  not exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name in ('quotations', 'quotation_items', 'invoices', 'invoice_items', 'invoice_overview')
      and column_name ~* '(tax|gst|cgst|sgst|igst|cess|hsn|sac|vat)'),
  'quotation & invoice tables contain no tax/GST columns');

-- ============================================================= 2. users ====
insert into auth.users (id, email, raw_user_meta_data) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'owner@a.test',  '{"full_name":"Owner A"}'),
  ('cccccccc-0000-0000-0000-000000000003', 'member@a.test', '{}'),
  ('bbbbbbbb-0000-0000-0000-000000000002', 'owner@b.test',  '{}'),
  ('dddddddd-0000-0000-0000-000000000004', 'viewer@a.test', '{}');
select pg_temp.check((select count(*) from public.profiles where id in (
  'aaaaaaaa-0000-0000-0000-000000000001', 'bbbbbbbb-0000-0000-0000-000000000002',
  'cccccccc-0000-0000-0000-000000000003', 'dddddddd-0000-0000-0000-000000000004')) = 4,
  'profiles created on sign-up');

select public.fiscal_year_label(current_date, 4) as fy \gset

-- ===================================================== 3. owner A setup ====
set local role authenticated;
select set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', true);

select public.create_organization('Acme Concrete') as org_a \gset
select pg_temp.check((select count(*) from public.expense_categories where org_id = :'org_a') = 10,
                     'default expense categories seeded');

insert into public.org_members (org_id, user_id, role) values
  (:'org_a', 'cccccccc-0000-0000-0000-000000000003', 'member'),
  (:'org_a', 'dddddddd-0000-0000-0000-000000000004', 'viewer');

insert into public.clients (org_id, name) values (:'org_a', 'BuildRight Infra') returning id as client_id \gset

-- ============================================================ 4. quotation ==
insert into public.quotations (org_id, client_id, subject)
values (:'org_a', :'client_id', 'M25 supply') returning id as q1 \gset

insert into public.quotation_items (org_id, quotation_id, position, description, unit, quantity, unit_price, discount) values
  (:'org_a', :'q1', 1, 'M25 RMC',      'cum', 40, 5200, 2000),
  (:'org_a', :'q1', 2, 'Pump charges', 'nos',  1, 8500,    0);

select pg_temp.check(
  (select subtotal = 216500 and discount_total = 2000 and total = 214500 from public.quotations where id = :'q1'),
  'quotation totals recomputed from line items');
select pg_temp.check(
  (select quotation_number = 'QT/' || :'fy' || '/0001' from public.quotations where id = :'q1'),
  'quotation number QT/<FY>/0001');
select pg_temp.expect_error(format('update public.quotations set total = 1 where id = %L', :'q1'),
                            'calculated from line items');
select pg_temp.expect_error(format($$select public.next_document_number(%L, 'invoice')$$, :'org_a'),
                            'assigned automatically');
select pg_temp.expect_error(format($$update public.quotations set status = 'converted' where id = %L$$, :'q1'),
                            'convert_quotation_to_invoice');

-- ============================================= 5. one-click convert ========
update public.quotations set status = 'accepted' where id = :'q1';
select public.convert_quotation_to_invoice(:'q1') as inv1 \gset

select pg_temp.check(
  (select status = 'issued' and invoice_number = 'INV/' || :'fy' || '/0001'
          and total = 214500 and due_date = current_date + 30
     from public.invoices where id = :'inv1'),
  'converted invoice issued as INV/<FY>/0001 with same total and 30-day terms');
select pg_temp.check((select count(*) from public.invoice_items where invoice_id = :'inv1') = 2,
                     'line items copied');
select pg_temp.check(
  (select status = 'converted' and converted_invoice_id = :'inv1' from public.quotations where id = :'q1'),
  'quotation marked converted and linked');
select pg_temp.expect_error(format('select public.convert_quotation_to_invoice(%L)', :'q1'),
                            'already been converted');
select pg_temp.expect_error(format($$update public.quotation_items set quantity = 1 where quotation_id = %L$$, :'q1'),
                            'cannot be changed while the quotation is converted');
select pg_temp.expect_error(format($$update public.invoice_items set unit_price = 1 where invoice_id = %L$$, :'inv1'),
                            'cannot be changed while the invoice is issued');
select pg_temp.expect_error(format($$update public.invoices set invoice_number = 'X' where id = %L$$, :'inv1'),
                            'cannot be changed');
select pg_temp.expect_error(format('delete from public.invoices where id = %L', :'inv1'),
                            'Only draft invoices');

-- second quotation -> converted as draft, then deleted -> quotation released
insert into public.quotations (org_id, client_id) values (:'org_a', :'client_id') returning id as q2 \gset
insert into public.quotation_items (org_id, quotation_id, description, quantity, unit_price)
values (:'org_a', :'q2', 'M30 RMC', 10, 5600);
select public.convert_quotation_to_invoice(:'q2', false) as inv2 \gset
select pg_temp.check((select invoice_number is null and status = 'draft' from public.invoices where id = :'inv2'),
                     'draft invoice has no number yet');
delete from public.invoices where id = :'inv2';
select pg_temp.check((select status = 'accepted' and converted_invoice_id is null from public.quotations where id = :'q2'),
                     'deleting draft invoice releases its quotation');
select public.convert_quotation_to_invoice(:'q2') as inv2 \gset
select pg_temp.check((select invoice_number = 'INV/' || :'fy' || '/0002' from public.invoices where id = :'inv2'),
                     'no gap in invoice numbers after deleting a draft');

-- ================================================== 6. payment tracking ====
insert into public.payments (org_id, invoice_id, amount, method, reference)
values (:'org_a', :'inv1', 100000, 'bank_transfer', 'UTR123');
select pg_temp.check(
  (select payment_status = 'partially_paid' and amount_paid = 100000 and balance_due = 114500
     from public.invoices where id = :'inv1'),
  'partial payment -> partially_paid, balance 114500');
select pg_temp.expect_error(
  format($$insert into public.payments (org_id, invoice_id, amount) values (%L, %L, 200000)$$, :'org_a', :'inv1'),
  'exceed the invoice total');
insert into public.payments (org_id, invoice_id, amount, method) values (:'org_a', :'inv1', 114500, 'upi');
select pg_temp.check((select payment_status = 'paid' and balance_due = 0 from public.invoices where id = :'inv1'),
                     'full payment -> paid');
select pg_temp.expect_error(format($$update public.invoices set payment_status = 'unpaid' where id = %L$$, :'inv1'),
                            'calculated automatically');
select pg_temp.expect_error(format($$update public.invoices set status = 'cancelled' where id = %L$$, :'inv1'),
                            'recorded payments');
select pg_temp.check(
  (select collection_status = 'unpaid' and not is_overdue from public.invoice_overview where id = :'inv2'),
  'invoice_overview: unpaid, not overdue');

-- ================================================ 7. purchase orders =======
insert into public.vendors (org_id, name, category) values (:'org_a', 'UltraTech Dealer', 'Cement')
returning id as vendor_id \gset
insert into public.purchase_orders (org_id, vendor_id) values (:'org_a', :'vendor_id') returning id as po1 \gset
select pg_temp.check((select po_number = 'PO/' || :'fy' || '/0001' from public.purchase_orders where id = :'po1'),
                     'PO number PO/<FY>/0001');
select pg_temp.expect_error(format($$update public.purchase_orders set status = 'pending_approval' where id = %L$$, :'po1'),
                            'at least one line item');
insert into public.purchase_order_items (org_id, purchase_order_id, description, unit, quantity, unit_price)
values (:'org_a', :'po1', 'OPC 53 cement', 'bag', 500, 365);
update public.purchase_orders set status = 'pending_approval' where id = :'po1';
select pg_temp.expect_error(format($$update public.purchase_order_items set quantity = 1 where purchase_order_id = %L$$, :'po1'),
                            'pending_approval');
select pg_temp.expect_error(format($$update public.purchase_orders set status = 'closed' where id = %L$$, :'po1'),
                            'Invalid purchase order status');

-- member C cannot approve
select set_config('request.jwt.claim.sub', 'cccccccc-0000-0000-0000-000000000003', true);
select pg_temp.expect_error(format($$update public.purchase_orders set status = 'approved' where id = %L$$, :'po1'),
                            'owner or admin');
-- ...but can record expenses
insert into public.expenses (org_id, amount, category_id, vendor_id, description)
select :'org_a', 2450, id, :'vendor_id', 'Diesel for pump' from public.expense_categories
where org_id = :'org_a' and name = 'Fuel'
returning id as exp1 \gset

-- owner A: reject needs a reason; revise; resubmit; approve
select set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-0000-0000-000000000001', true);
select pg_temp.expect_error(format($$update public.purchase_orders set status = 'rejected' where id = %L$$, :'po1'),
                            'rejection reason');
update public.purchase_orders set status = 'rejected', rejection_reason = 'Rate too high' where id = :'po1';
update public.purchase_order_items set unit_price = 355 where purchase_order_id = :'po1';
update public.purchase_orders set status = 'draft' where id = :'po1';
update public.purchase_orders set status = 'pending_approval' where id = :'po1';
update public.purchase_orders set status = 'approved' where id = :'po1';
select pg_temp.check(
  (select status = 'approved' and total = 177500 and decided_by = 'aaaaaaaa-0000-0000-0000-000000000001'
     from public.purchase_orders where id = :'po1'),
  'PO approved by owner with revised total 177500');
select pg_temp.check(
  (select array_agg(to_status::text) from public.po_approval_events where purchase_order_id = :'po1')
  @> array['draft','pending_approval','rejected','approved'],
  'approval history logged');
select pg_temp.expect_error(
  format($$insert into public.po_approval_events (org_id, purchase_order_id, to_status) values (%L, %L, 'approved')$$, :'org_a', :'po1'),
  'row-level security');

-- ===================================================== 8. receipts =========
select pg_temp.expect_error(
  format($$insert into public.expense_receipts (expense_id, storage_path, file_name, mime_type, size_bytes)
           values (%L, 'wrong/path.jpg', 'r.jpg', 'image/jpeg', 1000)$$, :'exp1'),
  'Receipt path must be');
insert into public.expense_receipts (expense_id, storage_path, file_name, mime_type, size_bytes)
values (:'exp1', :'org_a' || '/expenses/' || :'exp1' || '/r1.jpg', 'bill.jpg', 'image/jpeg', 182000);
select pg_temp.expect_error(
  format($$insert into public.expense_receipts (expense_id, storage_path, file_name, mime_type, size_bytes)
           values (%L, %L, 'x.pdf', 'application/pdf', 1000)$$, :'exp1', :'org_a' || '/expenses/' || :'exp1' || '/x.pdf'),
  'mime_type');
select pg_temp.check((select receipt_count = 1 and category_name = 'Fuel' from public.expense_overview where id = :'exp1'),
                     'expense_overview shows category and receipt count');
insert into storage.objects (bucket_id, name) values ('receipts', :'org_a' || '/expenses/' || :'exp1' || '/r1.jpg');

-- ======================================================= 9. viewer role ====
select set_config('request.jwt.claim.sub', 'dddddddd-0000-0000-0000-000000000004', true);
select pg_temp.check((select count(*) from public.invoices) = 2, 'viewer can read invoices');
select pg_temp.expect_error(format($$insert into public.clients (org_id, name) values (%L, 'X')$$, :'org_a'),
                            'row-level security');

-- ================================================ 10. tenant isolation ====
select set_config('request.jwt.claim.sub', 'bbbbbbbb-0000-0000-0000-000000000002', true);
select public.create_organization('Other Co') as org_b \gset
select pg_temp.check(
  (select count(*) from public.invoices) = 0
  and (select count(*) from public.quotations) = 0
  and (select count(*) from public.expenses) = 0
  and (select count(*) from public.vendors) = 0
  and (select count(*) from storage.objects where bucket_id = 'receipts') = 0,
  'org B sees none of org A''s data or files');
select pg_temp.expect_error(format($$insert into public.clients (org_id, name) values (%L, 'Hijack')$$, :'org_a'),
                            'row-level security');
select pg_temp.expect_error(format('select public.convert_quotation_to_invoice(%L)', :'q2'), 'not found');
select pg_temp.expect_error(
  format($$insert into storage.objects (bucket_id, name) values ('receipts', %L)$$, :'org_a' || '/expenses/x/evil.jpg'),
  'row-level security');
insert into public.clients (org_id, name) values (:'org_b', 'B Client') returning id as client_b \gset
insert into public.quotations (org_id, client_id) values (:'org_b', :'client_b') returning quotation_number as qb \gset
select pg_temp.check(:'qb' = 'QT/' || :'fy' || '/0001', 'numbering is per organization');

\o
\echo ALL CHECKS PASSED
rollback;
