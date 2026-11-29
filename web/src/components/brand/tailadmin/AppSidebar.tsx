"use client";

import Link from "next/link";
import { useEffect } from "react";
import Drawer from "./Drawer";
import Icon from "./Icons";

export const sections = [
  ["overview", "Overview"], ["branches", "Branches"], ["managers", "Shop Managers"],
  ["vouchers", "Voucher Rules"], ["customers", "Customer Analytics"], ["accounting", "Accounting Ledger"],
  ["audit", "Audit Logs"], ["settings", "Brand Settings"],
] as const;
export type Section = typeof sections[number][0];

export default function AppSidebar({ brand, active, onSelect, collapsed, mobileOpen, closeMobile }: {
  brand: { name: string; logo_url: string | null }; active: Section; onSelect: (section: Section) => void;
  collapsed: boolean; mobileOpen: boolean; closeMobile: () => void;
}) {
  useEffect(() => {
    if (!mobileOpen) return;
    const media = window.matchMedia("(min-width: 1024px)");
    function onChange(event: MediaQueryListEvent) { if (event.matches) closeMobile(); }
    media.addEventListener("change", onChange);
    return () => media.removeEventListener("change", onChange);
  }, [mobileOpen, closeMobile]);
  function content(compact: boolean) {
    return <>
      <div className={`flex h-20 items-center gap-3 border-b border-gray-100 ${compact ? "justify-center px-2" : "px-5"}`}>
        <div className="flex h-10 w-10 shrink-0 items-center justify-center overflow-hidden rounded-xl border border-gray-200 bg-white font-bold" style={{ color: "var(--brand-primary)" }}>
          {brand.logo_url ?
            // eslint-disable-next-line @next/next/no-img-element
            <img src={brand.logo_url} alt="" className="h-full w-full object-contain" /> : brand.name.slice(0, 1).toUpperCase()}
        </div>
        {!compact && <div className="min-w-0"><p className="truncate font-semibold text-gray-900">{brand.name}</p><p className="text-xs text-gray-500">Brand workspace</p></div>}
      </div>
      <nav aria-label="Brand dashboard" className="px-3 py-6">
        <p className={`mb-3 text-xs font-semibold tracking-wider text-gray-400 ${compact ? "text-center" : "px-3"}`}>{compact ? "···" : "MENU"}</p>
        <ul className="space-y-1">{sections.map(([key, label]) => <li key={key}><button type="button" title={compact ? label : undefined} aria-current={active === key ? "page" : undefined}
          onClick={() => { onSelect(key); closeMobile(); }} className={`flex w-full items-center gap-3 rounded-xl px-3 py-3 text-left text-sm font-medium transition ${compact ? "justify-center" : ""} ${active === key ? "brand-primary" : "text-gray-600 hover:bg-gray-100 hover:text-gray-900"}`}>
          <Icon name={key} /><span className={compact ? "sr-only" : ""}>{label}</span>
        </button></li>)}</ul>
        <div className={`mt-8 border-t border-gray-100 pt-5 ${compact ? "" : "px-3"}`}>
          <p className={`text-xs font-semibold tracking-wider text-gray-400 ${compact ? "text-center" : ""}`}>{compact ? "···" : "QUICK LINKS"}</p>
          <Link href="/merchant/scan" title={compact ? "Open POS scanner" : undefined} className={`mt-3 flex items-center gap-3 rounded-xl px-3 py-2 text-sm text-gray-600 hover:bg-gray-100 ${compact ? "justify-center" : ""}`}><Icon name="scan" /><span className={compact ? "sr-only" : ""}>Open POS scanner</span></Link>
          <Link href="/merchant/select-brand" title={compact ? "Switch brand" : undefined} className={`flex items-center gap-3 rounded-xl px-3 py-2 text-sm text-gray-600 hover:bg-gray-100 ${compact ? "justify-center" : ""}`}><Icon name="switch" /><span className={compact ? "sr-only" : ""}>Switch brand</span></Link>
        </div>
      </nav>
    </>;
  }
  return <>
    <aside className={`fixed inset-y-0 left-0 z-30 hidden overflow-y-auto border-r border-gray-200 bg-white transition-[width] duration-200 lg:block ${collapsed ? "lg:w-[84px]" : "lg:w-[280px]"}`}>{content(collapsed)}</aside>
    <div className="lg:hidden"><Drawer open={mobileOpen} onClose={closeMobile} title="Navigation" side="left"><div className="-m-6">{content(false)}</div></Drawer></div>
  </>;
}
