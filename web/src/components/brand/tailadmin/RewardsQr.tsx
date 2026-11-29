"use client";

import { useEffect, useState, useSyncExternalStore, type FormEvent } from "react";
import { useRouter } from "next/navigation";
import { QRCodeSVG } from "qrcode.react";
import type { Reward } from "@/types/loyalty";
import BrandMark from "./BrandMark";
import Drawer from "./Drawer";
import Icon from "./Icons";

type Branch = { id: string; name: string; slug: string; is_active: boolean };
type Brand = { name: string; logo_url: string | null };
type Form = { id: string; shopId: string; title: string; points: string };
const input = "mt-1 w-full rounded-xl border border-gray-200 bg-white px-4 py-3 text-sm text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100";
const primary = "brand-primary inline-flex items-center justify-center gap-2 rounded-xl border border-gray-300 dark:border-gray-700 px-4 py-3 text-sm font-semibold hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-50";
const outline = "inline-flex items-center justify-center rounded-xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 px-4 py-3 text-sm font-semibold text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 disabled:cursor-not-allowed disabled:opacity-50";
const noopSubscribe = () => () => {};

export default function RewardsQr({ brand, shops }: { brand: Brand; shops: Branch[] }) {
  const router = useRouter();
  const origin = useSyncExternalStore(noopSubscribe, () => window.location.origin, () => "");
  const [rewards, setRewards] = useState<Reward[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const [open, setOpen] = useState(false);
  const [form, setForm] = useState<Form>({ id: "", shopId: "", title: "", points: "" });
  const [qrShopId, setQrShopId] = useState("");
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    async function load() {
      try {
        const response = await fetch("/api/merchant/shops", { signal: controller.signal });
        if (response.status === 401) { router.replace("/merchant/login"); return; }
        const data = await response.json();
        if (!response.ok) throw new Error(data.error ?? "Could not load rewards.");
        if (!Array.isArray(data.shops) || (data.shops.length > 0 && !Array.isArray(data.shops[0].rewards))) {
          throw new Error("The rewards response was incomplete.");
        }
        if (!controller.signal.aborted) setRewards(data.shops[0]?.rewards ?? []);
      } catch (err) {
        if (!controller.signal.aborted) setError(err instanceof Error ? err.message : "Could not load rewards.");
      } finally {
        if (!controller.signal.aborted) setLoading(false);
      }
    }
    void load();
    return () => controller.abort();
  }, [router]);

  const activeShops = shops.filter((shop) => shop.is_active);
  const qrShop = activeShops.find((shop) => shop.id === qrShopId) ?? activeShops[0];
  const joinUrl = qrShop && origin ? `${origin}/join/${encodeURIComponent(qrShop.slug)}` : "";

  async function save(method: "POST" | "PATCH", body: object) {
    setBusy(true); setError(""); setMessage("");
    try {
      const response = await fetch("/api/merchant/rewards", {
        method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
      });
      if (response.status === 401) { router.replace("/merchant/login"); return false; }
      const data = await response.json();
      if (!response.ok) throw new Error(data.error ?? "Could not save reward.");
      if (!data.reward || typeof data.reward.id !== "string") throw new Error("Reward saved, but the response was incomplete. Reload the page to verify it.");
      const reward: Reward = data.reward;
      setRewards((current) => [...current.filter((item) => item.id !== reward.id), reward]
        .sort((a, b) => a.points_required - b.points_required));
      setMessage("Reward saved.");
      return true;
    } catch (err) {
      setError(err instanceof Error ? err.message : "Could not save reward.");
      return false;
    } finally { setBusy(false); }
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    const fields = { title: form.title, points_required: Number(form.points) };
    const ok = form.id ? await save("PATCH", { rewardId: form.id, ...fields }) :
      await save("POST", { shopId: form.shopId, ...fields });
    if (ok) setOpen(false);
  }

  async function copyLink() {
    try {
      await navigator.clipboard.writeText(joinUrl);
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    } catch {
      window.prompt("Copy the join link:", joinUrl);
    }
  }

  return <div className="grid grid-cols-1 items-start gap-6 lg:grid-cols-12">
    <section className="min-w-0 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 shadow-xs lg:col-span-7">
      <div className="flex flex-wrap items-center justify-between gap-4 p-6">
        <div><h1 className="text-lg font-semibold">Points Rewards</h1><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Rewards can be redeemed at any branch of your brand.</p></div>
        <button type="button" disabled={!shops.length || loading || busy} onClick={() => {
          setForm({ id: "", shopId: activeShops[0]?.id ?? shops[0]?.id ?? "", title: "", points: "" }); setError(""); setOpen(true);
        }} className={primary}><Icon name="plus" className="h-4 w-4" /> Add Reward</button>
      </div>
      {error && <p role="alert" className="px-6 pb-3 text-sm text-red-700 dark:text-red-300">{error}</p>}
      {message && <p role="status" className="px-6 pb-3 text-sm text-emerald-700 dark:text-emerald-300">{message}</p>}
      <div className="overflow-x-auto">
        <table className="w-full text-left text-sm">
          <thead className="border-y border-gray-100 dark:border-gray-800 bg-gray-50/70 dark:bg-gray-800/60"><tr>{["Reward title", "Points required", "Status", "Actions"].map((heading) => <th key={heading} className="whitespace-nowrap px-6 py-4 text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400">{heading}</th>)}</tr></thead>
          <tbody className="divide-y divide-gray-100 dark:divide-gray-800">{rewards.map((reward) => <tr key={reward.id} className="hover:bg-gray-50/80 dark:hover:bg-gray-800/40">
            <td className="px-6 py-4 font-medium text-gray-900 dark:text-white">{reward.title}</td>
            <td className="px-6 py-4 tabular-nums text-gray-600 dark:text-gray-300">{reward.points_required.toLocaleString()}</td>
            <td className="px-6 py-4"><span className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-medium ${reward.is_active ? "bg-emerald-50 dark:bg-emerald-950/40 text-emerald-700 dark:text-emerald-300" : "bg-gray-100 dark:bg-gray-800 text-gray-600 dark:text-gray-300"}`}><span className={`h-1.5 w-1.5 rounded-full ${reward.is_active ? "bg-emerald-500" : "bg-gray-400"}`} />{reward.is_active ? "Active" : "Paused"}</span></td>
            <td className="whitespace-nowrap px-6 py-4"><button type="button" disabled={busy} onClick={() => { setForm({ id: reward.id, shopId: reward.shop_id, title: reward.title, points: String(reward.points_required) }); setError(""); setOpen(true); }} className="font-medium text-gray-900 dark:text-white underline underline-offset-4 disabled:opacity-50">Edit</button><button type="button" disabled={busy} onClick={() => void save("PATCH", { rewardId: reward.id, is_active: !reward.is_active })} className="ml-4 text-gray-600 dark:text-gray-300 underline underline-offset-4 disabled:opacity-50">{reward.is_active ? "Pause" : "Activate"}</button></td>
          </tr>)}</tbody>
        </table>
        {!rewards.length && <p className="p-6 text-sm text-gray-500 dark:text-gray-400">{loading ? "Loading rewards…" : error ? "Rewards could not be loaded." : "No rewards yet."}</p>}
      </div>
    </section>

    <section className="rewards-qr-print rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs lg:col-span-5">
      <h2 className="text-lg font-semibold">Sign-Up QR Kit</h2>
      <p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Share this code with customers to join your loyalty program.</p>
      <div className="mt-6 flex flex-col items-center text-center">
        <BrandMark name={brand.name} logoUrl={brand.logo_url} className="h-16 w-16" />
        <h3 className="mt-4 text-xl font-semibold">Join {brand.name}</h3>
        {activeShops.length > 1 ? <label className="mt-4 w-full text-left text-sm font-medium text-gray-700 dark:text-gray-200 print:hidden">Sign-up branch<select value={qrShop?.id ?? ""} onChange={(event) => { setQrShopId(event.target.value); setCopied(false); }} className={input}>{activeShops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}</option>)}</select></label> :
          qrShop && <p className="mt-2 text-sm text-gray-500 dark:text-gray-400">{qrShop.name}</p>}
        {activeShops.length > 1 && <p className="mt-2 hidden text-sm text-gray-500 dark:text-gray-400 print:block">{qrShop?.name}</p>}
        {joinUrl ? <div className="mt-5 rounded-xl border border-gray-100 bg-white p-3"><QRCodeSVG value={joinUrl} size={208} level="M" marginSize={1} title={`Sign-up QR for ${brand.name}`} /></div> :
          <p className="mt-5 text-sm text-gray-500 dark:text-gray-400">{activeShops.length ? "Preparing link…" : "Activate a branch to create a sign-up link."}</p>}
        {joinUrl && <p className="mt-4 w-full break-all rounded-lg bg-gray-50 dark:bg-gray-800/60 p-3 text-xs text-gray-600 dark:text-gray-300">{joinUrl}</p>}
        <div className="mt-5 grid w-full gap-2 sm:grid-cols-2 print:hidden">
          <button type="button" disabled={!joinUrl} onClick={() => void copyLink()} className={primary}>{copied ? "Copied!" : "Copy Join Link"}</button>
          <button type="button" disabled={!joinUrl} onClick={() => window.print()} className={outline}>Print Sign-Up QR</button>
        </div>
      </div>
    </section>
    <Drawer open={open} onClose={() => setOpen(false)} title={form.id ? "Edit reward" : "Add reward"}>
      <form onSubmit={submit} className="space-y-4">
        {!form.id && <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Recorded branch<select required value={form.shopId} onChange={(event) => setForm({ ...form, shopId: event.target.value })} className={input}>{shops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}{shop.is_active ? "" : " (inactive)"}</option>)}</select><span className="mt-1 block text-xs font-normal text-gray-500 dark:text-gray-400">The reward is available across your brand.</span></label>}
        <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Reward title<input required maxLength={100} value={form.title} onChange={(event) => setForm({ ...form, title: event.target.value })} className={input} /></label>
        <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Points required<input required type="number" min={1} max={1000000} step={1} value={form.points} onChange={(event) => setForm({ ...form, points: event.target.value })} className={input} /></label>
        {error && <p role="alert" className="text-sm text-red-700 dark:text-red-300">{error}</p>}
        <button disabled={busy} className={`${primary} w-full`}>{form.id ? "Save reward" : "Add reward"}</button>
        <button type="button" onClick={() => setOpen(false)} className={`${outline} w-full`}>Cancel</button>
      </form>
    </Drawer>
  </div>;
}
