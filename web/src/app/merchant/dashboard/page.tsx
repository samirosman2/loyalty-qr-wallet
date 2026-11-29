import { Suspense } from "react";
import { connection } from "next/server";
import { redirect } from "next/navigation";
import MerchantDashboard from "@/components/MerchantDashboard";
import { getAuthenticatedUser } from "@/lib/supabase/auth-server";
import { merchantDestination } from "@/lib/brand-access";

async function ProtectedDashboard() {
  await connection();
  const user = await getAuthenticatedUser();
  if (!user) redirect("/merchant/login");
  const destination = await merchantDestination(user.id);
  if (destination !== "/merchant/dashboard") redirect(destination);
  return <MerchantDashboard />;
}

export default function MerchantDashboardPage() {
  return (
    <Suspense fallback={<main className="min-h-dvh bg-zinc-50" />}>
      <ProtectedDashboard />
    </Suspense>
  );
}
