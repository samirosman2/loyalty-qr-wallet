export function eurAmount(value: unknown): string | null {
  const text = typeof value === "string" ? value.trim().replace(",", ".") :
    typeof value === "number" && Number.isFinite(value) ? String(value) : "";
  return /^(?:0|[1-9]\d{0,7})(?:\.\d{1,2})?$/.test(text) ? text : null;
}
