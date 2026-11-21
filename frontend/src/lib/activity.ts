import type { Address, PublicClient } from "viem";
import { parseEventLogs } from "viem";
import { lendingPoolAbi } from "../contracts/abis";

export type ActivityKind =
  | "supply"
  | "withdraw"
  | "borrow"
  | "repay"
  | "liquidation"
  | "collateral"
  | "badDebt"
  | "flashLoan";

/** One pool event, in the same shape the indexer's GET /activity returns. */
export type ActivityItem = {
  id: string;
  kind: ActivityKind;
  user: string;
  asset: string;
  amount: string;
  counterparty?: string | null;
  txHash: string;
  blockNumber: string;
  timestamp: string;
};

export type ActivitySource = "indexer" | "rpc";

/** Newest-first pool events from the Ponder indexer. */
export async function fetchFromIndexer(
  indexerUrl: string,
  chainId: number,
  user: Address | undefined,
  limit = 50,
): Promise<ActivityItem[]> {
  const url = new URL("/activity", indexerUrl);
  url.searchParams.set("chainId", String(chainId));
  url.searchParams.set("limit", String(limit));
  if (user) url.searchParams.set("user", user);
  const res = await fetch(url);
  if (!res.ok) throw new Error(`Indexer returned ${res.status}`);
  return (await res.json()) as ActivityItem[];
}

const EVENT_NAMES = [
  "Supply",
  "Withdraw",
  "Borrow",
  "Repay",
  "CollateralToggled",
  "Liquidation",
  "BadDebtWrittenOff",
  "FlashLoan",
] as const;

type PoolLog = ReturnType<typeof parseEventLogs<typeof lendingPoolAbi, true, (typeof EVENT_NAMES)[number]>>[number];

/** Map a decoded pool log to an activity row, exactly as the indexer's handlers do. */
export function toActivityItem(log: PoolLog): ActivityItem | undefined {
  const base = {
    id: `${log.transactionHash}-${log.logIndex}`,
    txHash: log.transactionHash as string,
    blockNumber: String(log.blockNumber),
    timestamp: "0",
    counterparty: null as string | null,
  };
  switch (log.eventName) {
    case "Supply": {
      const a = log.args;
      return {
        ...base,
        kind: "supply",
        user: a.onBehalfOf,
        asset: a.asset,
        amount: String(a.assets),
        counterparty: a.caller !== a.onBehalfOf ? a.caller : null,
      };
    }
    case "Withdraw":
      return { ...base, kind: "withdraw", user: log.args.user, asset: log.args.asset, amount: String(log.args.assets) };
    case "Borrow":
      return { ...base, kind: "borrow", user: log.args.user, asset: log.args.asset, amount: String(log.args.amount) };
    case "Repay": {
      const a = log.args;
      return {
        ...base,
        kind: "repay",
        user: a.onBehalfOf,
        asset: a.asset,
        amount: String(a.amount),
        counterparty: a.payer !== a.onBehalfOf ? a.payer : null,
      };
    }
    case "CollateralToggled":
      return { ...base, kind: "collateral", user: log.args.user, asset: log.args.asset, amount: log.args.enabled ? "1" : "0" };
    case "Liquidation": {
      const a = log.args;
      return {
        ...base,
        kind: "liquidation",
        user: a.borrower,
        asset: a.debtAsset,
        amount: String(a.debtRepaid),
        counterparty: a.liquidator,
      };
    }
    case "BadDebtWrittenOff":
      return { ...base, kind: "badDebt", user: log.args.borrower, asset: log.args.asset, amount: String(log.args.amount) };
    case "FlashLoan": {
      const a = log.args;
      return { ...base, kind: "flashLoan", user: a.initiator, asset: a.asset, amount: String(a.amount), counterparty: a.receiver };
    }
  }
}

const FIRST_WINDOW = 50_000n;
const MAX_WINDOWS = 12;

/**
 * Fallback when no indexer is configured or reachable: read recent pool events straight from the RPC.
 * Walks back from the head in block windows (halving the window if the RPC rejects the range) until it has
 * `limit` rows, reaches the deploy block, or has scanned MAX_WINDOWS windows. Slower than the indexer and
 * limited to recent history, which the UI says.
 */
export async function fetchFromRpc(
  client: PublicClient,
  pool: Address,
  startBlock: bigint,
  user: Address | undefined,
  limit = 50,
): Promise<ActivityItem[]> {
  const items: ActivityItem[] = [];
  let to = await client.getBlockNumber({ cacheTime: 0 }); // viem caches the head for a few seconds by default
  let window = FIRST_WINDOW;
  for (let i = 0; i < MAX_WINDOWS && to >= startBlock && items.length < limit; i++) {
    const from = to - window + 1n > startBlock ? to - window + 1n : startBlock;
    let logs;
    try {
      logs = await client.getLogs({ address: pool, fromBlock: from, toBlock: to });
    } catch (err) {
      if (window <= 1_000n) throw err;
      window /= 2n; // range too large for this RPC; retry the same head with a smaller window
      i--;
      continue;
    }
    const parsed = parseEventLogs({ abi: lendingPoolAbi, logs, eventName: [...EVENT_NAMES] });
    for (const log of parsed.reverse()) {
      const item = toActivityItem(log as PoolLog);
      if (!item) continue;
      if (user && item.user.toLowerCase() !== user.toLowerCase()) continue;
      items.push(item);
    }
    to = from - 1n;
  }

  const rows = items.slice(0, limit);
  const blocks = [...new Set(rows.map((r) => r.blockNumber))];
  const times = new Map<string, bigint>();
  await Promise.all(
    blocks.map(async (b) => {
      const block = await client.getBlock({ blockNumber: BigInt(b) });
      times.set(b, block.timestamp);
    }),
  );
  return rows.map((r) => ({ ...r, timestamp: String(times.get(r.blockNumber) ?? 0n) }));
}

