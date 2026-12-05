/**
 * Pure alert rules. Each takes a snapshot of on-chain state and returns alerts, so they can be unit-tested
 * without a chain. index.ts builds the snapshots; notify.ts delivers the alerts.
 */
export const WAD = 10n ** 18n;
export const FLAG_FROZEN = 1;

export type Severity = "info" | "warning" | "critical";

export interface Alert {
  /** Stable key used to de-duplicate repeats (same key = same ongoing problem). */
  key: string;
  severity: Severity;
  title: string;
  detail: string;
  asset?: `0x${string}`;
}

export interface FeedSnap {
  /** Seconds since the feed last updated; undefined when the read failed. */
  ageSec?: number;
  heartbeat: number;
}

export interface MarketSnap {
  asset: `0x${string}`;
  symbol: string;
  decimals: number;
  utilization: bigint; // 1e18 = 100%
  price: bigint; // 1e18 USD per token, 0 if the oracle reverted
  flags: number;
  deficit: bigint; // token units
  primary: FeedSnap;
  secondary?: FeedSnap & { maxDeviationBps: number };
  /** From oracle.getPriceDeviation: ok=false when either source is unusable. */
  deviation?: { ok: boolean; bps: number };
}

export interface BorrowerSnap {
  address: `0x${string}`;
  debtUsd: bigint; // 1e18
  healthFactor: bigint; // 1e18 = 1.0
}

export interface FlowEvent {
  kind: "Supply" | "Withdraw" | "Borrow" | "Repay" | "Liquidation" | "FlashLoan";
  asset: `0x${string}`;
  amount: bigint; // token units
  account: `0x${string}`;
  txHash: string;
}

export interface AdminEvent {
  contract: "LendingPool" | "PoolConfigurator" | "TimelockController" | "ChainlinkOracle";
  name: string;
  args: Record<string, unknown>;
  txHash: string;
}

export const usd = (wad: bigint) =>
  `$${(Number(wad / 10n ** 14n) / 1e4).toLocaleString("en-US", { maximumFractionDigits: 2 })}`;
export const ratio = (wad: bigint) => (Number(wad / 10n ** 14n) / 1e4).toFixed(4);
const toUsd = (amount: bigint, price: bigint, decimals: number) => (amount * price) / 10n ** BigInt(decimals);

export function checkOracles(markets: MarketSnap[], staleWarnRatio = 0.8): Alert[] {
  const out: Alert[] = [];
  for (const m of markets) {
    for (const [label, f] of [["primary", m.primary], ["secondary", m.secondary]] as const) {
      if (!f) continue;
      const key = `oracle-stale:${m.asset}:${label}`;
      if (f.ageSec === undefined) {
        out.push({ key, severity: "critical", asset: m.asset, title: `${m.symbol} ${label} feed unreadable`, detail: "latestRoundData reverted or returned a bad answer" });
      } else if (f.ageSec > f.heartbeat) {
        out.push({ key, severity: "critical", asset: m.asset, title: `${m.symbol} ${label} feed stale`, detail: `last update ${f.ageSec}s ago, heartbeat ${f.heartbeat}s` });
      } else if (f.ageSec > f.heartbeat * staleWarnRatio) {
        out.push({ key, severity: "warning", asset: m.asset, title: `${m.symbol} ${label} feed close to stale`, detail: `last update ${f.ageSec}s ago, heartbeat ${f.heartbeat}s` });
      }
    }
    if (m.secondary && m.deviation) {
      const key = `oracle-deviation:${m.asset}`;
      const max = m.secondary.maxDeviationBps;
      if (!m.deviation.ok || m.deviation.bps > max) {
        out.push({ key, severity: "critical", asset: m.asset, title: `${m.symbol} price sources disagree`, detail: m.deviation.ok ? `${m.deviation.bps} bps apart (max ${max}); new borrows are blocked on-chain` : "one source is unusable; new borrows are blocked on-chain" });
      } else if (m.deviation.bps * 2 > max) {
        out.push({ key, severity: "warning", asset: m.asset, title: `${m.symbol} price sources drifting`, detail: `${m.deviation.bps} bps apart (max ${max})` });
      }
    }
  }
  return out;
}

export function checkUtilization(markets: MarketSnap[], thresholdBps = 9500): Alert[] {
  const limit = (WAD * BigInt(thresholdBps)) / 10_000n;
  return markets
    .filter((m) => m.utilization > limit)
    .map((m) => ({
      key: `utilization:${m.asset}`,
      severity: m.utilization >= WAD ? "critical" : "warning",
      asset: m.asset,
      title: `${m.symbol} utilization ${(Number(m.utilization / 10n ** 14n) / 100).toFixed(2)}%`,
      detail: `above ${thresholdBps / 100}%: suppliers may not be able to withdraw`,
    }));
}

/** The `top` largest borrowers by debt, with an alert for each one under hfWarn. */
export function checkBorrowers(borrowers: BorrowerSnap[], top = 20, hfWarn = (WAD * 110n) / 100n): { top: BorrowerSnap[]; alerts: Alert[] } {
  const sorted = borrowers.filter((b) => b.debtUsd > 0n).sort((a, b) => (b.debtUsd > a.debtUsd ? 1 : b.debtUsd < a.debtUsd ? -1 : 0)).slice(0, top);
  const alerts = sorted
    .filter((b) => b.healthFactor < hfWarn)
    .map<Alert>((b) => ({
      key: `hf:${b.address}`,
      severity: b.healthFactor < WAD ? "critical" : "warning",
      title: b.healthFactor < WAD ? `Top borrower liquidatable (HF ${ratio(b.healthFactor)})` : `Top borrower HF ${ratio(b.healthFactor)}`,
      detail: `${b.address} owes ${usd(b.debtUsd)}`,
    }));
  return { top: sorted, alerts };
}

