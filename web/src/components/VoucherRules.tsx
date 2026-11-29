"use client";

import { useCallback, useEffect, useState, type FormEvent } from "react";
import type { SpendVoucherRule } from "@/types/loyalty";
import Drawer from "@/components/brand/tailadmin/Drawer";
import Icon from "@/components/brand/tailadmin/Icons";

const blank = { id: "", name: "", min_spend_amount: "", window_days: "30", discount_type: "percent", discount_value: "", voucher_valid_days: "30", is_active: true };
const input = "mt-1 w-full rounded-xl border border-gray-200 bg-white px-4 py-3 text-sm text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100";

export default function VoucherRules() {
  const [rules, setRules] = useState<SpendVoucherRule[]>([]);
  const [form, setForm] = useState(blank);
  const [error, setError] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const [open, setOpen] = useState(false);
  const load = useCallback(async () => {
    const res = await fetch("/api/brand/voucher-rules");
    const data = await res.json();
    if (!res.ok) throw new Error(data.error ?? "Could not load voucher rules.");
    setRules(data.rules);
  }, []);
  useEffect(() => {
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void load().catch((err) => setError(err instanceof Error ? err.message : "Could not load voucher rules."));
  }, [load]);
  async function save(rule: object) {
    setBusy(true); setError(""); setMessage("");
    try {
      const res = await fetch("/api/brand/voucher-rules", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(rule) });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error ?? "Could not save voucher rule.");
      await load();
      setMessage("Voucher rule saved.");
      return true;
    } catch (err) {
      setError(err instanceof Error ? err.message : "Could not save voucher rule.");
      return false;
    } finally { setBusy(false); }
  }
  async function submit(event: FormEvent) {
    event.preventDefault();
    if (await save({ ...form, id: form.id || null, window_days: Number(form.window_days), voucher_valid_days: Number(form.voucher_valid_days) })) { setForm(blank); setOpen(false); }
  }
  function edit(rule: SpendVoucherRule) {
    setForm({ ...rule, min_spend_amount: String(rule.min_spend_amount), discount_value: String(rule.discount_value), window_days: String(rule.window_days), voucher_valid_days: String(rule.voucher_valid_days) });
    setError(""); setOpen(true);
  }
  return <section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 shadow-xs">
    <div className="flex flex-wrap items-center justify-between gap-4 p-6"><div><h2 className="text-lg font-semibold">Spend Voucher Rules</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Issue a voucher when rolling EUR spend reaches the threshold.</p></div><button type="button" onClick={() => { setForm(blank); setError(""); setOpen(true); }} className="brand-primary inline-flex items-center gap-2 rounded-xl px-4 py-3 text-sm font-semibold"><Icon name="plus" className="h-4 w-4" /> Create rule</button></div>
    {error && <p role="alert" className="px-6 pb-3 text-sm text-red-700 dark:text-red-300">{error}</p>}
    {message && <p role="status" className="px-6 pb-3 text-sm text-emerald-700 dark:text-emerald-300">{message}</p>}
    <div className="overflow-x-auto"><table className="w-full text-left text-sm"><thead className="border-y border-gray-100 dark:border-gray-800 bg-gray-50/70 dark:bg-gray-800/60"><tr>{["Rule", "Minimum spend", "Window", "Discount", "Validity", "Status", "Actions"].map((x) => <th key={x} className="whitespace-nowrap px-6 py-4 text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400">{x}</th>)}</tr></thead><tbody className="divide-y divide-gray-100 dark:divide-gray-800">
      {rules.map((rule) => <tr key={rule.id} className="hover:bg-gray-50/80 dark:hover:bg-gray-800/40"><td className="px-6 py-4 font-medium">{rule.name}</td><td className="px-6 py-4 tabular-nums">€{Number(rule.min_spend_amount).toFixed(2)}</td><td className="px-6 py-4">{rule.window_days} days</td><td className="px-6 py-4 tabular-nums">{rule.discount_type === "percent" ? `${rule.discount_value}%` : `€${Number(rule.discount_value).toFixed(2)}`}</td><td className="px-6 py-4">{rule.voucher_valid_days} days</td><td className="px-6 py-4"><span className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-medium ${rule.is_active ? "bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-300" : "bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300"}`}><span className={`h-1.5 w-1.5 rounded-full ${rule.is_active ? "bg-emerald-500" : "bg-gray-400"}`} />{rule.is_active ? "Active" : "Inactive"}</span></td><td className="whitespace-nowrap px-6 py-4"><button type="button" onClick={() => edit(rule)} className="font-medium" style={{ color: "var(--brand-secondary-text)" }}>Edit</button><button type="button" disabled={busy} onClick={() => void save({ ...rule, is_active: !rule.is_active })} className="ml-4 text-gray-600 dark:text-gray-300 disabled:opacity-50">{rule.is_active ? "Disable" : "Enable"}</button></td></tr>)}
    </tbody></table>{!rules.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">No voucher rules yet.</p>}</div>
    <Drawer open={open} onClose={() => setOpen(false)} title={form.id ? "Edit voucher rule" : "Create voucher rule"}>
    <form onSubmit={submit} className="grid gap-4">
      <label className="text-sm">Name<input required maxLength={100} className={input} value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} /></label>
      <label className="text-sm">Minimum spend (EUR)<input required type="number" min="0" max="99999999.99" step="0.01" className={input} value={form.min_spend_amount} onChange={(e) => setForm({ ...form, min_spend_amount: e.target.value })} /></label>
      <label className="text-sm">Rolling window (days)<input required type="number" min="1" max="3650" step="1" className={input} value={form.window_days} onChange={(e) => setForm({ ...form, window_days: e.target.value })} /></label>
      <label className="text-sm">Discount type<select className={input} value={form.discount_type} onChange={(e) => setForm({ ...form, discount_type: e.target.value })}><option value="percent">Percent</option><option value="fixed">Fixed EUR</option></select></label>
      <label className="text-sm">Discount value<input required type="number" min="0.01" max={form.discount_type === "percent" ? "100" : "99999999.99"} step="0.01" className={input} value={form.discount_value} onChange={(e) => setForm({ ...form, discount_value: e.target.value })} /></label>
      <label className="text-sm">Voucher validity (days)<input required type="number" min="1" max="3650" step="1" className={input} value={form.voucher_valid_days} onChange={(e) => setForm({ ...form, voucher_valid_days: e.target.value })} /></label>
      <label className="flex items-center gap-2 text-sm"><input type="checkbox" checked={form.is_active} onChange={(e) => setForm({ ...form, is_active: e.target.checked })} /> Active</label>
      {error && <p role="alert" className="text-sm text-red-700 dark:text-red-300">{error}</p>}
      <button disabled={busy} className="brand-primary rounded-xl px-4 py-3 text-sm font-semibold disabled:opacity-50">Save rule</button>
      <button type="button" onClick={() => setOpen(false)} className="rounded-xl border border-gray-200 dark:border-gray-800 px-4 py-3 text-sm text-gray-700 dark:text-gray-200">Cancel</button>
    </form>
    </Drawer>
  </section>;
}
