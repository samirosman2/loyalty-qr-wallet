"use client";

import { useState, type FormEvent } from "react";
import { useRouter } from "next/navigation";
import BrandLogo from "@/components/BrandLogo";
import { contrastingText } from "@/lib/brand-style";
import SignOutButton from "@/components/SignOutButton";
import ThemeToggle from "@/components/brand/tailadmin/ThemeToggle";

type Details = {
  legal_name: string | null; address: string | null; phone: string | null; contact_email: string | null;
  logo_url: string | null; primary_color: string | null; secondary_color: string | null;
};
const input = "mt-2 w-full rounded-xl border border-gray-200 bg-white px-4 py-3 text-sm text-gray-900 outline-none focus:ring-2 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100";

export default function BrandSetup({ name, initial }: { name: string; initial: Details }) {
  const router = useRouter();
  const [values, setValues] = useState({
    legal_name: initial.legal_name ?? "", address: initial.address ?? "", phone: initial.phone ?? "",
    contact_email: initial.contact_email ?? "", logo_url: initial.logo_url ?? "",
    primary_color: /^#[0-9a-f]{6}$/i.test(initial.primary_color ?? "") ? initial.primary_color! : "#111827",
    secondary_color: /^#[0-9a-f]{6}$/i.test(initial.secondary_color ?? "") ? initial.secondary_color! : "#2563eb",
  });
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);

  async function submit(event: FormEvent) {
    event.preventDefault();
    setError("");
    setBusy(true);
    try {
      const response = await fetch("/api/merchant/brand-setup", {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(values),
      });
      const result = await response.json();
      if (!response.ok) throw new Error(result.error ?? "Could not save your brand.");
      router.replace("/brand/dashboard");
      router.refresh();
    } catch (error) {
      setError(error instanceof Error ? error.message : "Could not save your brand.");
      setBusy(false);
    }
  }
  const fields = [
    { key: "legal_name", label: "Legal name", type: "text" },
    { key: "address", label: "Business address", type: "text" },
    { key: "phone", label: "Phone", type: "tel" },
    { key: "contact_email", label: "Contact email", type: "email" },
    { key: "logo_url", label: "Logo URL (optional, HTTPS)", type: "url" },
  ] as const;
  return (
    <main className="brand-shell min-h-dvh bg-gray-50 dark:bg-gray-950 text-gray-900 dark:text-white" style={{ "--brand-primary": values.primary_color, "--brand-secondary": values.secondary_color, "--brand-primary-contrast": contrastingText(values.primary_color) } as React.CSSProperties}>
      <header className="border-b border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900"><div className="mx-auto flex h-20 max-w-7xl items-center justify-between gap-4 px-4 sm:px-8"><div className="flex min-w-0 items-center gap-3"><span className="brand-primary flex h-10 w-10 items-center justify-center rounded-xl text-sm font-bold">{name.slice(0, 1).toUpperCase()}</span><div className="min-w-0"><p className="truncate text-sm font-semibold">{name}</p><p className="text-xs text-gray-500 dark:text-gray-400">Brand setup</p></div></div><div className="flex items-center gap-3"><ThemeToggle /><SignOutButton className="rounded-xl border border-gray-200 dark:border-gray-800 px-3 py-2 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 disabled:opacity-50" /></div></div></header>
      <div className="mx-auto max-w-7xl px-4 py-8 sm:px-8 sm:py-12">
        <p className="text-xs font-semibold tracking-wider" style={{ color: "var(--brand-secondary-text)" }}>BRAND WORKSPACE</p>
        <h1 className="mt-2 text-3xl font-semibold tracking-tight">Set up {name}</h1>
        <p className="mt-2 text-sm text-gray-500 dark:text-gray-400">Add your business details and choose how your loyalty experience looks.</p>
        <form onSubmit={submit} className="mt-8 grid items-start gap-6 lg:grid-cols-[minmax(0,1.35fr)_minmax(300px,0.65fr)]">
          <div className="space-y-6"><section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs"><div className="border-b border-gray-100 dark:border-gray-800 pb-5"><h2 className="font-semibold">Business details</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">The legal and contact information for your brand.</p></div><div className="mt-5 grid gap-5 sm:grid-cols-2">
            {fields.filter((field) => field.key !== "logo_url").map(({ key, label, type }) => <label key={key} className="block text-sm font-medium text-gray-700 dark:text-gray-200">{label}<input className={input} type={type} required maxLength={500} value={values[key]} onChange={(e) => setValues({ ...values, [key]: e.target.value })} /></label>)}
          </div></section>
          <section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs"><div className="border-b border-gray-100 dark:border-gray-800 pb-5"><h2 className="font-semibold">Brand identity</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Personalize your customer-facing experience.</p></div>
            <label className="mt-5 block text-sm font-medium text-gray-700 dark:text-gray-200">Logo URL (optional, HTTPS)<input className={input} type="url" maxLength={2048} value={values.logo_url} onChange={(e) => setValues({ ...values, logo_url: e.target.value })} /></label>
            <div className="mt-5 flex flex-wrap gap-8">{(["primary_color", "secondary_color"] as const).map((key) => <label key={key} className="text-sm font-medium text-gray-700 dark:text-gray-200">{key === "primary_color" ? "Primary color" : "Secondary color"}<span className="mt-2 flex items-center gap-3"><input type="color" className="h-11 w-14 rounded-lg" value={values[key]} onChange={(e) => setValues({ ...values, [key]: e.target.value })} /><span className="font-mono text-xs text-gray-500 dark:text-gray-400">{values[key]}</span></span></label>)}</div>
          </section>
          {error && <p role="alert" className="rounded-xl bg-red-50 dark:bg-red-950/40 p-4 text-sm text-red-700 dark:text-red-300">{error}</p>}
          <button disabled={busy} className="brand-primary w-full rounded-xl px-5 py-3 text-sm font-semibold disabled:opacity-50 sm:w-auto">{busy ? "Saving…" : "Complete setup"}</button></div>
          <section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs lg:sticky lg:top-8"><h2 className="font-semibold">Live preview</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">A glimpse of your loyalty card.</p><div className="mt-5 rounded-2xl p-6" style={{ backgroundColor: values.primary_color, color: contrastingText(values.primary_color) }}>
            <BrandLogo brand={{ name, logo_url: values.logo_url.startsWith("https://") ? values.logo_url : null, primary_color: values.primary_color, secondary_color: values.secondary_color }} /><p className="text-xs font-medium uppercase tracking-wide opacity-75">Loyalty card</p><p className="mt-1 text-2xl font-semibold">{name}</p><p className="mt-8 text-sm opacity-75">Your points</p><p className="text-3xl font-semibold tabular-nums">0</p><span className="mt-6 inline-block rounded-lg px-4 py-2 text-sm font-semibold" style={{ backgroundColor: values.secondary_color, color: contrastingText(values.secondary_color) }}>Your loyalty card</span>
          </div></section>
        </form>
      </div>
    </main>
  );
}
