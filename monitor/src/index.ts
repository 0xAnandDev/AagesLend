/**
 * AagesLend risk monitor.
 *
 * Every POLL_MS: read every market, both oracle sources, the top borrowers and new contract events, turn them
 * into alerts (rules.ts), deliver them to Telegram/Discord (notify.ts) and, when AUTO_FREEZE allows, freeze a
 * market from the guardian key. Serves GET /health. `--once` runs one tick, prints the alerts as JSON and exits.
 */
import "./env.ts";
import { readFileSync } from "node:fs";
import { createPublicClient, createWalletClient, fallback, http, type Address, type Chain, type PublicClient } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { arbitrumSepolia, foundry } from "viem/chains";
import { PoolConfiguratorAbi } from "../abis/AdminAbis.ts";
import { ChainReader } from "./chain.ts";
import { loadConfig } from "./config.ts";
import { startHealthServer, type HealthState } from "./health.ts";
import { Notifier } from "./notify.ts";
import {
  checkAdminEvents,
  checkBorrowers,
  checkDeficits,
  checkFlows,
  checkKeeper,
  checkOracles,
  checkUtilization,
  decideFreezes,
  type Alert,
  type KeeperState,
} from "./rules.ts";

const cfg = loadConfig();
const CHAINS: Record<string, Chain> = { anvil: foundry, arbitrumSepolia };
const chain = CHAINS[cfg.chain];
if (!chain) throw new Error(`MONITOR_CHAIN must be one of ${Object.keys(CHAINS).join(", ")}`);
const once = process.argv.includes("--once");

const deployment = JSON.parse(readFileSync(new URL(`../../deployments/${chain.id}.json`, import.meta.url), "utf8")) as {
  LendingPool: Address;
  PoolConfigurator: Address;
  TimelockController?: Address;
  ChainlinkOracle: Address;
  startBlock: number;
};

// Multi-RPC: each URL is tried in order; viem ranks them by latency and stability once it has samples.
const transport = fallback(
  cfg.rpcUrls.map((u) => http(u, { batch: true, retryCount: 2, timeout: 10_000 })),
  { rank: cfg.rpcUrls.length > 1 },
);
const client = createPublicClient({ chain, transport }) as PublicClient;
const reader = new ChainReader(client, {
  pool: deployment.LendingPool,
  configurator: deployment.PoolConfigurator,
  timelock: deployment.TimelockController,
  oracle: deployment.ChainlinkOracle,
  startBlock: deployment.startBlock,
});
const guardian =
  cfg.autoFreeze === "on" && cfg.guardianKey
    ? createWalletClient({ account: privateKeyToAccount(cfg.guardianKey), chain, transport })
    : undefined;

const notifier = new Notifier({ telegram: cfg.telegram, discordWebhook: cfg.discordWebhook, cooldownSec: cfg.cooldownSec }, chain.name);
const health: HealthState = { startedAt: Date.now(), ticks: 0, alertsSent: 0, webhookFailures: 0, autoFreeze: cfg.autoFreeze };
const keeperState: KeeperState = { liquidatableSince: new Map() };
let deficits = new Map<string, bigint>();
let lastBlock: bigint | undefined = once ? BigInt(deployment.startBlock) - 1n : undefined;

async function tick(): Promise<Alert[]> {
  const block = await client.getBlock();
  const now = block.timestamp;
  const markets = await reader.markets(now);
  const list = await reader.borrowerList(cfg.indexerUrl, block.number);
  const borrowers = await reader.borrowers(list);
  const fromBlock = lastBlock === undefined ? block.number : lastBlock + 1n;
  const { admin, flows } = fromBlock <= block.number ? await reader.events(fromBlock, block.number) : { admin: [], flows: [] };
  const keeperBalance = cfg.keeperAddress ? await client.getBalance({ address: cfg.keeperAddress }) : undefined;

  const { alerts: hfAlerts } = checkBorrowers(borrowers, cfg.topBorrowers, cfg.hfWarn);
  const alerts = [
    ...checkAdminEvents(admin),
    ...checkOracles(markets, cfg.staleWarnRatio),
    ...checkUtilization(markets, cfg.utilizationBps),
    ...checkDeficits(markets, deficits),
    ...hfAlerts,
    ...checkFlows(flows, markets, cfg.largeFlowUsd),
    ...checkKeeper(borrowers, keeperState, Number(now), cfg.keeperMaxLagSec, keeperBalance, cfg.keeperAddress ? cfg.keeperMinBalance : undefined),
  ];

  if (cfg.autoFreeze !== "off") {
    for (const f of decideFreezes(markets, deficits)) {
      if (cfg.autoFreeze === "dry-run" || !guardian) {
        alerts.push({ key: `freeze-dry:${f.asset}`, severity: "critical", asset: f.asset, title: `Would freeze ${f.symbol} (dry run)`, detail: f.reason });
        continue;
      }
      try {
        const hash = await guardian.writeContract({ address: deployment.PoolConfigurator, abi: PoolConfiguratorAbi, functionName: "guardianFreeze", args: [f.asset] });
        alerts.push({ key: `freeze:${f.asset}`, severity: "critical", asset: f.asset, title: `Froze ${f.symbol}`, detail: `${f.reason} (tx ${hash})` });
      } catch (err) {
        alerts.push({ key: `freeze-failed:${f.asset}`, severity: "critical", asset: f.asset, title: `Auto-freeze of ${f.symbol} FAILED`, detail: `${f.reason}: ${(err as Error).message.split("\n")[0]}` });
      }
    }
  }

  deficits = new Map(markets.map((m) => [m.asset.toLowerCase(), m.deficit]));
  lastBlock = block.number;
  health.lastBlock = block.number;
  return alerts;
}

async function loop() {
  try {
    const alerts = await tick();
    const sent = await notifier.send(alerts);
    health.ticks++;
    health.alertsSent += sent.length;
    health.lastTickAt = Date.now();
    health.lastError = undefined;
    if (once) console.log(JSON.stringify(alerts, (_, v) => (typeof v === "bigint" ? v.toString() : v), 2));
  } catch (err) {
    health.lastError = (err as Error).message.split("\n")[0];
    console.error(`tick failed: ${health.lastError}`);
    if (once) process.exitCode = 1;
  }
  health.webhookFailures = notifier.failures;
}

if (once) {
  await loop();
} else {
  startHealthServer(cfg.healthPort, health, cfg.pollMs);
  console.log(`monitor on ${chain.name}, ${cfg.rpcUrls.length} RPC(s), auto-freeze ${cfg.autoFreeze}, /health on :${cfg.healthPort}`);
  for (;;) {
    await loop();
    await new Promise((r) => setTimeout(r, cfg.pollMs));
  }
}
