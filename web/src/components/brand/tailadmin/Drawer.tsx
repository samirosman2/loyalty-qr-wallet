"use client";

import { useEffect, useRef, type ReactNode } from "react";
import Icon from "./Icons";

export default function Drawer({ open, onClose, title, children, side = "right" }: {
  open: boolean; onClose: () => void; title: string; children: ReactNode; side?: "left" | "right";
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current;
    if (!dialog) return;
    if (open && !dialog.open) dialog.showModal();
    if (!open && dialog.open) dialog.close();
  }, [open]);
  return <dialog ref={ref} onClose={onClose} aria-label={title}
    onClick={(event) => { if (event.target === event.currentTarget) event.currentTarget.close(); }}
    className={`fixed inset-y-0 m-0 h-dvh max-h-none w-[min(100%,480px)] max-w-none overflow-y-auto border-0 bg-white dark:bg-gray-900 p-0 text-gray-900 dark:text-white shadow-xl backdrop:bg-gray-950/50 ${side === "left" ? "left-0 right-auto" : "left-auto right-0"}`}>
    <div className="flex items-center justify-between border-b border-gray-200 dark:border-gray-800 px-6 py-5"><h2 className="text-lg font-semibold">{title}</h2><button type="button" onClick={() => ref.current?.close()} aria-label={`Close ${title}`} className="rounded-lg p-2 text-gray-500 dark:text-gray-400 hover:bg-gray-100 dark:hover:bg-gray-800/60"><Icon name="close" /></button></div>
    <div className="p-6">{children}</div>
  </dialog>;
}
