/** Uniform return shape for Server Actions so forms can show DB errors inline. */
export type ActionResult<T = undefined> = { ok: true; data: T } | { ok: false; error: string };

export const ok = <T,>(data: T): ActionResult<T> => ({ ok: true, data });
export const fail = (error: unknown): ActionResult<never> => ({
  ok: false,
  // Trigger messages (e.g. "Payments would exceed the invoice total") are written to be user-facing.
  error: error instanceof Error ? error.message : typeof error === "object" && error && "message" in error
    ? String((error as { message: unknown }).message)
    : "Something went wrong",
});
