import { readFileSync } from "node:fs";
import { createConfig } from "ponder";
import { LendingPoolAbi } from "./abis/LendingPoolAbi";

/**
 * Indexes LendingPool events on one chain, picked by PONDER_CHAIN ("anvil" or "arbitrumSepolia").
 * Addresses and the start block come from ../deployments/<chainId>.json written by the deploy script.
 */
/** Comma-separated URLs give multi-RPC fallback: Ponder retries the next provider when one fails. */
const rpcList = (value: string | undefined, fallback: string) => {
  const urls = (value ?? fallback).split(",").map((u) => u.trim()).filter(Boolean);
  return urls.length === 1 ? urls[0]! : urls;
};

const CHAINS = {
  anvil: { id: 31337, rpc: rpcList(process.env.PONDER_RPC_URL_31337, "http://127.0.0.1:8545") },
  arbitrumSepolia: {
    id: 421614,
    rpc: rpcList(process.env.PONDER_RPC_URL_421614, "https://sepolia-rollup.arbitrum.io/rpc"),
  },
} as const;

type ChainName = keyof typeof CHAINS;
const chainName = (process.env.PONDER_CHAIN ?? "anvil") as ChainName;
if (!(chainName in CHAINS)) throw new Error(`PONDER_CHAIN must be one of: ${Object.keys(CHAINS).join(", ")}`);
const chain = CHAINS[chainName];

const deployment = JSON.parse(
  readFileSync(new URL(`../deployments/${chain.id}.json`, import.meta.url), "utf8"),
) as { LendingPool: `0x${string}`; startBlock: number };

/**
 * Storage: Postgres when DATABASE_URL is set (production: survives restarts and redeploys, supports
 * zero-downtime schema swaps with --schema), otherwise embedded PGlite under .ponder/ for local dev.
 */
const database = process.env.DATABASE_URL
  ? {
      kind: "postgres" as const,
      connectionString: process.env.DATABASE_URL,
      poolConfig: { max: Number(process.env.DATABASE_POOL_MAX ?? 30), ssl: process.env.DATABASE_SSL === "true" },
    }
  : { kind: "pglite" as const };

export default createConfig({
  database,
  chains: {
    [chainName]: {
      id: chain.id,
      rpc: chain.rpc,
      // Anvil mines on demand; poll quickly so the UI feels live.
      ...(chain.id === 31337 ? { pollingInterval: 1_000, disableCache: true } : {}),
    },
  } as Record<ChainName, { id: number; rpc: string | string[] }>,
  contracts: {
    LendingPool: {
      abi: LendingPoolAbi,
      chain: chainName,
      address: deployment.LendingPool,
      startBlock: deployment.startBlock,
    },
  },
});
