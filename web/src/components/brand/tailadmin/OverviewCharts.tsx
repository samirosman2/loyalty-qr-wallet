"use client";

import { useCallback, useEffect, useState } from "react";
import SpendBreakdownChart from "./SpendBreakdownChart";
import RetentionMatrixChart from "./RetentionMatrixChart";
import BranchPerformanceChart from "./BranchPerformanceChart";
import type { OverviewMetrics } from "./overview-types";

export default function OverviewCharts({ primary, secondary, issued, redeemed }: {
  primary: string; secondary: string; issued: number; redeemed: number;
}) {
  const [data, setData] = useState<OverviewMetrics | null>(null);
  const [error, setError] = useState("");
  const load = useCallback(async () => {
    setError("");
    try {
      const response = await fetch("/api/brand/overview");
      const result = await response.json();
      if (!response.ok) throw new Error(result.error ?? "Could not load overview charts.");
      setData(result);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not load overview charts.");
    }
  }, []);
  useEffect(() => {
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void load();
  }, [load]);
  if (error) return <div role="alert" className="rounded-2xl border border-red-100 dark:border-red-900 bg-red-50 dark:bg-red-950/40 p-6 text-sm text-red-700 dark:text-red-300">{error} <button type="button" onClick={() => void load()} className="underline">Retry</button></div>;
  if (!data) return <div className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 text-sm text-gray-500 dark:text-gray-400" role="status">Loading overview charts…</div>;
  return <div className="grid grid-cols-1 gap-6 xl:grid-cols-12">
    <div className="xl:col-span-12"><SpendBreakdownChart series={data.series} primary={primary} secondary={secondary} /></div>
    <div className="xl:col-span-6"><RetentionMatrixChart cohorts={data.cohorts} visited={data.visited_customers} repeat={data.repeat_customers} primary={primary} /></div>
    <div className="xl:col-span-6"><BranchPerformanceChart branches={data.branches} rewards={data.top_rewards} issued={issued} redeemed={redeemed} primary={primary} secondary={secondary} /></div>
  </div>;
}
