"use client";

import { useCallback, useEffect, useRef, useState, type CSSProperties } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import type { Html5Qrcode } from "html5-qrcode";
import SignOutButton from "@/components/SignOutButton";
import BrandMark from "@/components/brand/tailadmin/BrandMark";
import ThemeToggle from "@/components/brand/tailadmin/ThemeToggle";
import type { BrandTheme } from "@/lib/brand";
import { contrastingText } from "@/lib/brand-style";
import { eurAmount } from "@/lib/amount";
import type { Customer, CustomerVoucher, LoyaltyCard, PointTransaction, Reward, Shop } from "@/types/loyalty";

interface CardData {
  card: LoyaltyCard;
  customer: Customer;
  shop: Shop;
  rewards: Reward[];
  transactions: PointTransaction[];
  vouchers: CustomerVoucher[];
}

const SCANNER_ID = "qr-reader";

export default function MerchantScanner({ canAccessDashboard, brand }: { canAccessDashboard: boolean; brand: BrandTheme | null }) {
  const router = useRouter();
  const [manualCode, setManualCode] = useState("");
  const [data, setData] = useState<CardData | null>(null);
  const [shops, setShops] = useState<Shop[]>([]);
  const [shopId, setShopId] = useState("");
  const [scanning, setScanning] = useState(false);
  const [loadingCard, setLoadingCard] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [customPoints, setCustomPoints] = useState("");
  const [purchaseAmount, setPurchaseAmount] = useState("");
  const [billReference, setBillReference] = useState("");
  const [receiptReference, setReceiptReference] = useState("");
  const [discountAmount, setDiscountAmount] = useState("");
  const [redemption, setRedemption] = useState<{ kind: "reward"; reward: Reward } | { kind: "voucher"; voucher: CustomerVoucher } | null>(null);
  const [message, setMessage] = useState<{ kind: "ok" | "error"; text: string } | null>(null);
  const scannerRef = useRef<Html5Qrcode | null>(null);
  const submittingRef = useRef(false);
  const pendingRef = useRef<{ signature: string; key: string } | null>(null);
  const loadedCodeRef = useRef<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    async function loadShops() {
      try {
        const res = await fetch("/api/merchant/shops?mode=scan");
        if (res.status === 401) {
          router.replace("/merchant/login");
          return;
        }
        const json = await res.json();
        if (!res.ok) throw new Error(json.error ?? "Could not load branches.");
        const activeShops: Shop[] = json.shops.filter((shop: Shop) => shop.is_active);
        if (!cancelled) {
          setShops(activeShops);
          setShopId(activeShops[0]?.id ?? "");
        }
      } catch (error) {
        if (!cancelled) setMessage({ kind: "error", text: error instanceof Error ? error.message : "Could not load branches." });
      }
    }
    void loadShops();
    return () => { cancelled = true; };
  }, [router]);

  const loadCard = useCallback(async (code: string, preserveMessage = false) => {
    const trimmed = code.trim();
    if (!trimmed || !shopId) return;
    setLoadingCard(true);
    if (!preserveMessage) setMessage(null);
    try {
      const res = await fetch(`/api/cards/${encodeURIComponent(trimmed)}?shopId=${encodeURIComponent(shopId)}`);
      const json = await res.json();
      if (res.status === 401) {
        router.replace("/merchant/login");
        return;
      }
      if (!res.ok) {
        setData(null);
        setMessage({ kind: "error", text: json.error ?? "Could not load card." });
      } else {
        if (loadedCodeRef.current !== trimmed) {
          setPurchaseAmount(""); setBillReference(""); setCustomPoints(""); setReceiptReference(""); setDiscountAmount(""); setRedemption(null);
        }
        loadedCodeRef.current = trimmed;
        setData(json as CardData);
      }
    } catch {
      setData(null);
      setMessage({ kind: "error", text: "Network error." });
    } finally {
      setLoadingCard(false);
    }
  }, [router, shopId]);

  const stopScanner = useCallback(async () => {
    const scanner = scannerRef.current;
    scannerRef.current = null;
    if (scanner) {
      try {
        if (scanner.isScanning) await scanner.stop();
        scanner.clear();
      } catch {
        // scanner already stopped
      }
    }
    setScanning(false);
  }, []);

  useEffect(() => {
    if (!scanning) return;
    let cancelled = false;
    (async () => {
      const { Html5Qrcode } = await import("html5-qrcode");
      if (cancelled) return;
      const scanner = new Html5Qrcode(SCANNER_ID);
      scannerRef.current = scanner;
      try {
        await scanner.start(
          { facingMode: "environment" },
          { fps: 10, qrbox: { width: 240, height: 240 } },
          (text) => {
            setManualCode(text);
            void stopScanner();
            void loadCard(text);
          },
          () => {}
        );
      } catch {
        scannerRef.current = null;
        setScanning(false);
        setMessage({ kind: "error", text: "Camera unavailable. Enter the card code manually." });
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [scanning, loadCard, stopScanner]);

  useEffect(() => () => void stopScanner(), [stopScanner]);

  async function submit(type: "earn" | "redeem", pointsDelta: number, rewardId?: string) {
    if (!data || submittingRef.current || (type === "redeem" && (!receiptReference.trim() || eurAmount(discountAmount) === null))) return;
    const amount = purchaseAmount.trim().replace(",", ".");
    const bill = billReference.trim();
    const payload = {
      cardCode: data.card.card_code, shopId, type, pointsDelta, rewardId,
      ...(type === "earn" ? { purchaseAmount: amount, billReference: bill } : {}),
      ...(type === "redeem" ? { receiptReference: receiptReference.trim(), discountAmountEur: eurAmount(discountAmount) } : {}),
    };
    const signature = JSON.stringify(payload);
    if (pendingRef.current?.signature !== signature) pendingRef.current = { signature, key: crypto.randomUUID() };
    submittingRef.current = true;
    setSubmitting(true);
    setMessage(null);
    try {
      const res = await fetch("/api/transactions", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...payload,
          idempotencyKey: pendingRef.current.key,
        }),
      });
      if (res.status === 401) {
        router.replace("/merchant/login");
        return;
      }
      const json = await res.json();
      if (res.ok && (json.status === "success" || json.status === "duplicate")) {
        pendingRef.current = null;
        const issued = Array.isArray(json.issued_vouchers) ? json.issued_vouchers.length : 0;
        setMessage({
          kind: "ok",
          text: type === "earn" ? `Purchase recorded: ${pointsDelta} point(s).${issued ? ` ${issued} voucher${issued === 1 ? "" : "s"} issued!` : ""}` : "Reward redeemed.",
        });
        if (type === "earn") { setPurchaseAmount(""); setBillReference(""); setCustomPoints(""); }
        else { setReceiptReference(""); setDiscountAmount(""); setRedemption(null); }
      } else {
        if (res.status < 500) pendingRef.current = null;
        setMessage({ kind: "error", text: describeError(json.status, json.error) });
      }
      await loadCard(data.card.card_code, true);
    } catch {
      setMessage({ kind: "error", text: "Network error. Check the balance before retrying." });
    } finally {
      submittingRef.current = false;
      setSubmitting(false);
    }
  }

  async function redeemVoucher(voucherId: string) {
    if (!data || submittingRef.current || !receiptReference.trim() || eurAmount(discountAmount) === null) return;
    submittingRef.current = true;
    setSubmitting(true);
    setMessage(null);
    try {
      const response = await fetch("/api/vouchers/redeem", {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ cardCode: data.card.card_code, shopId, voucherId, receiptReference: receiptReference.trim(), discountAmountEur: eurAmount(discountAmount) }),
      });
      if (response.status === 401) { router.replace("/merchant/login"); return; }
      const result = await response.json();
      setMessage(response.ok ? { kind: "ok", text: "Voucher redeemed." } :
        { kind: "error", text: describeError(result.status, result.error) });
      if (response.ok && result.status === "success") { setReceiptReference(""); setDiscountAmount(""); setRedemption(null); }
      await loadCard(data.card.card_code, true);
    } catch {
      setMessage({ kind: "error", text: "Network error. Reload the card to check voucher status before retrying." });
    } finally { submittingRef.current = false; setSubmitting(false); }
  }

  const customValue = Number(customPoints);
  const customValid = Number.isInteger(customValue) && customValue > 0;
  const normalizedAmount = purchaseAmount.trim().replace(",", ".");
  const purchaseValid = /^(?:0|[1-9]\d{0,7})(?:\.\d{1,2})?$/.test(normalizedAmount) &&
    Number(normalizedAmount) > 0 && !!billReference.trim() && billReference.trim().length <= 200;
  const active = data?.card.status === "active";
  const btn = "rounded-xl border border-gray-300 dark:border-gray-700 px-4 py-3 text-base font-semibold transition hover:opacity-90 disabled:cursor-not-allowed disabled:opacity-50";
  const primaryColor = brand?.primary_color ?? "#111827";
  const secondaryColor = brand?.secondary_color ?? "#2563eb";
  const theme = {
    "--brand-primary": primaryColor, "--brand-secondary": secondaryColor,
    "--brand-primary-contrast": contrastingText(primaryColor), "--brand-secondary-contrast": contrastingText(secondaryColor),
  } as CSSProperties;
  const brandName = brand?.name ?? "Loyalty";

  return (
    <main className="brand-shell min-h-dvh bg-gray-50 dark:bg-gray-950 px-4 py-6" style={theme}>
      <div className="mx-auto w-full max-w-md space-y-5">
      <header className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
        <div className="flex items-start justify-between gap-3">
          <div className="flex min-w-0 items-center gap-3">
            <BrandMark name={brandName} logoUrl={brand?.logo_url ?? null} className="h-12 w-12" />
            <div className="min-w-0"><p className="truncate font-semibold text-gray-900 dark:text-white">{brandName}</p><h1 className="text-sm text-gray-500 dark:text-gray-400">Scan loyalty card</h1></div>
          </div>
          <div className="flex flex-wrap justify-end gap-2">
        <ThemeToggle />
        {canAccessDashboard && <Link href="/merchant/dashboard" className="brand-primary rounded-xl border border-gray-300 dark:border-gray-700 px-3 py-2 text-sm font-medium">
          Dashboard
        </Link>}
        <SignOutButton beforeSignOut={stopScanner} className="rounded-xl border border-gray-200 dark:border-gray-800 px-3 py-2 text-sm font-medium text-gray-700 dark:text-gray-200 hover:bg-gray-50 dark:hover:bg-gray-800/40 disabled:opacity-50" />
          </div>
        </div>
        <div className="mt-4">
        {canAccessDashboard ? <label htmlFor="active-branch" className="block text-sm font-medium text-zinc-700 dark:text-gray-200">Active branch</label> :
          <p className="block text-sm font-medium text-zinc-700 dark:text-gray-200">Active branch</p>}
        {canAccessDashboard ? <select id="active-branch" value={shopId} disabled={scanning || loadingCard || submitting || shops.length === 0}
          onChange={(event) => { setShopId(event.target.value); setData(null); setMessage(null); setReceiptReference(""); setDiscountAmount(""); setRedemption(null); loadedCodeRef.current = null; }}
          className="mt-2 w-full rounded-xl border border-gray-200 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100">
          {shops.length === 0 && <option value="">No active branches available</option>}
          {shops.map((shop) => <option key={shop.id} value={shop.id}>{shop.name}</option>)}
        </select> : <p className="mt-2 inline-flex rounded-full bg-gray-100 dark:bg-gray-800 px-3 py-1 text-sm font-medium text-gray-700 dark:text-gray-200">{shops.find((shop) => shop.id === shopId)?.name ?? "No active assigned branch"}</p>}
        </div>
      </header>

      <section className="space-y-3 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
        <div id={SCANNER_ID} className={scanning ? "overflow-hidden rounded-xl" : "hidden"} />
        <button
          type="button"
          disabled={!shopId || loadingCard || submitting}
          onClick={() => (scanning ? void stopScanner() : setScanning(true))}
          className={`${btn} brand-primary w-full`}
        >
          {scanning ? "Stop camera" : "Scan with camera"}
        </button>
        <form
          onSubmit={(e) => {
            e.preventDefault();
            void loadCard(manualCode);
          }}
          className="flex gap-2"
        >
          <input
            value={manualCode}
            onChange={(e) => setManualCode(e.target.value)}
            placeholder="LC-XXXXXXXXXX"
            autoCapitalize="characters"
            autoCorrect="off"
            aria-label="Card code"
            className="min-w-0 flex-1 rounded-xl border border-gray-200 bg-white px-4 py-3 font-mono text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100"
          />
          <button type="submit" disabled={loadingCard || submitting || !shopId || !manualCode.trim()} className={`${btn} brand-secondary`}>
            {loadingCard ? "…" : "Load Card"}
          </button>
        </form>
      </section>

      {message && (
        <p
          role="status"
          className={`rounded-xl px-4 py-3 text-sm ${
            message.kind === "ok" ? "bg-emerald-50 dark:bg-emerald-950/40 text-emerald-800 dark:text-emerald-300" : "bg-red-50 dark:bg-red-950/40 text-red-700 dark:text-red-300"
          }`}
        >
          {message.text}
        </p>
      )}

      {data && (
        <>
          <section className="rounded-2xl border-2 bg-white dark:bg-gray-900 p-5 shadow-xs ring-1 ring-gray-300" style={{ borderColor: primaryColor }}>
            <p className="text-sm text-gray-500 dark:text-gray-400">{data.shop.name}</p>
            <p className="text-xl font-semibold text-gray-900 dark:text-white">{data.customer.full_name}</p>
            <p className="mt-3 text-4xl font-bold tabular-nums text-gray-900 dark:text-white">
              {data.card.points_balance} <span className="text-base font-normal text-gray-500 dark:text-gray-400">points</span>
            </p>
            {!active && (
              <p className="mt-2 text-sm font-medium capitalize text-amber-700 dark:text-amber-300">Card is {data.card.status}</p>
            )}
          </section>

          <section className="space-y-3 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
            <h2 className="font-semibold text-zinc-900 dark:text-white">Add points</h2>
            <label className="block text-sm font-medium text-zinc-700 dark:text-gray-200">Purchase amount (EUR)
              <input type="text" inputMode="decimal" disabled={submitting || loadingCard} value={purchaseAmount} onChange={(e) => setPurchaseAmount(e.target.value)}
                placeholder="0.00" className="mt-1 w-full rounded-xl border border-zinc-300 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100" />
            </label>
            <label className="block text-sm font-medium text-zinc-700 dark:text-gray-200">Bill reference
              <input type="text" maxLength={200} disabled={submitting || loadingCard} value={billReference} onChange={(e) => setBillReference(e.target.value)}
                placeholder="Receipt number" className="mt-1 w-full rounded-xl border border-zinc-300 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100" />
            </label>
            <button
              type="button"
              disabled={submitting || loadingCard || !active || !purchaseValid}
              onClick={() => void submit("earn", 1)}
              className={`${btn} brand-primary w-full`}
            >
              +1 Point
            </button>
            <div className="flex gap-2">
              <input
                type="number"
                disabled={submitting || loadingCard}
                inputMode="numeric"
                min={1}
                step={1}
                value={customPoints}
                onChange={(e) => setCustomPoints(e.target.value)}
                placeholder="Custom points"
                aria-label="Custom points"
                className="min-w-0 flex-1 rounded-xl border border-gray-200 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100"
              />
              <button
                type="button"
                disabled={submitting || loadingCard || !active || !customValid || !purchaseValid}
                onClick={() => void submit("earn", customValue)}
                className={`${btn} brand-primary`}
              >
                Add
              </button>
            </div>
          </section>

          <section className="space-y-3 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
            <h2 className="font-semibold text-zinc-900 dark:text-white">Available vouchers</h2>
            {data.vouchers.length === 0 && <p className="text-sm text-zinc-500 dark:text-gray-400">No active vouchers.</p>}
            {data.vouchers.map((voucher) => (
              <div key={voucher.id} className="flex items-center justify-between gap-3">
                <div><p className="font-medium">{voucher.discount_type === "percent" ? `${voucher.discount_value}%` : `€${Number(voucher.discount_value).toFixed(2)}`} discount</p>
                  <p className="text-xs text-zinc-500 dark:text-gray-400">Expires {new Date(voucher.expires_at).toLocaleDateString()}</p></div>
                <button disabled={submitting || loadingCard || !active} onClick={() => { setReceiptReference(""); setDiscountAmount(""); setRedemption({ kind: "voucher", voucher }); }}
                  className={`${btn} brand-secondary shrink-0`}>Redeem</button>
              </div>
            ))}
            {redemption?.kind === "voucher" && <RedemptionConfirmation label={redemption.voucher.discount_type === "percent" ? `${redemption.voucher.discount_value}% discount voucher` : `€${Number(redemption.voucher.discount_value).toFixed(2)} discount voucher`} receipt={receiptReference} setReceipt={setReceiptReference} discount={discountAmount} setDiscount={setDiscountAmount}
              busy={submitting || loadingCard} unavailable={!active} onCancel={() => { setReceiptReference(""); setDiscountAmount(""); setRedemption(null); }}
              onConfirm={() => void redeemVoucher(redemption.voucher.id)} />}
          </section>

          <section className="space-y-3 rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
            <h2 className="font-semibold text-zinc-900 dark:text-white">Rewards</h2>
            {data.rewards.length === 0 && <p className="text-sm text-zinc-500 dark:text-gray-400">No active rewards.</p>}
            {data.rewards.map((reward) => {
              const canRedeem = data.card.points_balance >= reward.points_required;
              return (
                <div key={reward.id} className="flex items-center justify-between gap-3">
                  <div className="min-w-0">
                    <p className="truncate font-medium text-zinc-900 dark:text-white">{reward.title}</p>
                    <p className="text-sm text-zinc-500 dark:text-gray-400">{reward.points_required} pts</p>
                  </div>
                  <button
                    type="button"
                    disabled={submitting || loadingCard || !active || !canRedeem}
                    onClick={() => { setReceiptReference(""); setDiscountAmount(""); setRedemption({ kind: "reward", reward }); }}
                    className={`${btn} brand-secondary shrink-0`}
                  >
                    Redeem
                  </button>
                </div>
              );
            })}
            {redemption?.kind === "reward" && <RedemptionConfirmation label={redemption.reward.title} receipt={receiptReference} setReceipt={setReceiptReference} discount={discountAmount} setDiscount={setDiscountAmount}
              busy={submitting || loadingCard} unavailable={!active || data.card.points_balance < redemption.reward.points_required}
              onCancel={() => { setReceiptReference(""); setDiscountAmount(""); setRedemption(null); }}
              onConfirm={() => void submit("redeem", -redemption.reward.points_required, redemption.reward.id)} />}
          </section>

          <section className="rounded-2xl border border-gray-200 dark:border-gray-800 bg-white dark:bg-gray-900 p-4 shadow-xs">
            <h2 className="mb-3 font-semibold text-zinc-900 dark:text-white">Recent activity</h2>
            {data.transactions.length === 0 ? (
              <p className="text-sm text-zinc-500 dark:text-gray-400">No transactions yet.</p>
            ) : (
              <ul className="divide-y divide-zinc-100 dark:divide-gray-800">
                {data.transactions.map((t) => (
                  <li key={t.id} className="flex items-center justify-between py-2 text-sm">
                    <div>
                      <p className="font-medium capitalize text-zinc-900 dark:text-white">{t.type}</p>
                      <p className="text-xs text-zinc-500 dark:text-gray-400">{new Date(t.created_at).toLocaleString()}</p>
                    </div>
                    <span className={`font-semibold tabular-nums ${t.points_delta >= 0 ? "text-emerald-600 dark:text-emerald-400" : "text-red-600 dark:text-red-400"}`}>
                      {t.points_delta > 0 ? "+" : ""}
                      {t.points_delta}
                    </span>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </>
      )}
      </div>
    </main>
  );
}

function RedemptionConfirmation({ label, receipt, setReceipt, discount, setDiscount, busy, unavailable = false, onCancel, onConfirm }: {
  label: string; receipt: string; setReceipt: (value: string) => void; discount: string; setDiscount: (value: string) => void; busy: boolean; unavailable?: boolean; onCancel: () => void; onConfirm: () => void;
}) {
  const valid = receipt.trim().length > 0;
  return <div className="space-y-3 rounded-xl border border-gray-200 dark:border-gray-800 bg-gray-50 dark:bg-gray-800/60 p-4">
    <p className="text-sm font-semibold text-gray-900 dark:text-white">Redeem: {label}</p>
    <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Bill / Receipt Reference *
      <input value={receipt} onChange={(event) => setReceipt(event.target.value)} maxLength={200} disabled={busy}
        placeholder="e.g. Receipt #1042 or POS-8841" required aria-invalid={!valid} aria-describedby={!valid ? "redemption-receipt-help" : undefined}
        className="mt-1 w-full rounded-xl border border-gray-300 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100" />
    </label>
    {!valid && <p id="redemption-receipt-help" className="text-sm text-red-700 dark:text-red-300">Bill / receipt reference is required to redeem a reward.</p>}
    <label className="block text-sm font-medium text-gray-700 dark:text-gray-200">Actual discount applied (EUR) *
      <input value={discount} onChange={(event) => setDiscount(event.target.value)} inputMode="decimal" disabled={busy}
        placeholder="0.00" required aria-invalid={discount !== "" && eurAmount(discount) === null}
        className="mt-1 w-full rounded-xl border border-gray-300 bg-white px-4 py-3 text-base text-gray-900 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-100" />
    </label>
    <p className="text-xs text-gray-500 dark:text-gray-400">Enter the actual amount deducted at checkout, not a percentage. Enter 0 if no discount was applied.</p>
    {discount !== "" && eurAmount(discount) === null && <p className="text-sm text-red-700 dark:text-red-300">Enter a non-negative EUR amount with up to two decimals.</p>}
    <div className="flex gap-2">
      <button type="button" disabled={busy || unavailable || !valid || eurAmount(discount) === null} onClick={onConfirm} className="brand-secondary flex-1 rounded-xl border border-gray-300 dark:border-gray-700 px-4 py-3 text-sm font-semibold disabled:opacity-50">Confirm Redeem</button>
      <button type="button" disabled={busy} onClick={onCancel} className="rounded-xl border border-gray-300 dark:border-gray-700 bg-white dark:bg-gray-900 px-4 py-3 text-sm font-semibold text-gray-700 dark:text-gray-200 disabled:opacity-50">Cancel</button>
    </div>
  </div>;
}

function describeError(status?: string, fallback?: string) {
  switch (status) {
    case "insufficient_points":
      return "Not enough points for this action.";
    case "card_not_active":
      return "This card is not active.";
    case "card_not_found":
      return "Card not found.";
    case "invalid_reward":
      return "This reward is no longer available at this brand or its cost has changed.";
    case "idempotency_conflict":
      return "This transaction key was already used for a different action.";
    case "forbidden":
      return "You cannot manage this branch.";
    case "branch_not_active":
      return "This branch is not active.";
    case "duplicate_bill_reference":
      return "This receipt was already recorded at this branch.";
    case "receipt_reference_required":
      return "Bill / receipt reference is required to redeem a reward.";
    case "invalid_discount_amount":
      return "Enter the actual discount amount in EUR.";
    case "purchase_details_required":
    case "invalid_purchase_amount":
      return "Enter a valid purchase amount and bill reference.";
    case "voucher_not_active":
      return "This voucher has already been redeemed or is no longer active.";
    case "voucher_expired":
      return "This voucher has expired.";
    case "voucher_not_found":
      return "Voucher not found for this card.";
    default:
      return fallback ?? "Transaction failed.";
  }
}
