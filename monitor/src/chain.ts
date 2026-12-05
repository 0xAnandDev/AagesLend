/** On-chain reads: market and oracle snapshots, borrower positions, admin and flow events. */
import { erc20Abi, parseAbi, parseAbiItem, type Address, type PublicClient } from "viem";
import { LendingPoolAbi } from "../abis/LendingPoolAbi.ts";
import { ChainlinkOracleAbi, PoolConfiguratorAbi, TimelockControllerAbi } from "../abis/AdminAbis.ts";
import type { AdminEvent, BorrowerSnap, FeedSnap, FlowEvent, MarketSnap } from "./rules.ts";

const aggregatorAbi = parseAbi([
  "function latestRoundData() view returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)",
]);

export interface Addresses {
  pool: Address;
  configurator: Address;
  timelock?: Address;
  oracle: Address;
  startBlock: number;
}

const POOL_ADMIN_EVENTS = new Set([
  "MarketListed",
  "AssetConfigUpdated",
  "InterestRateModelUpdated",
  "OracleUpdated",
  "ReservesWithdrawn",
  "MarketFlagsUpdated",
  "DustThresholdUpdated",
  "DeficitCovered",
]);
const FLOW_EVENTS = new Set(["Supply", "Withdraw", "Borrow", "Repay", "Liquidation", "FlashLoan"]);

export class ChainReader {
  private symbols = new Map<string, string>();
  constructor(private readonly client: PublicClient, readonly a: Addresses) {}

  private async feedAge(feed: Address, heartbeat: number, now: bigint): Promise<FeedSnap> {
    try {
      const [, answer, , updatedAt] = await this.client.readContract({ address: feed, abi: aggregatorAbi, functionName: "latestRoundData" });
      if (answer <= 0n || updatedAt === 0n) return { heartbeat };
      return { heartbeat, ageSec: Number(now > updatedAt ? now - updatedAt : 0n) };
    } catch {
      return { heartbeat };
    }
  }

  async markets(now: bigint): Promise<MarketSnap[]> {
    const views = await this.client.readContract({ address: this.a.pool, abi: LendingPoolAbi, functionName: "getAllMarkets" });
    return Promise.all(
      views.map(async (v): Promise<MarketSnap> => {
        const asset = v.asset as Address;
        let symbol = this.symbols.get(asset);
        if (!symbol) {
          symbol = await this.client.readContract({ address: asset, abi: erc20Abi, functionName: "symbol" }).catch(() => asset.slice(0, 8));
          this.symbols.set(asset, symbol);
        }
        const [primaryCfg, secondaryCfg] = await Promise.all([
          this.client.readContract({ address: this.a.oracle, abi: ChainlinkOracleAbi, functionName: "feeds", args: [asset] }),
          this.client.readContract({ address: this.a.oracle, abi: ChainlinkOracleAbi, functionName: "secondaryFeeds", args: [asset] }),
        ]);
        const primary = await this.feedAge(primaryCfg[0], Number(primaryCfg[1]), now);
        let secondary: MarketSnap["secondary"];
        let deviation: MarketSnap["deviation"];
        if (secondaryCfg[0] !== "0x0000000000000000000000000000000000000000") {
          secondary = { ...(await this.feedAge(secondaryCfg[0], Number(secondaryCfg[1]), now)), maxDeviationBps: Number(secondaryCfg[3]) };
          const [ok, bps] = await this.client.readContract({ address: this.a.oracle, abi: ChainlinkOracleAbi, functionName: "getPriceDeviation", args: [asset] });
          deviation = { ok, bps: Number(bps) };
        }
        return {
          asset,
          symbol,
          decimals: v.decimals,
          utilization: v.utilization,
          price: v.price,
          flags: v.flags,
          deficit: v.deficit,
          primary,
          secondary,
          deviation,
        };
      }),
    );
  }

  async borrowerList(indexerUrl: string, toBlock: bigint): Promise<Address[]> {
    try {
      const res = await fetch(new URL("/borrowers", indexerUrl), { signal: AbortSignal.timeout(3_000) });
      if (res.ok) return ((await res.json()) as { address: Address }[]).map((b) => b.address);
    } catch {
      /* fall back to logs */
    }
    const event = parseAbiItem("event Borrow(address indexed asset, address indexed user, uint256 amount, uint256 scaledAmount)");
    const users = new Set<Address>();
    const step = 50_000n;
    for (let from = BigInt(this.a.startBlock); from <= toBlock; from += step) {
      const to = from + step - 1n > toBlock ? toBlock : from + step - 1n;
      const logs = await this.client.getLogs({ address: this.a.pool, event, fromBlock: from, toBlock: to });
      for (const l of logs) if (l.args.user) users.add(l.args.user);
    }
    return [...users];
  }

  async borrowers(list: Address[]): Promise<BorrowerSnap[]> {
    const data = await Promise.all(
      list.map((u) => this.client.readContract({ address: this.a.pool, abi: LendingPoolAbi, functionName: "getUserAccountData", args: [u] })),
    );
    return list.map((address, i) => ({ address, debtUsd: data[i]!.debtUsd, healthFactor: data[i]!.healthFactor }));
  }

  /** Admin/guardian/timelock events and large-flow candidates in [fromBlock, toBlock]. */
  async events(fromBlock: bigint, toBlock: bigint): Promise<{ admin: AdminEvent[]; flows: FlowEvent[] }> {
    const admin: AdminEvent[] = [];
    const flows: FlowEvent[] = [];
    const sources = [
      { contract: "LendingPool", address: this.a.pool, abi: LendingPoolAbi },
      { contract: "PoolConfigurator", address: this.a.configurator, abi: PoolConfiguratorAbi },
      { contract: "ChainlinkOracle", address: this.a.oracle, abi: ChainlinkOracleAbi },
      ...(this.a.timelock ? [{ contract: "TimelockController", address: this.a.timelock, abi: TimelockControllerAbi }] : []),
    ] as const;
    for (const s of sources) {
      const logs = await this.client.getContractEvents({ address: s.address, abi: s.abi, fromBlock, toBlock });
      for (const l of logs) {
        const name = (l as { eventName: string }).eventName;
        const args = ((l as { args?: Record<string, unknown> }).args ?? {}) as Record<string, unknown>;
        const txHash = l.transactionHash ?? "";
        if (s.contract !== "LendingPool" || POOL_ADMIN_EVENTS.has(name)) {
          admin.push({ contract: s.contract as AdminEvent["contract"], name, args, txHash });
        } else if (FLOW_EVENTS.has(name)) {
          const asset = (args.asset ?? args.debtAsset) as Address;
          const amount = (args.assets ?? args.amount ?? args.debtRepaid) as bigint;
          const account = (args.user ?? args.caller ?? args.payer ?? args.liquidator ?? args.receiver) as Address;
          flows.push({ kind: name as FlowEvent["kind"], asset, amount, account, txHash });
        }
      }
    }
    return { admin, flows };
  }
}
