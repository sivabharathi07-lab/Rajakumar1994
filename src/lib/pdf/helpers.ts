import "server-only";
import type { SupabaseClient } from "@supabase/supabase-js";

/** 2026-12-04 -> 04-Dec-2026 */
export function pdfDate(iso: string) {
  const d = new Date(`${iso}T00:00:00`);
  return d
    .toLocaleDateString("en-GB", { day: "2-digit", month: "short", year: "numeric" })
    .replace(/ /g, "-");
}

/** INV/2026-27/0001 -> Invoice-INV-2026-27-0001.pdf, as an attachment download. */
export function pdfResponse(buffer: Buffer | Uint8Array, baseName: string) {
  const filename = `${baseName.replace(/[^A-Za-z0-9._-]+/g, "-")}.pdf`;
  return new Response(new Uint8Array(buffer), {
    headers: {
      "Content-Type": "application/pdf",
      "Content-Disposition": `attachment; filename="${filename}"`,
      "Cache-Control": "private, no-store",
    },
  });
}

/** Organization header block for PDFs, with the logo inlined as a data URI. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export async function loadOrgForPdf(supabase: SupabaseClient<any, any, any>, orgId: string) {
  const { data: org, error } = await supabase
    .from("organizations")
    .select("name, address, phone, email, logo_path, currency, bank_details, invoice_footer")
    .eq("id", orgId)
    .single();
  if (error || !org) throw error ?? new Error("Organization not found");

  let logoDataUri: string | null = null;
  if (org.logo_path) {
    const { data: blob } = await supabase.storage.from("org-assets").download(org.logo_path);
    if (blob && (blob.type === "image/png" || blob.type === "image/jpeg")) {
      // react-pdf renders PNG and JPEG only; other logo formats are skipped
      logoDataUri = `data:${blob.type};base64,${Buffer.from(await blob.arrayBuffer()).toString("base64")}`;
    }
  }

  return {
    name: org.name as string,
    address: org.address as string | null,
    phone: org.phone as string | null,
    email: org.email as string | null,
    bank_details: org.bank_details as Record<string, string> | null,
    footer: org.invoice_footer as string | null,
    currency: (org.currency as string) ?? "INR",
    logoDataUri,
  };
}
