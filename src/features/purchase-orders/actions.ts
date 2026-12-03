"use server";

import { revalidatePath } from "next/cache";
import { createClient } from "@/lib/supabase/server";
import { fail, ok, type ActionResult } from "@/lib/action-result";
import type { PoStatus } from "./workflow";

/** Moves a PO through its approval workflow. Rules and role checks are enforced in Postgres. */
export async function setPurchaseOrderStatus(
  poId: string,
  to: PoStatus,
  rejectionReason?: string,
): Promise<ActionResult<{ status: PoStatus }>> {
  const supabase = await createClient();
  const { error } = await supabase
    .from("purchase_orders")
    .update({ status: to, ...(to === "rejected" ? { rejection_reason: rejectionReason ?? "" } : {}) })
    .eq("id", poId);
  if (error) return fail(error);

  revalidatePath("/purchase-orders");
  revalidatePath(`/purchase-orders/${poId}`);
  return ok({ status: to });
}
