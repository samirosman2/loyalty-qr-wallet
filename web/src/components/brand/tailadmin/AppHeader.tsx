"use client";

import SignOutButton from "@/components/SignOutButton";
import Icon from "./Icons";
import ThemeToggle from "./ThemeToggle";
import { sections, type Section } from "./AppSidebar";

export default function AppHeader({ active, plan, email, collapsed, onToggle, onMobile, onNewBranch, onNewManager }: {
  active: Section; plan: string; email: string; collapsed: boolean; onToggle: () => void; onMobile: () => void; onNewBranch: () => void; onNewManager: () => void;
}) {
  const title = sections.find(([key]) => key === active)?.[1] ?? "Overview";
  return <header className="sticky top-0 z-20 border-b border-gray-200 dark:border-gray-800 bg-white/95 dark:bg-gray-900/95 backdrop-blur">
    <div className="flex min-h-20 items-center gap-3 px-4 sm:px-6 xl:px-8">
      <button type="button" onClick={onToggle} aria-label="Toggle sidebar" aria-expanded={!collapsed} className="hidden rounded-xl border border-gray-200 dark:border-gray-800 p-2.5 text-gray-600 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-800/40 lg:block"><Icon name="menu" /></button>
      <button type="button" onClick={onMobile} aria-label="Open navigation" className="rounded-xl border border-gray-200 dark:border-gray-800 p-2.5 text-gray-600 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-800/40 lg:hidden"><Icon name="menu" /></button>
      <div className="min-w-0 flex-1"><p className="hidden text-xs text-gray-400 sm:block">Brand workspace /</p><p className="truncate text-sm font-semibold text-gray-900 dark:text-white sm:text-base">{title}</p></div>
      <span className="hidden rounded-full bg-gray-100 dark:bg-gray-800 px-3 py-1 text-xs font-semibold capitalize text-gray-700 dark:text-gray-200 sm:inline-flex">{plan} plan</span>
      <button type="button" onClick={onNewBranch} className="brand-primary hidden items-center gap-1 rounded-xl px-3 py-2.5 text-sm font-semibold sm:flex"><Icon name="plus" className="h-4 w-4" /> New Branch</button>
      <button type="button" onClick={onNewManager} className="hidden items-center gap-1 rounded-xl border border-gray-200 dark:border-gray-800 px-3 py-2.5 text-sm font-semibold text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 xl:flex"><Icon name="plus" className="h-4 w-4" /> Add Manager</button>
      <ThemeToggle />
      <details className="relative">
        <summary className="flex cursor-pointer list-none items-center gap-2 rounded-xl p-1.5 hover:bg-gray-50 dark:hover:bg-gray-800/40"><span className="flex h-9 w-9 items-center justify-center rounded-full bg-gray-100 dark:bg-gray-800 text-sm font-semibold text-gray-700 dark:text-gray-200">{(email || "O").slice(0, 1).toUpperCase()}</span><span className="hidden text-sm font-medium text-gray-700 dark:text-gray-200 md:block">Owner</span><span aria-hidden="true" className="text-gray-400">⌄</span></summary>
        <div className="absolute right-0 mt-2 w-56 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-3 shadow-lg"><p className="px-2 text-sm font-semibold text-gray-900 dark:text-white">Brand Owner</p><p className="mb-3 truncate px-2 text-xs text-gray-500 dark:text-gray-400">{email}</p><SignOutButton className="w-full rounded-lg px-2 py-2 text-left text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 disabled:opacity-50" /></div>
      </details>
    </div>
  </header>;
}
