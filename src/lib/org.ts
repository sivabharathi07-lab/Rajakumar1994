import "server-only";
import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

export const ACTIVE_ORG_COOKIE = "active_org";

export type OrgRole = "owner" | "admin" | "member" | "viewer";
export type ActiveOrg = { orgId: string; role: OrgRole; userId: string };

/**
 * Resolves the organization the user is working in. Uses the `active_org`
 * cookie when the user is still a member of it, otherwise their first org.
 * Users with no organization are sent to onboarding.
 */
export async function getActiveOrg(): Promise<ActiveOrg> {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect("/login");

  const { data: memberships, error } = await supabase
    .from("org_members")
    .select("org_id, role")
    .eq("user_id", user.id)
    .order("created_at");
  if (error) throw error;
  if (!memberships?.length) redirect("/onboarding");

  const preferred = (await cookies()).get(ACTIVE_ORG_COOKIE)?.value;
  const m = memberships.find((x: { org_id: string }) => x.org_id === preferred) ?? memberships[0];
  return { orgId: m.org_id, role: m.role as OrgRole, userId: user.id };
}

export function canWrite(role: OrgRole) {
  return role !== "viewer";
}

export function canApprove(role: OrgRole) {
  return role === "owner" || role === "admin";
}
