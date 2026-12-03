// Shared by server actions and UI. Mirrors po_before_write() in the database,
// which remains the source of truth.

export type PoStatus = "draft" | "pending_approval" | "approved" | "rejected" | "cancelled" | "closed";

export const PO_TRANSITIONS: Record<PoStatus, { to: PoStatus; label: string; needsApprover?: boolean }[]> = {
  draft: [
    { to: "pending_approval", label: "Submit for approval" },
    { to: "cancelled", label: "Cancel" },
  ],
  pending_approval: [
    { to: "approved", label: "Approve", needsApprover: true },
    { to: "rejected", label: "Reject", needsApprover: true },
    { to: "draft", label: "Recall to draft" },
  ],
  rejected: [
    { to: "draft", label: "Revise" },
    { to: "cancelled", label: "Cancel" },
  ],
  approved: [
    { to: "closed", label: "Mark received / close" },
    { to: "cancelled", label: "Cancel", needsApprover: true },
  ],
  cancelled: [],
  closed: [],
};

