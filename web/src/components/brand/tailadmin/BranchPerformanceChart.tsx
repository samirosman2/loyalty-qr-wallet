"use client";

import { euro, type BranchMetric } from "./overview-types";

export default function BranchPerformanceChart({ branches, rewards, issued, redeemed, primary, secondary }: {
  branches: BranchMetric[]; rewards: { title: string; redemptions: number }[]; issued: number; redeemed: number;
  primary: string; secondary: string;
}) {
  const max = Math.max(1, ...branches.map((branch) => branch.spend));
  const ratio = issued > 0 ? Math.min(1, Math.max(0, redeemed / issued)) : 0;
  return <section className="h-full rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs">
    <h2 className="font-semibold text-gray-900 dark:text-white">Branch Performance &amp; Points Balance</h2>
    <p className="mt-1 text-sm text-gray-500 dark:text-gray-400">All-time EUR purchases and recorded point transactions</p>
    <div className="mt-6 space-y-4">
      {branches.length === 0 && <p className="rounded-xl bg-gray-50 dark:bg-gray-800/60 p-4 text-sm text-gray-500 dark:text-gray-400">No branches yet.</p>}
      {branches.map((branch) => <div key={branch.id}>
        <div className="flex flex-wrap items-baseline justify-between gap-1 text-sm"><span className="font-medium text-gray-800 dark:text-gray-100">{branch.name}</span><span className="tabular-nums text-gray-600 dark:text-gray-300">{euro(branch.spend)} · {branch.scans.toLocaleString()} scans</span></div>
        <div className="mt-2 h-2 overflow-hidden rounded-full bg-gray-100 dark:bg-gray-800"><div className="h-full rounded-full dark:ring-1 dark:ring-inset dark:ring-gray-300" style={{ width: `${branch.spend / max * 100}%`, backgroundColor: primary }} /></div>
      </div>)}
    </div>
    <div className="mt-6 flex items-center gap-4 rounded-xl bg-gray-50 dark:bg-gray-800 p-4">
      <div aria-hidden="true" className="h-14 w-14 shrink-0 rounded-full p-1.5" style={{ background: `conic-gradient(${secondary} ${ratio * 100}%, var(--chart-track) 0)` }}><div className="h-full w-full rounded-full bg-gray-50 dark:bg-gray-800" /></div>
      <div><p className="text-sm font-semibold text-gray-900 dark:text-white">Points issued vs. redeemed</p><p className="mt-1 text-sm tabular-nums text-gray-600 dark:text-gray-300">{issued.toLocaleString()} issued · {redeemed.toLocaleString()} redeemed</p></div>
    </div>
    {rewards.length > 0 && <div className="mt-6"><h3 className="text-sm font-semibold text-gray-900 dark:text-white">Top redeemed rewards</h3><ul className="mt-2 space-y-2">{rewards.map((reward, i) => <li key={`${reward.title}-${i}`} className="flex justify-between gap-3 text-sm text-gray-600 dark:text-gray-300"><span>{reward.title}</span><span className="tabular-nums">{reward.redemptions.toLocaleString()}</span></li>)}</ul></div>}
    <p className="mt-4 text-xs text-gray-500 dark:text-gray-400">Scans count recorded point transactions, not card lookups or voucher-only redemptions.</p>
  </section>;
}
