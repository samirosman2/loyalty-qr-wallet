"use client";

import { useCallback, useEffect, useState, type CSSProperties, type FormEvent } from "react";
import RewardsQr from "@/components/brand/tailadmin/RewardsQr";
import VoucherRules from "@/components/VoucherRules";
import { CustomerAnalytics, AccountingLedger } from "@/components/BrandReports";
import AppSidebar, { type Section } from "@/components/brand/tailadmin/AppSidebar";
import AppHeader from "@/components/brand/tailadmin/AppHeader";
import Drawer from "@/components/brand/tailadmin/Drawer";
import Icon from "@/components/brand/tailadmin/Icons";
import { contrastingText } from "@/lib/brand-style";
import OverviewCharts from "@/components/brand/tailadmin/OverviewCharts";

type Branch = { id: string; name: string; slug: string; branch_code: string | null; address: string | null; is_active: boolean; manager_count: number };
type Manager = { id: string; user_id: string; email: string; assigned_shop_id: string; is_active: boolean };
type Dashboard = {
  brand: { name: string; plan_tier: string; max_branches: number; legal_name: string; address: string; phone: string; contact_email: string; primary_color: string; secondary_color: string; logo_url: string | null };
  active_branches: number; customers: number; spend_eur: number; points_issued: number; points_redeemed: number; active_vouchers: number;
  shops: Branch[]; managers: Manager[];
};
type Audit = { id: string; shop_id: string | null; actor_email: string | null; event_type: string; created_at: string; metadata: Record<string, unknown> };
const input = "mt-1 w-full rounded-xl border border-gray-200 bg-white px-4 py-3 text-sm text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100";
const primary = "brand-primary inline-flex items-center justify-center gap-2 rounded-xl px-4 py-3 text-sm font-semibold transition hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-50";
const secondary = "inline-flex items-center justify-center rounded-xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 px-4 py-2.5 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 disabled:opacity-50";
const panel = "rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 shadow-xs";
const th = "whitespace-nowrap px-6 py-4 text-left text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400";
const td = "px-6 py-4 text-sm text-gray-600 dark:text-gray-300";
const blankBranch = { name: "", slug: "", branchCode: "", address: "", isActive: true, id: "" };

