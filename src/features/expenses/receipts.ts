"use client";

import { createClient } from "@/lib/supabase/client";

export const RECEIPT_BUCKET = "receipts";
export const RECEIPT_MAX_BYTES = 10 * 1024 * 1024;
export const RECEIPT_TYPES = ["image/jpeg", "image/png", "image/webp", "image/heic", "image/heif"];

/**
 * Uploads a receipt image straight from the browser to Supabase Storage, then
 * records it in expense_receipts. Path: {orgId}/expenses/{expenseId}/{uuid}.{ext}
 * Storage RLS checks the org segment; the table trigger checks the full path.
 */
export async function uploadReceipt(orgId: string, expenseId: string, file: File) {
  if (!RECEIPT_TYPES.includes(file.type)) throw new Error("Receipts must be JPG, PNG, WEBP or HEIC images");
  if (file.size > RECEIPT_MAX_BYTES) throw new Error("Receipt images must be 10 MB or smaller");

  const supabase = createClient();
  const ext = file.name.split(".").pop()?.toLowerCase() || "jpg";
  const path = `${orgId}/expenses/${expenseId}/${crypto.randomUUID()}.${ext}`;

  const { error: uploadError } = await supabase.storage
    .from(RECEIPT_BUCKET)
    .upload(path, file, { contentType: file.type, upsert: false });
  if (uploadError) throw uploadError;

  const { data, error } = await supabase
    .from("expense_receipts")
    .insert({ expense_id: expenseId, storage_path: path, file_name: file.name, mime_type: file.type, size_bytes: file.size })
    .select("id, storage_path")
    .single();

  if (error) {
    await supabase.storage.from(RECEIPT_BUCKET).remove([path]); // don't leave an orphaned file
    throw error;
  }
  return data;
}

/** Short-lived signed URL for viewing a private receipt. */
export async function receiptUrl(path: string, expiresInSeconds = 300) {
  const { data, error } = await createClient().storage.from(RECEIPT_BUCKET).createSignedUrl(path, expiresInSeconds);
  if (error) throw error;
  return data.signedUrl;
}

/**
 * Deletes the row first, then the file: if the second step fails, the result
 * is an invisible orphan file rather than a receipt link that 404s.
 */
export async function deleteReceipt(receiptId: string, path: string) {
  const supabase = createClient();
  const { error } = await supabase.from("expense_receipts").delete().eq("id", receiptId);
  if (error) throw error;
  await supabase.storage.from(RECEIPT_BUCKET).remove([path]);
}
