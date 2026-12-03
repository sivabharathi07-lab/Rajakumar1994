import { z } from "zod";

/**
 * Quotation form schema. There is deliberately no tax / GST field anywhere in
 * this schema or in the database (see supabase/migrations/..._sales.sql).
 * `.strict()` rejects any unexpected key, so a stray "gst" field from a client
 * fails validation instead of being silently dropped.
 */
export const lineItemSchema = z
  .object({
    id: z.uuid().optional(),
    catalog_item_id: z.uuid().nullable().optional(),
    description: z.string().trim().min(1, "Description is required"),
    unit: z.string().trim().min(1).default("nos"),
    quantity: z.coerce.number().positive("Quantity must be more than 0"),
    unit_price: z.coerce.number().min(0, "Rate cannot be negative"),
    discount: z.coerce.number().min(0).default(0),
  })
  .strict()
  .refine((l) => l.discount <= l.quantity * l.unit_price, {
    message: "Discount cannot exceed the line amount",
    path: ["discount"],
  });

export const quotationSchema = z
  .object({
    client_id: z.uuid({ message: "Choose a client" }),
    issue_date: z.iso.date(),
    valid_until: z.iso.date().nullable().optional(),
    subject: z.string().trim().max(200).optional(),
    notes: z.string().trim().max(2000).optional(),
    terms: z.string().trim().max(4000).optional(),
    items: z.array(lineItemSchema).min(1, "Add at least one line item"),
  })
  .strict();

export type QuotationInput = z.infer<typeof quotationSchema>;
export type LineItemInput = z.infer<typeof lineItemSchema>;
