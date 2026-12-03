# Billing & Expense Manager

Cloud billing and expense management: **quotations → one-click invoices → payments**, **purchase orders with approvals**, and **expenses with receipt photos**.

**Stack:** Next.js 16 (App Router, Server Actions) · Tailwind CSS 4 · Supabase (Postgres, Auth, Storage, RLS) · `@react-pdf/renderer` for PDFs · Zod.

> **Phase 1 (this commit):** database schema, security model, and project skeleton.
> Business rules live in Postgres (triggers and functions), so the UI can't get around them.
> Tested by `supabase/tests/smoke_test.sql` (21 checks).

---

## Non-negotiable rules and where they are enforced

| Rule | Enforcement |
|---|---|
| **No GST / tax fields on quotations** | Tables have no tax columns. The smoke test fails if a column matching `tax\|gst\|cgst\|sgst\|igst\|cess\|hsn\|sac\|vat` appears. The Zod schemas are `.strict()`, so any stray `gst` key is rejected. Invoices copy quotations 1:1, so they're tax-free too. |
| **One-click Convert to Invoice** | `convert_quotation_to_invoice(quotation_id, issue := true)`. In one transaction it locks the quotation, copies the header and lines, marks it `converted`, and issues the invoice. A double click fails with "already converted". |
| **Sequential invoice numbers** | `INV/2026-27/0001`: a counter per org, per document type, per fiscal year (April start, configurable). The number is assigned **at issue**, under a row lock, so drafts never burn numbers and there are no gaps. Numbers can't be edited, and issued invoices can't be deleted (only cancelled). |
| **Payment tracking** | `payments` rows drive `amount_paid`, `balance_due` and `payment_status` (`unpaid → partially_paid → paid`). Overpayment is rejected. `overdue` is computed at read time in `invoice_overview`, so no cron job is needed. |
| **PO approvals** | `draft → pending_approval → approved / rejected → closed / cancelled`. Only owners and admins can approve or reject, a rejection needs a reason, and every change is logged to `po_approval_events`, which users can't write to. |
| **Receipts in cloud storage** | Private bucket `receipts` at `{org_id}/expenses/{expense_id}/{uuid}.jpg`. Images only, up to 10 MB. Storage RLS checks org membership. |
| **Totals can't be tampered with** | Subtotal, discount and total are recomputed from line items by trigger. Direct writes to those fields are rejected. |
| **Tenant isolation** | Every table has `org_id` plus RLS. Composite foreign keys `(org_id, id)` stop a document from referencing another org's client, vendor or category. |

---

## Database schema

```mermaid
erDiagram
  organizations ||--o{ org_members : has
  organizations ||--o{ document_sequences : numbers
  auth_users ||--|| profiles : has
  auth_users ||--o{ org_members : joins

  organizations ||--o{ clients : ""
  clients ||--o{ quotations : ""
  quotations ||--|{ quotation_items : ""
  quotations |o--o| invoices : "converts to"
  clients ||--o{ invoices : ""
  invoices ||--|{ invoice_items : ""
  invoices ||--o{ payments : ""
  catalog_items |o--o{ quotation_items : "optional"

  organizations ||--o{ vendors : ""
  vendors ||--o{ purchase_orders : ""
  purchase_orders ||--|{ purchase_order_items : ""
  purchase_orders ||--o{ po_approval_events : ""

  organizations ||--o{ expense_categories : ""
  expense_categories ||--o{ expenses : ""
  vendors |o--o{ expenses : "optional"
  purchase_orders |o--o{ expenses : "optional"
  expenses ||--o{ expense_receipts : "images in Storage"
```

| Migration | Contents |
|---|---|
| `0001_core` | `organizations` (prefixes, fiscal-year start, payment terms, bank details), `profiles`, `org_members` (owner/admin/member/viewer), `document_sequences`, `next_document_number()`, `create_organization()` (also seeds 10 expense categories), totals helper |
| `0002_sales` | `clients`, `catalog_items`, `quotations`, `quotation_items`, `invoices`, `invoice_items`, `payments`, conversion function, `invoice_overview` view |
| `0003_purchasing` | `vendors`, `purchase_orders`, `purchase_order_items`, `po_approval_events`, workflow triggers |
| `0004_expenses_storage` | `expense_categories`, `expenses`, `expense_receipts`, `expense_overview` view, `receipts` + `org-assets` buckets and their policies |
| `0005_rls` | Row-level security on every table, plus function grants |

**Status lifecycles**

- Quotation: `draft · sent · accepted · rejected · expired → converted` (read-only after conversion. Deleting the *draft* invoice releases it.)
- Invoice: `draft → issued → cancelled` (cancelling is blocked while payments exist). Payment status: `unpaid · partially_paid · paid`, plus `overdue` in the view.
- Purchase order: see the diagram at the top of `0003_purchasing.sql`. Line items can only be edited in `draft` or `rejected`.

**Roles:** `viewer` can only read. `member` can create and edit documents, record payments and log expenses. `admin` can also approve POs, edit or delete payments, and manage members and settings. `owner` can do everything (every org keeps at least one owner).

---

## Project structure

