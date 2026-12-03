import { Document, Image, Page, StyleSheet, Text, View } from "@react-pdf/renderer";
import { amountInWords, formatAmount } from "@/lib/money";

/**
 * One A4 layout shared by quotations, invoices and purchase orders.
 * No tax rows by design — the document total is the sum of line amounts.
 */
export type PdfLine = {
  description: string;
  unit: string;
  quantity: number | string;
  unit_price: number | string;
  discount: number | string;
  amount: number | string;
};

export type PdfDocumentProps = {
  title: "INVOICE" | "QUOTATION" | "PURCHASE ORDER";
  number: string;
  meta: { label: string; value: string }[]; // Date, Due date, Valid until...
  watermark?: string; // DRAFT / CANCELLED
  org: {
    name: string;
    address?: string | null;
    phone?: string | null;
    email?: string | null;
    logoDataUri?: string | null;
    bank_details?: Record<string, string> | null;
    footer?: string | null;
  };
  partyLabel: string; // "Bill to" / "Quotation for" / "Vendor"
  party: { name: string; address?: string | null; phone?: string | null; email?: string | null };
  subject?: string | null;
  lines: PdfLine[];
  subtotal: number | string;
  discountTotal: number | string;
  total: number | string;
  extraTotals?: { label: string; value: number | string; bold?: boolean }[]; // Paid / Balance due
  notes?: string | null;
  terms?: string | null;
  currency: string;
};

const s = StyleSheet.create({
  page: { padding: 36, fontSize: 9, fontFamily: "Helvetica", color: "#1f2937" },
  row: { flexDirection: "row" },
  header: { flexDirection: "row", justifyContent: "space-between", marginBottom: 18 },
  logo: { width: 64, height: 64, objectFit: "contain", marginBottom: 6 },
  orgName: { fontSize: 14, fontFamily: "Helvetica-Bold" },
  muted: { color: "#6b7280" },
  title: { fontSize: 18, fontFamily: "Helvetica-Bold", textAlign: "right", letterSpacing: 1 },
  number: { fontSize: 10, textAlign: "right", marginTop: 2 },
  metaRow: { flexDirection: "row", justifyContent: "flex-end", marginTop: 2 },
  metaLabel: { color: "#6b7280", width: 70, textAlign: "right", marginRight: 6 },
  box: { borderWidth: 1, borderColor: "#e5e7eb", borderRadius: 4, padding: 8, marginBottom: 12 },
  label: { fontSize: 8, color: "#6b7280", textTransform: "uppercase", marginBottom: 3 },
  bold: { fontFamily: "Helvetica-Bold" },
  th: { backgroundColor: "#f3f4f6", fontFamily: "Helvetica-Bold", paddingVertical: 5, paddingHorizontal: 4 },
  td: { paddingVertical: 5, paddingHorizontal: 4, borderBottomWidth: 0.5, borderBottomColor: "#e5e7eb" },
  cNo: { width: "5%" },
  cDesc: { width: "39%" },
  cQty: { width: "12%", textAlign: "right" },
  cUnit: { width: "8%" },
  cRate: { width: "12%", textAlign: "right" },
  cDisc: { width: "10%", textAlign: "right" },
  cAmt: { width: "14%", textAlign: "right" },
  totals: { marginLeft: "auto", width: "45%", marginTop: 8 },
  totalRow: { flexDirection: "row", justifyContent: "space-between", paddingVertical: 3 },
  grand: { borderTopWidth: 1, borderTopColor: "#111827", marginTop: 2, paddingTop: 5, fontSize: 11 },
  words: { marginTop: 10, fontFamily: "Helvetica-Oblique" },
  section: { marginTop: 14 },
  watermark: {
    position: "absolute", top: 330, left: 90, fontSize: 90, color: "#ef4444", opacity: 0.12,
    transform: "rotate(-30deg)", fontFamily: "Helvetica-Bold",
  },
  footer: { position: "absolute", bottom: 24, left: 36, right: 36, textAlign: "center", fontSize: 8, color: "#9ca3af" },
});

