"use server";

import { revalidatePath } from "next/cache";
import { z } from "zod";
import { createClient } from "@/lib/supabase/server";
import { fail, ok, type ActionResult } from "@/lib/action-result";

const paymentSchema = z.object({
  invoice_id: z.uuid(),
  amount: z.coerce.number().positive(),
  paid_on: z.iso.date(),
  method: z.enum(["cash", "bank_transfer", "upi", "cheque", "card", "other"]),
  reference: z.string().trim().max(100).optional(),
  notes: z.string().trim().max(500).optional(),
});

/**
 * Records a payment. The database recomputes invoices.amount_paid and
 * payment_status (unpaid / partially_paid / paid) and rejects overpayment.
 */
export async function recordPayment(input: z.input<typeof paymentSchema>): Promise<ActionResult<{ id: string }>> {
  const parsed = paymentSchema.safeParse(input);
  if (!parsed.success) return fail(parsed.error.issues[0]?.message ?? "Invalid payment");

  const supabase = await createClient();
  // org_id is filled in by the payments trigger from the invoice.
  const { data, error } = await supabase
    .from("payments")
    .insert(parsed.data)
    .select("id")
    .single();
  if (error) return fail(error);

  revalidatePath(`/invoices/${parsed.data.invoice_id}`);
  revalidatePath("/invoices");
  return ok({ id: data.id });
}
