"use client";

import { useTheme } from "@/components/ThemeProvider";
import Icon from "./Icons";

export default function ThemeToggle() {
  const { theme, toggleTheme } = useTheme();
  return <button type="button" onClick={toggleTheme} aria-label="Toggle dark mode" aria-pressed={theme === "dark"}
    className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full border border-gray-200 bg-white text-gray-600 transition hover:bg-gray-50 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-200 dark:hover:bg-gray-700">
    <Icon name="moon" className="h-5 w-5 dark:hidden" />
    <Icon name="sun" className="hidden h-5 w-5 dark:block" />
  </button>;
}