export function DocumentPdf(p: PdfDocumentProps) {
  const bank = p.org.bank_details ?? {};
  const bankLines = [
    bank.account_name && `A/c name: ${bank.account_name}`,
    bank.account_no && `A/c no: ${bank.account_no}`,
    bank.ifsc && `IFSC: ${bank.ifsc}`,
    bank.bank && `Bank: ${bank.bank}`,
    bank.upi_id && `UPI: ${bank.upi_id}`,
  ].filter(Boolean) as string[];

  return (
    <Document title={`${p.title} ${p.number}`} author={p.org.name}>
      <Page size="A4" style={s.page}>
        {p.watermark ? <Text style={s.watermark} fixed>{p.watermark}</Text> : null}

        <View style={s.header}>
          <View style={{ maxWidth: "55%" }}>
            {/* eslint-disable-next-line jsx-a11y/alt-text -- react-pdf Image has no alt */}
            {p.org.logoDataUri ? <Image src={p.org.logoDataUri} style={s.logo} /> : null}
            <Text style={s.orgName}>{p.org.name}</Text>
            {p.org.address ? <Text style={s.muted}>{p.org.address}</Text> : null}
            <Text style={s.muted}>{[p.org.phone, p.org.email].filter(Boolean).join("  |  ")}</Text>
          </View>
          <View>
            <Text style={s.title}>{p.title}</Text>
            <Text style={s.number}>{p.number}</Text>
            {p.meta.map((m) => (
              <View key={m.label} style={s.metaRow}>
                <Text style={s.metaLabel}>{m.label}</Text>
                <Text>{m.value}</Text>
              </View>
            ))}
          </View>
        </View>

        <View style={s.box}>
          <Text style={s.label}>{p.partyLabel}</Text>
          <Text style={s.bold}>{p.party.name}</Text>
          {p.party.address ? <Text>{p.party.address}</Text> : null}
          <Text style={s.muted}>{[p.party.phone, p.party.email].filter(Boolean).join("  |  ")}</Text>
        </View>

        {p.subject ? (
          <Text style={{ marginBottom: 8 }}>
            <Text style={s.bold}>Subject: </Text>
            {p.subject}
          </Text>
        ) : null}

        <View style={s.row} fixed>
          <Text style={[s.th, s.cNo]}>#</Text>
          <Text style={[s.th, s.cDesc]}>Description</Text>
          <Text style={[s.th, s.cQty]}>Qty</Text>
          <Text style={[s.th, s.cUnit]}>Unit</Text>
          <Text style={[s.th, s.cRate]}>Rate</Text>
          <Text style={[s.th, s.cDisc]}>Discount</Text>
          <Text style={[s.th, s.cAmt]}>Amount</Text>
        </View>
        {p.lines.map((l, i) => (
          <View key={i} style={s.row} wrap={false}>
            <Text style={[s.td, s.cNo]}>{i + 1}</Text>
            <Text style={[s.td, s.cDesc]}>{l.description}</Text>
            <Text style={[s.td, s.cQty]}>{Number(l.quantity).toLocaleString("en-IN")}</Text>
            <Text style={[s.td, s.cUnit]}>{l.unit}</Text>
            <Text style={[s.td, s.cRate]}>{formatAmount(l.unit_price)}</Text>
            <Text style={[s.td, s.cDisc]}>{Number(l.discount) ? formatAmount(l.discount) : "-"}</Text>
            <Text style={[s.td, s.cAmt]}>{formatAmount(l.amount)}</Text>
          </View>
        ))}

        <View style={s.totals} wrap={false}>
          <View style={s.totalRow}>
            <Text>Subtotal</Text>
            <Text>{formatAmount(p.subtotal)}</Text>
          </View>
          {Number(p.discountTotal) ? (
            <View style={s.totalRow}>
              <Text>Discount</Text>
              <Text>- {formatAmount(p.discountTotal)}</Text>
            </View>
          ) : null}
          <View style={[s.totalRow, s.grand]}>
            <Text style={s.bold}>Total ({p.currency})</Text>
            <Text style={s.bold}>{formatAmount(p.total)}</Text>
          </View>
          {p.extraTotals?.map((t) => (
            <View key={t.label} style={s.totalRow}>
              <Text style={t.bold ? s.bold : undefined}>{t.label}</Text>
              <Text style={t.bold ? s.bold : undefined}>{formatAmount(t.value)}</Text>
            </View>
          ))}
        </View>

        {p.currency === "INR" ? <Text style={s.words}>{amountInWords(p.total)}</Text> : null}

        {bankLines.length && p.title === "INVOICE" ? (
          <View style={s.section} wrap={false}>
            <Text style={s.label}>Payment details</Text>
            {bankLines.map((b) => <Text key={b}>{b}</Text>)}
          </View>
        ) : null}
        {p.notes ? (
          <View style={s.section} wrap={false}>
            <Text style={s.label}>Notes</Text>
            <Text>{p.notes}</Text>
          </View>
        ) : null}
        {p.terms ? (
          <View style={s.section}>
            <Text style={s.label}>Terms & conditions</Text>
            <Text>{p.terms}</Text>
          </View>
        ) : null}

        <Text
          style={s.footer}
          fixed
          render={({ pageNumber, totalPages }) =>
            `${p.org.footer ? p.org.footer + "  |  " : ""}${p.number}  ·  Page ${pageNumber} of ${totalPages}`
          }
        />
      </Page>
    </Document>
  );
}
