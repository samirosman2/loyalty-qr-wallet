"use client";

import { useId, useState } from "react";
import { euro, type Period, type SeriesPoint } from "./overview-types";

const periods: { key: Period; label: string }[] = [
  { key: "daily", label: "Daily" }, { key: "weekly", label: "Weekly" }, { key: "monthly", label: "Monthly" },
];
const width = 900, height = 250, left = 95, right = 18, top = 18, bottom = 40;
type Point = { x: number; y: number };

function line(points: Point[]) {
  if (!points.length) return "";
  return points.slice(1).reduce((path, point, index) => {
    const previous = points[index];
    const mid = (previous.x + point.x) / 2;
    return `${path} C ${mid} ${previous.y}, ${mid} ${point.y}, ${point.x} ${point.y}`;
  }, `M ${points[0].x} ${points[0].y}`);
}

function dateLabel(date: string, period: Period) {
  return new Intl.DateTimeFormat("en-GB", { timeZone: "UTC", month: "short", ...(period === "monthly" ? { year: "2-digit" as const } : { day: "numeric" as const }) }).format(new Date(`${date}T00:00:00Z`));
}

export default function SpendBreakdownChart({ series, primary, secondary }: {
  series: Record<Period, SeriesPoint[]>; primary: string; secondary: string;
}) {
  const [period, setPeriod] = useState<Period>("daily");
  const [hovered, setHovered] = useState<number | null>(null);
  const id = useId().replaceAll(":", "");
  const rows = series[period];
  const max = Math.max(1, ...rows.flatMap((row) => [row.spend, row.missing_discounts ? 0 : row.discounts]));
  const x = (index: number) => left + index * (width - left - right) / Math.max(1, rows.length - 1);
  const y = (value: number) => top + (1 - value / max) * (height - top - bottom);
  const spend = rows.map((row, i) => ({ x: x(i), y: y(row.spend) }));
  const discountSegments: Point[][] = [];
  rows.forEach((row, i) => {
    if (row.missing_discounts) return;
    if (i === 0 || rows[i - 1].missing_discounts) discountSegments.push([]);
    discountSegments[discountSegments.length - 1].push({ x: x(i), y: y(row.discounts) });
  });
  const area = (points: Point[]) => `${line(points)} L ${points[points.length - 1].x} ${y(0)} L ${points[0].x} ${y(0)} Z`;
  const selected = hovered === null ? null : rows[hovered];
  const incomplete = rows.reduce((count, row) => count + row.missing_discounts, 0);

  return <section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-6 shadow-xs">
    <div className="flex flex-wrap items-start justify-between gap-4">
      <div><h2 className="font-semibold text-gray-900 dark:text-white">Loyalty Spend &amp; Discounts</h2><p className="mt-1 text-sm text-gray-500 dark:text-gray-400">Tracked POS purchases and actual redemption discounts · UTC</p></div>
      <div className="inline-flex rounded-xl bg-gray-100 dark:bg-gray-800 p-1" role="group" aria-label="Chart period">
        {periods.map((item) => <button key={item.key} type="button" aria-pressed={period === item.key}
          onClick={() => { setPeriod(item.key); setHovered(null); }}
          className={`rounded-lg px-3 py-1.5 text-sm font-medium ${period === item.key ? "bg-white dark:bg-gray-900 text-gray-900 dark:text-white shadow-sm" : "text-gray-500 dark:text-gray-400 hover:text-gray-900 dark:hover:text-white"}`}>{item.label}</button>)}
      </div>
    </div>
    <div className="mt-5 flex flex-wrap gap-5 text-xs text-gray-600 dark:text-gray-300">
      <span className="flex items-center gap-2"><span className="h-2.5 w-2.5 rounded-full dark:ring-1 dark:ring-gray-300" style={{ backgroundColor: primary }} />Tracked POS Spend (EUR)</span>
      <span className="flex items-center gap-2"><span className="h-2.5 w-2.5 rounded-full dark:ring-1 dark:ring-gray-300" style={{ backgroundColor: secondary }} />Redeemed Discounts (EUR)</span>
    </div>
    <div className="relative mt-4">
      <div className="overflow-x-auto">
      <svg viewBox={`0 0 ${width} ${height}`} className="h-56 w-full min-w-[720px] sm:h-64" role="group" aria-label={`${period} spend and recorded discount chart. Focus each period for details.`}>
        <defs>
          <linearGradient id={`${id}spend`} x1="0" x2="0" y1="0" y2="1"><stop stopColor={primary} stopOpacity=".25" /><stop offset="1" stopColor={primary} stopOpacity=".01" /></linearGradient>
          <linearGradient id={`${id}discount`} x1="0" x2="0" y1="0" y2="1"><stop stopColor={secondary} stopOpacity=".22" /><stop offset="1" stopColor={secondary} stopOpacity=".01" /></linearGradient>
        </defs>
        {[0, 0.25, 0.5, 0.75, 1].map((fraction) => <g key={fraction}><line x1={left} x2={width - right} y1={y(max * fraction)} y2={y(max * fraction)} className="stroke-gray-200 dark:stroke-gray-700" strokeDasharray="4 4" /><text x={left - 8} y={y(max * fraction) + 4} textAnchor="end" className="fill-gray-500 dark:fill-gray-400 text-[11px] tabular-nums">{euro(max * fraction)}</text></g>)}
        {spend.length > 0 && <><path d={area(spend)} fill={`url(#${id}spend)`} /><path d={line(spend)} fill="none" strokeWidth="5" className="hidden dark:block dark:stroke-gray-300" /><path d={line(spend)} fill="none" stroke={primary} strokeWidth="2.5" /></>}
        {discountSegments.map((points, i) => <g key={i}><path d={area(points)} fill={`url(#${id}discount)`} /><path d={line(points)} fill="none" strokeWidth="5" className="hidden dark:block dark:stroke-gray-300" /><path d={line(points)} fill="none" stroke={secondary} strokeWidth="2.5" />{points.length === 1 && <circle cx={points[0].x} cy={points[0].y} r="3" fill={secondary} className="dark:stroke-gray-300" />}</g>)}
        {rows.map((row, i) => <g key={row.start}>
          {(i % Math.ceil(rows.length / 6) === 0 || i === rows.length - 1) && <text x={x(i)} y={height - 12} textAnchor={i === 0 ? "start" : i === rows.length - 1 ? "end" : "middle"} className="fill-gray-500 dark:fill-gray-400 text-[11px] tabular-nums">{dateLabel(row.start, period)}</text>}
          <rect x={x(i) - (width - left - right) / Math.max(1, rows.length - 1) / 2} y={top} width={(width - left - right) / Math.max(1, rows.length - 1)} height={height - top - bottom}
            fill="transparent" tabIndex={0} role="button" aria-label={`${dateLabel(row.start, period)}: spend ${euro(row.spend)}, ${row.missing_discounts ? `discount total incomplete, ${row.missing_discounts} missing` : `discount ${euro(row.discounts)}`}`}
            onMouseEnter={() => setHovered(i)} onMouseLeave={() => setHovered(null)} onFocus={() => setHovered(i)} onBlur={() => setHovered(null)} />
        </g>)}
      </svg>
      </div>
      {selected && <div role="status" className="pointer-events-none absolute right-0 top-0 rounded-xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-3 text-xs text-gray-700 dark:text-gray-200 shadow-md">
        <p className="font-semibold">{dateLabel(selected.start, period)}{period === "weekly" ? " week of" : ""}</p>
        <p className="mt-1 tabular-nums">Spend: {euro(selected.spend)}</p>
        <p className="tabular-nums">Discounts: {selected.missing_discounts ? `incomplete (${selected.missing_discounts} missing); recorded ${euro(selected.discounts)}` : euro(selected.discounts)}</p>
      </div>}
    </div>
    {incomplete > 0 && <p className="mt-2 text-xs text-amber-700 dark:text-amber-300">{incomplete.toLocaleString()} redemption{incomplete === 1 ? " in this view lacks" : "s in this view lack"} an actual discount amount. Discount lines have gaps for incomplete periods.</p>}
  </section>;
}