function Status({ active }: { active: boolean }) {
  return <span className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-medium ${active ? "bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-300" : "bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300"}`}><span className={`h-1.5 w-1.5 rounded-full ${active ? "bg-emerald-500" : "bg-gray-400"}`} />{active ? "Active" : "Inactive"}</span>;
}

export default function BrandDashboard({ ownerEmail }: { ownerEmail: string }) {
  const [data, setData] = useState<Dashboard | null>(null);
  const [error, setError] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const [section, setSection] = useState<Section>("overview");
  const [collapsed, setCollapsed] = useState(false);
  const [mobileOpen, setMobileOpen] = useState(false);
  const [branchOpen, setBranchOpen] = useState(false);
  const [managerOpen, setManagerOpen] = useState(false);
  const [resetManager, setResetManager] = useState<Manager | null>(null);
  const [resetPassword, setResetPassword] = useState("");
  const [branch, setBranch] = useState(blankBranch);
  const [manager, setManager] = useState({ email: "", password: "", shopId: "" });
  const [audit, setAudit] = useState<{ logs: Audit[]; count: number; page: number }>({ logs: [], count: 0, page: 0 });
  const [recent, setRecent] = useState<Audit[]>([]);
  const [filters, setFilters] = useState({ shopId: "", eventType: "", from: "", to: "" });
  const [appliedFilters, setAppliedFilters] = useState(filters);

  const load = useCallback(async () => {
    const response = await fetch("/api/brand/dashboard");
    const json = await response.json();
    if (!response.ok) throw new Error(json.error ?? "Could not load dashboard.");
    setData(json);
  }, []);
  const loadAudit = useCallback(async (page = 0) => {
    const params = new URLSearchParams({ ...appliedFilters, page: String(page) });
    const response = await fetch(`/api/brand/audit?${params}`);
    const json = await response.json();
    if (!response.ok) throw new Error(json.error ?? "Could not load audit log.");
    setAudit(json);
  }, [appliedFilters]);
  const loadRecent = useCallback(async () => {
    const response = await fetch("/api/brand/audit?page=0");
    const json = await response.json();
    if (!response.ok) throw new Error(json.error ?? "Could not load recent activity.");
    setRecent(json.logs.slice(0, 5));
  }, []);
  useEffect(() => {
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void Promise.all([load(), loadRecent()]).catch((e) => setError(e instanceof Error ? e.message : "Could not load dashboard."));
  }, [load, loadRecent]);
  useEffect(() => {
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void loadAudit().catch((e) => setError(e instanceof Error ? e.message : "Could not load audit log."));
  }, [loadAudit]);

  async function send(url: string, method: string, body: FormData | object, success: string) {
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await fetch(url, {
        method, ...(body instanceof FormData ? { body } : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
      });
      const json = await response.json();
      if (!response.ok) throw new Error(json.error ?? "Request failed.");
      await Promise.all([load(), loadAudit(), loadRecent()]);
      setMessage(success);
      return true;
    } catch (e) {
      setError(e instanceof Error ? e.message : "Request failed.");
      return false;
    } finally { setBusy(false); }
  }
  async function saveBranch(event: FormEvent) {
    event.preventDefault();
    if (await send("/api/brand/branches", "POST", { ...branch, id: branch.id || null }, "Branch saved.")) { setBranch(blankBranch); setBranchOpen(false); }
  }
  async function saveManager(event: FormEvent) {
    event.preventDefault();
    if (await send("/api/brand/managers", "POST", manager, "Manager created.")) { setManager({ email: "", password: "", shopId: "" }); setManagerOpen(false); }
  }
  function newBranch() { setError(""); setSection("branches"); setBranch(blankBranch); setBranchOpen(true); }
  function newManager() { setError(""); setSection("managers"); setResetManager(null); setResetPassword(""); setManagerOpen(true); }

  if (!data) return <main className="min-h-dvh bg-gray-50 dark:bg-gray-950 p-8 text-gray-900 dark:text-white">{error ? <p role="alert" className="text-red-700 dark:text-red-300">{error}</p> : "Loading dashboard…"}</main>;
  const { brand, shops, managers } = data;
  const color = /^#[0-9a-f]{6}$/i.test(brand.primary_color ?? "") ? brand.primary_color : "#111827";
  const secondaryColor = /^#[0-9a-f]{6}$/i.test(brand.secondary_color ?? "") ? brand.secondary_color : "#2563eb";
  const theme = { "--brand-primary": color, "--brand-secondary": secondaryColor, "--brand-primary-contrast": contrastingText(color) } as CSSProperties;
  const revenue = new Intl.NumberFormat("de-DE", { style: "currency", currency: "EUR" }).format(data.spend_eur);
  const metrics = [
    { title: "Active branches", value: `${data.active_branches} / ${brand.max_branches}`, detail: "Branches in your plan", icon: "branches", period: "Current" },
    { title: "Total customers", value: data.customers.toLocaleString(), detail: "Across your brand", icon: "customers", period: "Current" },
    { title: "Total revenue", value: revenue, detail: "Recorded EUR purchases", icon: "accounting", period: "All time" },
    { title: "Points & vouchers", value: data.points_issued.toLocaleString(), detail: `${data.points_redeemed.toLocaleString()} redeemed · ${data.active_vouchers.toLocaleString()} active vouchers`, icon: "vouchers", period: "All time + current" },
  ];
  return <div className="brand-shell min-h-dvh" style={theme}>
    <AppSidebar brand={brand} active={section} onSelect={setSection} collapsed={collapsed} mobileOpen={mobileOpen} closeMobile={() => setMobileOpen(false)} />
    <div className={`min-h-dvh transition-[margin] duration-200 ${collapsed ? "lg:ml-[84px]" : "lg:ml-[280px]"}`}>
      <AppHeader active={section} plan={brand.plan_tier} email={ownerEmail} collapsed={collapsed} onToggle={() => setCollapsed(!collapsed)} onMobile={() => setMobileOpen(true)} onNewBranch={newBranch} onNewManager={newManager} />
      <main className="mx-auto max-w-[1600px] space-y-6 p-4 sm:p-6 xl:p-8">
        {error && <p role="alert" className="rounded-xl border border-red-100 dark:border-red-900 bg-red-50 dark:bg-red-950/40 p-4 text-sm text-red-700 dark:text-red-300">{error}</p>}
        {message && <p role="status" className="rounded-xl border border-emerald-100 dark:border-emerald-900 bg-emerald-50 dark:bg-emerald-950/40 p-4 text-sm text-emerald-700 dark:text-emerald-300">{message}</p>}
        <div hidden={section !== "overview"} className="space-y-6">
          <div><p className="text-sm font-medium" style={{ color: "var(--brand-secondary-text)" }}>YOUR WORKSPACE</p><h1 className="mt-1 text-2xl font-semibold tracking-tight text-gray-900 dark:text-white">Welcome back to {brand.name}</h1><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">A clear view of your loyalty program, all in one place.</p></div>
          <section aria-label="Brand performance" className="grid grid-cols-1 gap-5 sm:grid-cols-2 xl:grid-cols-4">
            {metrics.map((metric) => <div key={metric.title} className={`${panel} p-6`}><div className="flex items-start justify-between"><div className="flex h-12 w-12 items-center justify-center rounded-xl bg-gray-100" style={{ color, backgroundColor: contrastingText(color) }}><Icon name={metric.icon} /></div><span className="rounded-full bg-gray-50 dark:bg-gray-800/60 px-2.5 py-1 text-xs font-medium text-gray-500 dark:text-gray-400">{metric.period}</span></div><p className="mt-5 text-sm text-gray-500 dark:text-gray-400">{metric.title}</p><p className="mt-1 text-2xl font-semibold tracking-tight text-gray-900 dark:text-white tabular-nums">{metric.value}</p><p className="mt-2 text-xs text-gray-500 dark:text-gray-400">{metric.detail}</p></div>)}
          </section>
          {section === "overview" && <OverviewCharts primary={color} secondary={secondaryColor} issued={data.points_issued} redeemed={data.points_redeemed} />}
          <section className={panel}><div className="flex items-center justify-between border-b border-gray-100 dark:border-gray-800 p-6"><div><h2 className="font-semibold">Recent activity</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Latest security and program events</p></div><button onClick={() => setSection("audit")} className="text-sm font-semibold" style={{ color: "var(--brand-secondary-text)" }}>View all</button></div><ul className="divide-y divide-gray-100 dark:divide-gray-800">{recent.map((log) => <li key={log.id} className="flex gap-3 px-6 py-4"><span className="mt-1 h-2 w-2 shrink-0 rounded-full" style={{ backgroundColor: "var(--brand-secondary)" }} /><div className="min-w-0"><p className="text-sm font-medium text-gray-800 dark:text-gray-100">{log.event_type.replaceAll("_", " ")}</p><p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{shops.find((s) => s.id === log.shop_id)?.name ?? "Brand"} · {new Date(log.created_at).toLocaleString()}</p></div></li>)}</ul>{!recent.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">No activity yet.</p>}</section>
        </div>

        <section hidden={section !== "branches"} className={panel}>
          <SectionHeading title="Branches" description="Manage locations and their availability." action={<button onClick={newBranch} className={primary}><Icon name="plus" className="h-4 w-4" /> New Branch</button>} />
          <div className="overflow-x-auto"><table className="w-full text-left"><thead className="border-y border-gray-100 dark:border-gray-800 bg-gray-50/70 dark:bg-gray-800/60"><tr>{["Branch", "Code", "Address", "Managers", "Status", "Actions"].map((x) => <th key={x} className={th}>{x}</th>)}</tr></thead><tbody className="divide-y divide-gray-100 dark:divide-gray-800">{shops.map((shop) => <tr key={shop.id} className="hover:bg-gray-50/80 dark:hover:bg-gray-800/40"><td className={`${td} font-medium text-gray-900 dark:text-white`}>{shop.name}<p className="mt-1 text-xs text-gray-400">/{shop.slug}</p></td><td className={td}>{shop.branch_code || "—"}</td><td className={td}>{shop.address || "—"}</td><td className={`${td} tabular-nums`}>{shop.manager_count}</td><td className={td}><Status active={shop.is_active} /></td><td className={`${td} whitespace-nowrap`}><button onClick={() => { setError(""); setBranch({ id: shop.id, name: shop.name, slug: shop.slug, branchCode: shop.branch_code ?? "", address: shop.address ?? "", isActive: shop.is_active }); setBranchOpen(true); }} className="font-medium" style={{ color: "var(--brand-secondary-text)" }}>Edit</button><button disabled={busy} onClick={() => void send("/api/brand/branches", "POST", { id: shop.id, name: shop.name, slug: shop.slug, branchCode: shop.branch_code, address: shop.address, isActive: !shop.is_active }, "Branch status updated.")} className="ml-4 text-gray-600 dark:text-gray-300 disabled:opacity-50">{shop.is_active ? "Deactivate" : "Activate"}</button></td></tr>)}</tbody></table>{!shops.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">No branches yet.</p>}</div>
        </section>

        <section hidden={section !== "managers"} className={panel}>
          <SectionHeading title="Shop Managers" description="Assign branch access and manage manager accounts." action={<button onClick={newManager} className={primary}><Icon name="plus" className="h-4 w-4" /> Add Manager</button>} />
          <p className="px-6 pb-4 text-xs text-gray-500 dark:text-gray-400">Deactivation only removes access to this brand. Shared-account passwords cannot be reset here.</p>
          <div className="overflow-x-auto"><table className="w-full text-left"><thead className="border-y border-gray-100 dark:border-gray-800 bg-gray-50/70 dark:bg-gray-800/60"><tr>{["Manager", "Assigned branch", "Status", "Actions"].map((x) => <th key={x} className={th}>{x}</th>)}</tr></thead><tbody className="divide-y divide-gray-100 dark:divide-gray-800">{managers.map((item) => <ManagerRow key={item.id} manager={item} shops={shops} busy={busy} send={send} onReset={() => { setError(""); setResetManager(item); setResetPassword(""); setManagerOpen(true); }} />)}</tbody></table>{!managers.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">No managers yet.</p>}</div>
        </section>
        {section === "rewards" && <RewardsQr brand={brand} shops={shops} />}
        <div hidden={section !== "vouchers"}><VoucherRules /></div>
        <div hidden={section !== "customers"}><CustomerAnalytics shops={shops} /></div>
        <div hidden={section !== "accounting"}><AccountingLedger shops={shops} /></div>
        <section hidden={section !== "audit"} className={panel}>
          <SectionHeading title="Audit Logs" description="Review security and activity across your brand." />
          <form onSubmit={(event) => { event.preventDefault(); setAppliedFilters({ ...filters }); }} className="grid gap-3 px-6 pb-6 sm:grid-cols-2 xl:grid-cols-5">
            <label className="text-sm text-gray-600 dark:text-gray-300">Branch<select aria-label="Filter branch" className={input} value={filters.shopId} onChange={(e) => setFilters({ ...filters, shopId: e.target.value })}><option value="">All branches</option>{shops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}</option>)}</select></label>
            <label className="text-sm text-gray-600 dark:text-gray-300">Event type<input placeholder="e.g. point_earn" aria-label="Filter event type" className={input} value={filters.eventType} onChange={(e) => setFilters({ ...filters, eventType: e.target.value })} /></label>
            <label className="text-sm text-gray-600 dark:text-gray-300">From (UTC)<input type="date" className={input} value={filters.from} onChange={(e) => setFilters({ ...filters, from: e.target.value })} /></label>
            <label className="text-sm text-gray-600 dark:text-gray-300">To (UTC)<input type="date" className={input} value={filters.to} onChange={(e) => setFilters({ ...filters, to: e.target.value })} /></label>
            <button className={`${primary} self-end`}>Apply filters</button>
          </form>
          <div className="overflow-x-auto"><table className="w-full text-left"><thead className="border-y border-gray-100 dark:border-gray-800 bg-gray-50/70 dark:bg-gray-800/60"><tr>{["Time", "Event", "Branch", "Actor", "Details"].map((x) => <th key={x} className={th}>{x}</th>)}</tr></thead><tbody className="divide-y divide-gray-100 dark:divide-gray-800">{audit.logs.map((log) => <tr key={log.id} className="hover:bg-gray-50/80 dark:hover:bg-gray-800/40"><td className={`${td} whitespace-nowrap tabular-nums`}>{new Date(log.created_at).toLocaleString()}</td><td className={td}>{log.event_type}</td><td className={td}>{shops.find((s) => s.id === log.shop_id)?.name ?? "—"}</td><td className={td}>{log.actor_email ?? "—"}</td><td className={td}>{typeof log.metadata?.receipt_reference === "string" && <p className="mb-1 break-all">Receipt Ref: {log.metadata.receipt_reference}</p>}<details><summary className="cursor-pointer">View</summary><pre className="max-w-80 whitespace-pre-wrap break-all">{JSON.stringify(log.metadata, null, 2)}</pre></details></td></tr>)}</tbody></table>{!audit.logs.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">No matching events.</p>}</div>
          <div className="flex items-center gap-4 p-6 text-sm"><button disabled={audit.page === 0} onClick={() => void loadAudit(audit.page - 1).catch((e) => setError(e.message))} className="disabled:opacity-40">Previous</button><span className="text-gray-500 dark:text-gray-400">Page {audit.page + 1} · {audit.count} events</span><button disabled={(audit.page + 1) * 50 >= audit.count} onClick={() => void loadAudit(audit.page + 1).catch((e) => setError(e.message))} className="disabled:opacity-40">Next</button></div>
        </section>
        <section hidden={section !== "settings"} className="space-y-5">
          <div className={panel}><SectionHeading title="Brand Settings" description="Your business details and white-label identity." /><form key={JSON.stringify(brand)} onSubmit={(event) => { event.preventDefault(); void send("/api/brand/settings", "POST", new FormData(event.currentTarget), "Brand settings saved."); }} className="grid gap-4 px-6 pb-6 sm:grid-cols-2">
            {([["legal_name", "Legal name", "text"], ["address", "Address", "text"], ["phone", "Phone", "tel"], ["contact_email", "Contact email", "email"]] as const).map(([name, label, type]) => <label key={name} className="text-sm font-medium text-gray-700 dark:text-gray-200">{label}<input required type={type} name={name} defaultValue={brand[name] ?? ""} maxLength={500} className={input} /></label>)}
            {brand.logo_url && <div className="sm:col-span-2">
              {/* eslint-disable-next-line @next/next/no-img-element */}
              <img src={brand.logo_url} alt={`${brand.name} logo`} className="max-h-20 max-w-40 object-contain" />
            </div>}
            {(["primary_color", "secondary_color"] as const).map((name) => <label key={name} className="text-sm font-medium capitalize text-gray-700 dark:text-gray-200">{name.replace("_", " ")}<input name={name} type="color" defaultValue={brand[name] || "#111827"} className="mt-2 block h-10 w-20" /></label>)}
            <label className="text-sm font-medium text-gray-700 dark:text-gray-200 sm:col-span-2">Upload logo (PNG, JPEG or WebP, max 2 MB)<input type="file" name="logo" accept="image/png,image/jpeg,image/webp" className={input} /></label><div className="sm:col-span-2"><button disabled={busy} className={primary}>Save settings</button></div>
          </form></div>
        </section>
      </main>
    </div>
    <Drawer open={branchOpen} onClose={() => setBranchOpen(false)} title={branch.id ? "Edit branch" : "Create branch"}>
      <form onSubmit={saveBranch} className="space-y-4">
        {([["name", "Branch name", true], ["slug", "Slug (lowercase-hyphenated)", true], ["branchCode", "Branch code", false], ["address", "Branch address", false]] as const).map(([key, label, required]) => <label key={key} className="block text-sm font-medium text-gray-700 dark:text-gray-200">{label}<input required={required} className={input} value={branch[key]} onChange={(e) => setBranch({ ...branch, [key]: e.target.value })} /></label>)}
        {error && <p role="alert" className="text-sm text-red-700 dark:text-red-300">{error}</p>}<button disabled={busy} className={`${primary} w-full`}>{branch.id ? "Save branch" : "Add branch"}</button><button type="button" onClick={() => setBranchOpen(false)} className={`${secondary} w-full`}>Cancel</button>
      </form>
    </Drawer>
    <Drawer open={managerOpen} onClose={() => setManagerOpen(false)} title={resetManager ? "Reset manager password" : "Create manager"}>
      {resetManager ? <form onSubmit={(event) => { event.preventDefault(); void send("/api/brand/managers", "PATCH", { id: resetManager.id, action: "password", password: resetPassword }, "Password reset.").then((ok) => { if (ok) { setResetPassword(""); setManagerOpen(false); } }); }} className="space-y-4">
        <p className="text-sm text-gray-600 dark:text-gray-300">Set a new password for {resetManager.email}.</p><label className="block text-sm font-medium text-gray-700 dark:text-gray-200">New password (12+ characters)<input required minLength={12} maxLength={128} type="password" autoComplete="new-password" className={input} value={resetPassword} onChange={(e) => setResetPassword(e.target.value)} /></label>{error && <p role="alert" className="text-sm text-red-700 dark:text-red-300">{error}</p>}<button disabled={busy} className={`${primary} w-full`}>Reset password</button>
      </form> : <form onSubmit={saveManager} className="space-y-4">
        <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Email<input required type="email" className={input} value={manager.email} onChange={(e) => setManager({ ...manager, email: e.target.value })} /></label>
        <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Initial password (12+ characters)<input required type="password" autoComplete="new-password" minLength={12} maxLength={128} className={input} value={manager.password} onChange={(e) => setManager({ ...manager, password: e.target.value })} /></label>
        <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Assigned branch<select required className={input} value={manager.shopId} onChange={(e) => setManager({ ...manager, shopId: e.target.value })}><option value="">Select a branch</option>{shops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}</option>)}</select></label>
        {error && <p role="alert" className="text-sm text-red-700 dark:text-red-300">{error}</p>}<button disabled={busy || !shops.length} className={`${primary} w-full`}>Create manager</button>
      </form>}
    </Drawer>
  </div>;
}

function SectionHeading({ title, description, action }: { title: string; description: string; action?: React.ReactNode }) {
  return <div className="flex flex-wrap items-center justify-between gap-4 p-6"><div><h1 className="text-lg font-semibold text-gray-900 dark:text-white">{title}</h1><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">{description}</p></div>{action}</div>;
}

function ManagerRow({ manager, shops, busy, send, onReset }: {
  manager: Manager; shops: Branch[]; busy: boolean; onReset: () => void;
  send: (url: string, method: string, body: object, success: string) => Promise<boolean>;
}) {
  const [shopId, setShopId] = useState(manager.assigned_shop_id);
  return <tr className="hover:bg-gray-50/80 dark:hover:bg-gray-800/40"><td className={`${td} font-medium text-gray-900 dark:text-white`}>{manager.email}</td><td className={td}><div className="flex min-w-56 gap-2"><select aria-label={`Branch for ${manager.email}`} className="rounded-lg border border-gray-200 bg-white px-2 py-2 text-sm text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100" value={shopId} onChange={(e) => setShopId(e.target.value)}>{shops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}</option>)}</select><button disabled={busy || shopId === manager.assigned_shop_id} className="text-xs font-medium disabled:opacity-40" style={{ color: "var(--brand-secondary-text)" }} onClick={() => void send("/api/brand/managers", "PATCH", { id: manager.id, shopId, isActive: manager.is_active }, "Manager reassigned.")}>Reassign</button></div></td><td className={td}><Status active={manager.is_active} /></td><td className={`${td} whitespace-nowrap`}><button disabled={busy} onClick={() => void send("/api/brand/managers", "PATCH", { id: manager.id, shopId: manager.assigned_shop_id, isActive: !manager.is_active }, "Manager status updated.")} className="disabled:opacity-50">{manager.is_active ? "Deactivate" : "Activate"}</button><button onClick={onReset} className="ml-4 font-medium" style={{ color: "var(--brand-secondary-text)" }}>Reset password</button></td></tr>;
}
