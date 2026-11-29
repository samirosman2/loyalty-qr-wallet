"use client";

import { useState } from "react";

export default function BrandMark({ name, logoUrl, className = "" }: { name: string; logoUrl: string | null; className?: string }) {
  const [failedUrl, setFailedUrl] = useState<string | null>(null);
  const showLogo = logoUrl && logoUrl !== failedUrl;
  return <span className={`flex shrink-0 items-center justify-center overflow-hidden rounded-xl border border-gray-200 ${showLogo ? "bg-white" : "brand-primary"} ${className}`}>
    {showLogo ?
      // eslint-disable-next-line @next/next/no-img-element
      <img src={logoUrl} alt={`${name} logo`} onError={() => setFailedUrl(logoUrl)} className="h-full w-full object-contain" /> :
      <span aria-label={`${name} logo`} className="text-lg font-bold">{name.slice(0, 1).toUpperCase()}</span>}
  </span>;
}
