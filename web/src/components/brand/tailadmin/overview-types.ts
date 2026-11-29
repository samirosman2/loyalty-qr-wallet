export type Period = "daily" | "weekly" | "monthly";
export type SeriesPoint = { start: string; spend: number; discounts: number; missing_discounts: number };
export type Cohort = { month: string; size: number; retained: (number | null)[] };
export type BranchMetric = { id: string; name: string; spend: number; scans: number };
export type OverviewMetrics = {
  series: Record<Period, SeriesPoint[]>;
  cohorts: Cohort[];
  visited_customers: number;
  repeat_customers: number;
  branches: BranchMetric[];
  top_rewards: { title: string; redemptions: number }[];
};

export const euro = (value: number) => new Intl.NumberFormat("de-DE", {
  style: "currency", currency: "EUR", maximumFractionDigits: 2,
}).format(value);