`✓` = created in this phase · `○` = next phase

```
billing-app/
├── supabase/
│   ├── migrations/
│   │   ├── 20261203000001_core.sql                ✓
│   │   ├── 20261203000002_sales.sql               ✓
│   │   ├── 20261203000003_purchasing.sql          ✓
│   │   ├── 20261203000004_expenses_storage.sql    ✓
│   │   └── 20261203000005_rls.sql                 ✓
│   ├── tests/smoke_test.sql                       ✓  21 checks, rolls back
│   └── config.toml                                   created by `supabase init`
├── src/
│   ├── proxy.ts                                   ✓  session refresh + auth gate (Next 16 "proxy")
│   ├── app/
│   │   ├── layout.tsx · globals.css · page.tsx    ✓
│   │   ├── (auth)/
│   │   │   ├── login/page.tsx                     ○
│   │   │   ├── signup/page.tsx                    ○
│   │   │   └── auth/callback/route.ts             ○
│   │   ├── onboarding/page.tsx                    ○  calls create_organization()
│   │   ├── (app)/                                    signed-in shell: sidebar + org switcher
│   │   │   ├── layout.tsx                         ○
│   │   │   ├── dashboard/page.tsx                 ○  receivables, overdue, month's expenses
│   │   │   ├── quotations/{page, new/page, [id]/page, [id]/edit/page}.tsx    ○
│   │   │   ├── invoices/{page, [id]/page}.tsx                               ○
│   │   │   ├── clients/{page, [id]/page}.tsx                                ○
│   │   │   ├── purchase-orders/{page, new/page, [id]/page}.tsx              ○
│   │   │   ├── vendors/{page, [id]/page}.tsx                                ○
│   │   │   ├── expenses/{page, new/page, [id]/page}.tsx                     ○
│   │   │   └── settings/{page, members/page, numbering/page}.tsx            ○
│   │   └── api/
│   │       ├── invoices/[id]/pdf/route.ts         ✓  A4 PDF download
│   │       ├── quotations/[id]/pdf/route.ts       ○  same layout, title "QUOTATION"
│   │       └── purchase-orders/[id]/pdf/route.ts  ○
│   ├── features/                                  one folder per domain: actions, schemas, queries, components
│   │   ├── quotations/
│   │   │   ├── actions.ts                         ✓  convertToInvoice()
│   │   │   ├── schema.ts                          ✓  strict Zod, no tax keys
│   │   │   ├── queries.ts                         ○
│   │   │   └── components/{quotation-form, convert-button}.tsx   ○
│   │   ├── invoices/{queries.ts, components/}     ○
│   │   ├── payments/actions.ts                    ✓  recordPayment()
│   │   ├── purchase-orders/
│   │   │   ├── actions.ts                         ✓  setPurchaseOrderStatus()
│   │   │   ├── workflow.ts                        ✓  allowed transitions for UI buttons
│   │   │   └── components/                        ○
│   │   ├── vendors/{actions.ts, components/}      ○
│   │   └── expenses/
│   │       ├── receipts.ts                        ✓  direct-to-Storage upload, signed URLs, delete
│   │       └── {actions.ts, components/}          ○
│   ├── components/
│   │   ├── ui/                                    ○  button, input, dialog, table, badge…
│   │   ├── layout/{sidebar, org-switcher}.tsx     ○
│   │   └── documents/line-items-editor.tsx        ○  shared by quotations, invoices, POs
│   ├── lib/
│   │   ├── supabase/{server, client, session}.ts  ✓
│   │   ├── org.ts                                 ✓  active org + role helpers
│   │   ├── money.ts                               ✓  ₹ formatting, amount in words (lakh/crore)
│   │   ├── action-result.ts                       ✓
│   │   └── pdf/{document-pdf.tsx, helpers.ts}     ✓
│   └── types/database.ts                          ✓  placeholder → `npm run db:types`
├── .env.example · next.config.ts · tsconfig.json · postcss.config.mjs · package.json   ✓
```

---

## Setup

```bash
npm install
npx supabase init            # creates supabase/config.toml; keep the existing migrations
npm run db:start             # local Postgres + Auth + Storage (Docker)
npm run db:reset             # applies the 5 migrations
npm run db:test              # → ALL CHECKS PASSED
npm run db:types             # generates src/types/database.ts
cp .env.example .env.local   # paste the URL and anon key from `supabase status`
npm run dev
```

For a hosted project: `npx supabase link --project-ref <ref>`, then `npx supabase db push`.

## Notes for the next phase

- **Generate types before building the UI.** Then remove the `as unknown as InvoicePdfRow` cast in the PDF route.
- **Embedding invoices ↔ quotations** needs FK hints, because the two tables reference each other: `quotations!invoices_org_id_quotation_id_fkey(...)`.
- **Inviting members by email** needs a server route that uses the service-role key (`auth.admin.inviteUserByEmail`) and then inserts into `org_members`. Never expose that key to the browser.
- **Receipt deletion** removes the database row first, then the file. If the file delete fails, you're left with an invisible orphan rather than a broken link.
- **Deleting an organization** is blocked while it has issued invoices. That protects the invoice series.
