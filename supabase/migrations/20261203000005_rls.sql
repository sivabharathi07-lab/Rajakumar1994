-- =============================================================================
-- 0005 ROW LEVEL SECURITY
-- =============================================================================
-- Roles: owner > admin > member > viewer
--   viewer  : read only
--   member  : create / edit documents, record payments and expenses
--   admin   : + approve POs, edit/delete payments, manage members & settings
--   owner   : everything (at least one per org, enforced by trigger)
-- =============================================================================

-- --------------------------------------------- standard org-scoped tables ---
do $$
declare
  t text;
begin
  foreach t in array array[
    'clients', 'catalog_items',
    'quotations', 'quotation_items',
    'invoices', 'invoice_items',
    'vendors', 'purchase_orders', 'purchase_order_items',
    'expense_categories', 'expenses', 'expense_receipts'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format($p$create policy "%1$s: members read"   on public.%1$I for select to authenticated using (public.is_org_member(org_id))$p$, t);
    execute format($p$create policy "%1$s: writers insert" on public.%1$I for insert to authenticated with check (public.can_write_org(org_id))$p$, t);
    execute format($p$create policy "%1$s: writers update" on public.%1$I for update to authenticated using (public.can_write_org(org_id)) with check (public.can_write_org(org_id))$p$, t);
    execute format($p$create policy "%1$s: writers delete" on public.%1$I for delete to authenticated using (public.can_write_org(org_id))$p$, t);
  end loop;
end $$;

-- ---------------------------------------------------------------- payments --
-- Members can record payments; only owner/admin can correct or remove them.
alter table public.payments enable row level security;
create policy "payments: members read"   on public.payments for select to authenticated
  using (public.is_org_member(org_id));
create policy "payments: writers insert" on public.payments for insert to authenticated
  with check (public.can_write_org(org_id));
create policy "payments: admins update"  on public.payments for update to authenticated
  using      (public.has_org_role(org_id, array['owner','admin']::public.org_role[]))
  with check (public.has_org_role(org_id, array['owner','admin']::public.org_role[]));
create policy "payments: admins delete"  on public.payments for delete to authenticated
  using (public.has_org_role(org_id, array['owner','admin']::public.org_role[]));

-- ------------------------------------------------------ read-only tables ----
alter table public.po_approval_events enable row level security;
create policy "po_approval_events: members read" on public.po_approval_events for select to authenticated
  using (public.is_org_member(org_id));

alter table public.document_sequences enable row level security;
create policy "document_sequences: members read" on public.document_sequences for select to authenticated
  using (public.is_org_member(org_id));

-- ----------------------------------------------------------- organizations --
-- Created only through create_organization() (security definer).
alter table public.organizations enable row level security;
create policy "organizations: members read" on public.organizations for select to authenticated
  using (public.is_org_member(id));
create policy "organizations: admins update" on public.organizations for update to authenticated
  using      (public.has_org_role(id, array['owner','admin']::public.org_role[]))
  with check (public.has_org_role(id, array['owner','admin']::public.org_role[]));
create policy "organizations: owners delete" on public.organizations for delete to authenticated
  using (public.has_org_role(id, array['owner']::public.org_role[]));

-- ------------------------------------------------------------- org_members --
alter table public.org_members enable row level security;
create policy "org_members: members read" on public.org_members for select to authenticated
  using (public.is_org_member(org_id));
create policy "org_members: admins insert" on public.org_members for insert to authenticated
  with check (public.has_org_role(org_id, array['owner','admin']::public.org_role[])
              and (role <> 'owner' or public.has_org_role(org_id, array['owner']::public.org_role[])));
create policy "org_members: admins update" on public.org_members for update to authenticated
  using      (public.has_org_role(org_id, array['owner','admin']::public.org_role[]))
  with check (public.has_org_role(org_id, array['owner','admin']::public.org_role[])
              and (role <> 'owner' or public.has_org_role(org_id, array['owner']::public.org_role[])));
create policy "org_members: admins delete" on public.org_members for delete to authenticated
  using (public.has_org_role(org_id, array['owner','admin']::public.org_role[]) or user_id = auth.uid());

-- ---------------------------------------------------------------- profiles --
alter table public.profiles enable row level security;
create policy "profiles: self or teammates read" on public.profiles for select to authenticated
  using (
    id = auth.uid()
    or exists (
      select 1
      from public.org_members me
      join public.org_members them on them.org_id = me.org_id
      where me.user_id = auth.uid() and them.user_id = profiles.id
    )
  );
create policy "profiles: self update" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- ------------------------------------------------------------ function ACL --
-- Internal helpers are not meant to be called directly over the API.
revoke execute on function public.next_document_number(uuid, public.document_type, date) from public, anon;
revoke execute on function public.create_organization(text)                       from public, anon;
revoke execute on function public.convert_quotation_to_invoice(uuid, boolean)      from public, anon;
grant  execute on function public.create_organization(text)                       to authenticated;
grant  execute on function public.convert_quotation_to_invoice(uuid, boolean)      to authenticated;
grant  execute on function public.next_document_number(uuid, public.document_type, date) to authenticated;