export function checkFlows(events: FlowEvent[], markets: MarketSnap[], largeUsd: bigint): Alert[] {
  const byAsset = new Map(markets.map((m) => [m.asset.toLowerCase(), m]));
  const out: Alert[] = [];
  for (const e of events) {
    const m = byAsset.get(e.asset.toLowerCase());
    if (!m || m.price === 0n) continue;
    const value = toUsd(e.amount, m.price, m.decimals);
    if (value >= largeUsd) {
      out.push({ key: `flow:${e.txHash}:${e.kind}:${e.asset}`, severity: "info", asset: m.asset, title: `Large ${e.kind}: ${usd(value)} ${m.symbol}`, detail: `account ${e.account}, tx ${e.txHash}` });
    }
  }
  return out;
}

const CRITICAL_ADMIN = new Set(["RoleGranted", "RoleRevoked", "OracleUpdated", "FeedSet", "SecondaryFeedSet", "SequencerFeedSet", "MinDelayChange", "ReservesWithdrawn", "MarketListed"]);

/** Every admin, guardian or timelock action is alerted; role and oracle changes are critical. */
export function checkAdminEvents(events: AdminEvent[]): Alert[] {
  return events.map((e) => ({
    key: `admin:${e.txHash}:${e.contract}:${e.name}:${JSON.stringify(e.args, (_, v) => (typeof v === "bigint" ? v.toString() : v))}`,
    severity: CRITICAL_ADMIN.has(e.name) || e.name === "CallScheduled" ? "critical" : "warning",
    title: `${e.contract}.${e.name}`,
    detail: `${Object.entries(e.args)
      .map(([k, v]) => `${k}=${typeof v === "bigint" ? v.toString() : String(v)}`)
      .join(", ")} (tx ${e.txHash})`,
  }));
}

export function checkDeficits(markets: MarketSnap[], previous: Map<string, bigint>): Alert[] {
  const out: Alert[] = [];
  for (const m of markets) {
    const before = previous.get(m.asset.toLowerCase()) ?? 0n;
    if (m.deficit > before) {
      out.push({ key: `deficit:${m.asset}:${m.deficit}`, severity: "critical", asset: m.asset, title: `${m.symbol} bad debt deficit grew`, detail: `deficit now ${usd(toUsd(m.deficit, m.price, m.decimals))} (${m.deficit} units)` });
    }
  }
  return out;
}

export interface KeeperState {
  /** borrower => unix second they were first seen with HF < 1 */
  liquidatableSince: Map<string, number>;
}

/** Keeper liveness: a liquidatable top borrower that nobody liquidates for maxLagSec, or a keeper out of gas. */
export function checkKeeper(
  borrowers: BorrowerSnap[],
  state: KeeperState,
  now: number,
  maxLagSec: number,
  keeperBalance?: bigint,
  minBalance?: bigint,
): Alert[] {
  const out: Alert[] = [];
  const underwater = new Set(borrowers.filter((b) => b.debtUsd > 0n && b.healthFactor < WAD).map((b) => b.address.toLowerCase()));
  for (const addr of [...state.liquidatableSince.keys()]) if (!underwater.has(addr)) state.liquidatableSince.delete(addr);
  for (const addr of underwater) {
    const since = state.liquidatableSince.get(addr) ?? now;
    state.liquidatableSince.set(addr, since);
    if (now - since >= maxLagSec) {
      out.push({ key: `keeper-lag:${addr}`, severity: "critical", title: "Keeper not liquidating", detail: `${addr} has been liquidatable for ${now - since}s` });
    }
  }
  if (keeperBalance !== undefined && minBalance !== undefined && keeperBalance < minBalance) {
    out.push({ key: "keeper-balance", severity: "warning", title: "Keeper wallet low on gas", detail: `balance ${keeperBalance} wei` });
  }
  return out;
}

export interface FreezeAction {
  asset: `0x${string}`;
  symbol: string;
  reason: string;
}

/**
 * Which markets the guardian should freeze: a primary feed that is stale or unreadable, sources that disagree
 * past the limit, or a deficit that grew. Already-frozen markets are skipped. Freezing only blocks new supply
 * and borrows; repay, liquidation and debt-free withdrawals stay open, so a false positive costs little.
 */
export function decideFreezes(markets: MarketSnap[], previousDeficits: Map<string, bigint>): FreezeAction[] {
  const out: FreezeAction[] = [];
  for (const m of markets) {
    if (m.flags & FLAG_FROZEN) continue;
    const reasons: string[] = [];
    if (m.primary.ageSec === undefined) reasons.push("primary feed unreadable");
    else if (m.primary.ageSec > m.primary.heartbeat) reasons.push("primary feed stale");
    if (m.secondary && m.deviation && (!m.deviation.ok || m.deviation.bps > m.secondary.maxDeviationBps)) reasons.push("price sources disagree");
    if (m.deficit > (previousDeficits.get(m.asset.toLowerCase()) ?? 0n)) reasons.push("deficit grew");
    if (reasons.length) out.push({ asset: m.asset, symbol: m.symbol, reason: reasons.join(", ") });
  }
  return out;
}
