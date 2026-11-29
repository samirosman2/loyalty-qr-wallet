import { Suspense } from "react";
import { connection } from "next/server";
import { redirect } from "next/navigation";
import { getAuthenticatedUser } from "@/lib/supabase/auth-server";
import { merchantDestination } from "@/lib/brand-access";

async function SelectContent() {
  await connection();
  const user = await getAuthenticatedUser();
  if (!user) redirect("/merchant/login");
  return redirect(await merchantDestination(user.id));
}

export default function SelectBrandPage() {
  return <Suspense fallback={<main className="min-h-dvh bg-zinc-50" />}><SelectContent /></Suspense>;
}
