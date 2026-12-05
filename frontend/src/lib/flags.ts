import type { Action } from "./math";

/** LendingPool market flag bits (LendingPool.FLAG_*). */
export const FLAG_FROZEN = 1;
export const FLAG_SUPPLY_PAUSED = 2;
export const FLAG_BORROW_PAUSED = 4;
export const FLAG_WITHDRAW_PAUSED = 8;

export type MarketStatus = { frozen: boolean; supplyPaused: boolean; borrowPaused: boolean; withdrawPaused: boolean };

export function marketStatus(flags: number): MarketStatus {
  return {
    frozen: (flags & FLAG_FROZEN) !== 0,
    supplyPaused: (flags & FLAG_SUPPLY_PAUSED) !== 0,
    borrowPaused: (flags & FLAG_BORROW_PAUSED) !== 0,
    withdrawPaused: (flags & FLAG_WITHDRAW_PAUSED) !== 0,
  };
}

/** Short label for a market's status, or undefined when everything is open. */
export function statusLabel(flags: number): string | undefined {
  const s = marketStatus(flags);
  if (s.frozen) return "Frozen";
  const paused = [s.supplyPaused && "supply", s.borrowPaused && "borrow", s.withdrawPaused && "withdraw"].filter(Boolean);
  return paused.length ? `Paused: ${paused.join(", ")}` : undefined;
}

/**
 * Why the pool would refuse `action` on a market with these flags, mirroring LendingPool exactly:
 * frozen blocks supply and borrow; each pause blocks its own action; a withdraw is only blocked for collateral
 * that backs debt. Repay is never blocked.
 */
export function blockedReason(
  flags: number,
  action: Action,
  hasDebt: boolean,
  isCollateral: boolean,
): string | undefined {
  const s = marketStatus(flags);
  if (action === "supply" || action === "borrow") {
    if (s.frozen) return "This market is frozen by the guardian. Repay and withdraw still work.";
    if (action === "supply" && s.supplyPaused) return "Supplying is paused on this market.";
    if (action === "borrow" && s.borrowPaused) return "Borrowing is paused on this market.";
  }
  if (action === "withdraw" && s.withdrawPaused && hasDebt && isCollateral) {
    return "Withdrawals of collateral are paused on this market while you have debt. Repay first, or wait.";
  }
  return undefined;
}
