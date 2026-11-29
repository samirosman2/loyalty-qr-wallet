import { Suspense } from "react";
import { connection } from "next/server";
import { redirect } from "next/navigation";
import CustomerHome from "@/components/CustomerHome";
import { merchantDestination } from "@/lib/brand-access";
import { getAuthenticatedUser } from "@/lib/supabase/auth-server";

async function HomeContent() {
  await connection();
  const user = await getAuthenticatedUser();
  if (user) redirect(await merchantDestination(user.id));
  return <CustomerHome />;
}

export default function Home() {
  return <Suspense fallback={<main className="min-h-dvh bg-zinc-50" />}><HomeContent /></Suspense>;
}
