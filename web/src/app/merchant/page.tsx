import { Suspense } from "react";
import { connection } from "next/server";
import { redirect } from "next/navigation";
import { merchantDestination } from "@/lib/brand-access";
import { getAuthenticatedUser } from "@/lib/supabase/auth-server";

async function MerchantEntry() {
  await connection();
  const user = await getAuthenticatedUser();
  if (!user) redirect("/merchant/login");
  return redirect(await merchantDestination(user.id));
}

export default function MerchantPage() {
  return <Suspense fallback={<main className="min-h-dvh bg-zinc-50" />}><MerchantEntry /></Suspense>;
}
