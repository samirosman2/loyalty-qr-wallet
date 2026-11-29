import { connection, NextResponse } from "next/server";
import { errorResponse, requireBrandOwner } from "@/lib/brand-admin";
import { createSupabaseAdminClient } from "@/lib/supabase/server";

export async function GET() {
  await connection();
  try {
    const access = await requireBrandOwner();
    if (access.error) return access.error;
    const { data, error } = await createSupabaseAdminClient().rpc("slice2h_overview", {
      p_brand_id: access.brandId, p_user_id: access.user.id,
    });
    if (error) throw error;
    if (!data) return NextResponse.json({ error: "Forbidden." }, { status: 403 });
    return NextResponse.json(data, { headers: { "Cache-Control": "private, no-store" } });
  } catch (error) {
    return errorResponse(error, "[GET /api/brand/overview]");
  }
}
