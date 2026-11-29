"use client";

import type { CSSProperties } from "react";
import type { Cohort } from "./overview-types";

const monthFormat = new Intl.DateTimeFormat("en-GB", { month: "short", year: "numeric", timeZone: "UTC" });

export default function RetentionMatrixChart({ cohorts, visited, repeat, primary }: {
  cohorts: Cohort[]; visited: number; repeat: number; primary: string;
}) {
  const rate = visited ? repeat / visited * 100 : null;
  const now = new Date();
  const cutoff = Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 1, 1);
  const completed = cohorts.filter((cohort) => Date.parse(`${cohort.month}T00:00:00Z`) < cutoff && cohort.retained[1] !== null);
  const change = completed.length >= 2
    ? 100 * (completed[0].retained[1]! / completed[0].size - completed[1].retained[1]! / completed[1].size)
    : null;
  return <section className="h-full rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs">
    <div className="flex flex-wrap items-start justify-between gap-3">
      <div><h2 className="font-semibold text-gray-900 dark:text-white">Repeat Visit Retention</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Customers returning on a different UTC date</p></div>
      <span className="rounded-full bg-gray-100 dark:bg-gray-800 px-3 py-1 text-xs font-medium text-gray-600 dark:text-gray-300">{change === null ? "Trend unavailable" : `${change >= 0 ? "+" : ""}${change.toFixed(1)} pp vs prior cohort`}</span>
    </div>
    <div className="mt-5"><p className="text-3xl font-semibold tabular-nums text-gray-900 dark:text-white">{rate === null ? "—" : `${rate.toFixed(1)}%`}</p>
      <p className="mt-1 text-xs text-gray-500 dark:text-gray-400">{repeat.toLocaleString()} of {visited.toLocaleString()} customers with recorded visits have returned</p></div>
    {!cohorts.length ? <p className="mt-8 rounded-xl bg-gray-50 dark:bg-gray-800/60 p-4 text-sm text-gray-500 dark:text-gray-400">No recent sign-ups yet. Cohorts appear as customers join and scans are recorded.</p> :
      <div className="cohort-matrix mt-6 overflow-x-auto" style={{ "--cohort-color": primary } as CSSProperties}><table className="w-full min-w-[400px] text-left text-xs tabular-nums">
        <thead className="text-gray-500 dark:text-gray-400"><tr><th className="pb-2 font-medium">Joined · size</th>{Array.from({ length: 6 }, (_, index) => <th key={index} className="pb-2 text-center font-medium">M{index}</th>)}</tr></thead>
        <tbody>{cohorts.map((cohort) => <tr key={cohort.month}>
          <th className="whitespace-nowrap py-1 pr-3 font-medium text-gray-700 dark:text-gray-200">{monthFormat.format(new Date(`${cohort.month}T00:00:00Z`))} · {cohort.size}</th>
          {cohort.retained.map((count, i) => {
            const percentage = count === null ? null : count / cohort.size * 100;
            const opacity = percentage === null ? 0 : 0.06 + percentage / 100 * 0.23;
            return <td key={i} className="p-1 text-center"><span title={count === null ? "Future month" : `${count} of ${cohort.size} customers returned`} className={`block rounded-md px-1 py-2 text-gray-800 dark:text-gray-100 ${percentage === null ? "bg-gray-50 dark:bg-gray-800/60" : ""}`}
              style={percentage === null ? undefined : { backgroundColor: `color-mix(in srgb, var(--cohort-accent) ${opacity * 100}%, transparent)` }}>{percentage === null ? "—" : `${Math.round(percentage)}%`}</span></td>;
          })}
        </tr>)}</tbody>
      </table></div>}
    {visited < 5 && <p className="mt-4 text-xs text-gray-500 dark:text-gray-400">Early data: a few visits can make percentages change substantially.</p>}
    <p className="mt-4 text-xs leading-5 text-gray-500 dark:text-gray-400">Cohorts use the first brand card date. M0 is the join month; each cell is the share of that cohort with a second or later transaction date in that month. Future months are unavailable. Trend compares M1 of the two latest completed cohorts.</p>
  </section>;
}
