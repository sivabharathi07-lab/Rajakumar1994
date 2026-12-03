import { renderToBuffer } from "@react-pdf/renderer";
import { createClient } from "@/lib/supabase/server";
import { DocumentPdf, type PdfLine } from "@/lib/pdf/document-pdf";
import { loadOrgForPdf, pdfDate, pdfResponse } from "@/lib/pdf/helpers";

export const runtime = "nodejs";

type InvoicePdfRow = {
  org_id: string;
  invoice_number: string | null;
  status: "draft" | "issued" | "cancelled";
  payment_status: "unpaid" | "partially_paid" | "paid";
  issue_date: string;
  due_date: string | null;
  subject: string | null;
  notes: string | null;
  terms: string | null;
  subtotal: string;
  discount_total: string;
  total: string;
  amount_paid: string;
  balance_due: string;
  client: { name: string; billing_address: string | null; phone: string | null; email: string | null };
  quotation: { quotation_number: string } | null;
  items: PdfLine[];
};

/** GET /api/invoices/:id/pdf  — downloads the invoice as an A4 PDF (RLS-protected). */
export async function GET(_req: Request, { params }: { params: Promise<{ id: string }> }) {
  const { id } = await params;
  const supabase = await createClient();

  // FK hints (!constraint_name) are required: invoices<->quotations are linked in both directions.

  const { data, error } = await supabase
    .from("invoices")
    .select(
      `id, org_id, invoice_number, status, issue_date, due_date, subject, notes, terms,
       subtotal, discount_total, total, amount_paid, balance_due, payment_status,
       client:clients!invoices_org_id_client_id_fkey (name, billing_address, phone, email),
       quotation:quotations!invoices_org_id_quotation_id_fkey (quotation_number),
       items:invoice_items (description, unit, quantity, unit_price, discount, amount, position)`,
    )
    .eq("id", id)
    .order("position", { referencedTable: "invoice_items" })
    .single();

  if (error || !data) return new Response("Invoice not found", { status: 404 });
  const inv = data as unknown as InvoicePdfRow; // drop the cast once src/types/database.ts is generated

  const org = await loadOrgForPdf(supabase, inv.org_id);
  const number = inv.invoice_number ?? "DRAFT";

  const buffer = await renderToBuffer(
    DocumentPdf({
      title: "INVOICE",
      number,
      watermark: inv.status === "draft" ? "DRAFT" : inv.status === "cancelled" ? "CANCELLED" : inv.payment_status === "paid" ? "PAID" : undefined,
      meta: [
        { label: "Invoice date", value: pdfDate(inv.issue_date) },
        ...(inv.due_date ? [{ label: "Due date", value: pdfDate(inv.due_date) }] : []),
        ...(inv.quotation?.quotation_number ? [{ label: "Quotation", value: inv.quotation.quotation_number }] : []),
      ],
      org,
      partyLabel: "Bill to",
      party: {
        name: inv.client.name,
        address: inv.client.billing_address,
        phone: inv.client.phone,
        email: inv.client.email,
      },
      subject: inv.subject,
      lines: inv.items,
      subtotal: inv.subtotal,
      discountTotal: inv.discount_total,
      total: inv.total,
      extraTotals:
        Number(inv.amount_paid) > 0
          ? [
              { label: "Amount paid", value: inv.amount_paid },
              { label: "Balance due", value: inv.balance_due, bold: true },
            ]
          : undefined,
      notes: inv.notes,
      terms: inv.terms,
      currency: org.currency,
    }),
  );

  return pdfResponse(buffer, `Invoice-${number}`);
}
