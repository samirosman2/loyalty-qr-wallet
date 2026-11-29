import { Suspense } from "react";
import { connection } from "next/server";
import { redirect } from "next/navigation";
import MerchantScanner from "@/components/MerchantScanner";
import { getAuthenticatedUser } from "@/lib/supabase/auth-server";
import { getActiveMembership, getMemberships } from "@/lib/brand-access";
import { getBrandThemeById } from "@/lib/brand";

async function ProtectedScanner() {
  await connection();
  const user = await getAuthenticatedUser();
  if (!user) redirect("/merchant/login");
  const memberships = await getMemberships(user.id);
  const active = await getActiveMembership(user.id);
  if (memberships.length && !active) redirect("/merchant/login");
  if (active?.role === "cashier" || (active?.role === "manager" && !active.assigned_shop_id) ||
      (active?.role === "owner" && active.loyalty_brands.owner_user_id !== user.id)) redirect("/merchant/login");
  if (active?.role === "owner" && !active.loyalty_brands.onboarding_completed) redirect("/brand/setup");
  const brand = active ? await getBrandThemeById(active.brand_id) : null;
  if (active && !brand) throw new Error("Could not load the active brand for the scanner.");
  return <MerchantScanner key={`${user.id}:${active?.brand_id ?? ""}:${active?.role ?? ""}:${active?.assigned_shop_id ?? ""}`}
    canAccessDashboard={active?.role !== "manager"} brand={brand} />;
}

export default function MerchantScanPage() {
  return (
    <Suspense fallback={<main className="min-h-dvh bg-gray-50 dark:bg-gray-950" />}>
      <ProtectedScanner />
    </Suspense>
  );
}
