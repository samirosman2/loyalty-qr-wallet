import { NextResponse } from "next/server";
import { createSupabaseAuthClient } from "@/lib/supabase/auth-server";
import { createSupabaseAdminClient } from "@/lib/supabase/server";
import { getActiveMembership, destination, getMemberships, MultipleActiveBrandsError } from "@/lib/brand-access";

export async function POST(request: Request) {
  if (!request.headers.get("content-type")?.toLowerCase().startsWith("application/json")) {
    return NextResponse.json({ error: "JSON body required." }, { status: 415 });
  }
  let input: unknown;
  try { input = await request.json(); } catch { return NextResponse.json({ error: "Invalid JSON." }, { status: 400 }); }
  if (!input || typeof input !== "object" || !("email" in input) || !("password" in input) ||
      typeof input.email !== "string" || typeof input.password !== "string") {
    return NextResponse.json({ error: "Email and password are required." }, { status: 400 });
  }
  const auth = await createSupabaseAuthClient();
  const { data, error } = await auth.auth.signInWithPassword({ email: input.email.trim(), password: input.password });
  if (error || !data.user) return NextResponse.json({ error: error?.message ?? "Sign in failed." }, { status: 401 });

  try {
    const active = await getActiveMembership(data.user.id);
    const memberships = await getMemberships(data.user.id);
    const auditRows = (memberships.length ? memberships : [null]).map((member) => ({
      brand_id: member?.brand_id ?? null,
      shop_id: member?.assigned_shop_id ?? null,
      actor_user_id: data.user.id,
      actor_email: data.user.email ?? null,
      event_type: "user_login",
    }));
    const { error: auditError } = await createSupabaseAdminClient().from("audit_logs").insert(auditRows);
    if (auditError) throw auditError;
    if ((!active && memberships.length) || (active && (destination(active) === "/merchant/login" ||
      (active.role === "owner" && active.loyalty_brands.owner_user_id !== data.user.id)))) {
      await auth.auth.signOut();
      return NextResponse.json({ error: "Your account does not have merchant access." }, { status: 403 });
    }
    return NextResponse.json({ redirect: active ? destination(active) : "/merchant/dashboard" });
  } catch (error) {
    console.error("[POST /api/merchant/login]", error);
    await auth.auth.signOut();
    if (error instanceof MultipleActiveBrandsError) return NextResponse.json({ error: error.message }, { status: 409 });
    return NextResponse.json({ error: "Could not complete sign in. Please try again." }, { status: 500 });
  }
}
