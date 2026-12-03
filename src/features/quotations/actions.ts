"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { fail, ok, type ActionResult } from "@/lib/action-result";

/**
 * One-click "Convert to Invoice".
 * All the work happens in the convert_quotation_to_invoice() Postgres function,
 * in a single transaction: copy header + lines, mark the quotation converted,
 * issue the invoice so it gets its sequential number. Double-clicks are safe:
 * the quotation row is locked and a second call fails with "already converted".
 */
export async function convertToInvoice(
  quotationId: string,
  opts: { issue?: boolean } = {},
): Promise<ActionResult<{ invoiceId: string }>> {
  const supabase = await createClient();
  const { data, error } = await supabase.rpc("convert_quotation_to_invoice", {
    p_quotation_id: quotationId,
    p_issue: opts.issue ?? true,
  });
  if (error) return fail(error);

  revalidatePath("/quotations");
  revalidatePath(`/quotations/${quotationId}`);
  revalidatePath("/invoices");
  return ok({ invoiceId: data as string });
}
