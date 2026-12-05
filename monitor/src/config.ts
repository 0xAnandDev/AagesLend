/** Environment parsing. Every value has a safe default so `npm start` works against a local Anvil deploy. */
import { parseEther } from "viem";

const num = (name: string, def: number) => {
  const v = process.env[name];
  if (v === undefined || v === "") return def;
  const n = Number(v);
  if (!Number.isFinite(n)) throw new Error(`${name} must be a number`);
  return n;
};
const str = (name: string) => (process.env[name] ? process.env[name] : undefined);

export type AutoFreezeMode = "off" | "dry-run" | "on";

export function loadConfig() {
  const chain = process.env.MONITOR_CHAIN ?? "anvil";
  const rpcUrls = (process.env.MONITOR_RPC_URLS ?? (chain === "anvil" ? "http://127.0.0.1:8545" : ""))
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  if (rpcUrls.length === 0) throw new Error("Set MONITOR_RPC_URLS (comma-separated, two providers recommended)");
  const autoFreeze = (process.env.AUTO_FREEZE ?? "dry-run") as AutoFreezeMode;
  if (!["off", "dry-run", "on"].includes(autoFreeze)) throw new Error("AUTO_FREEZE must be off, dry-run or on");
  const guardianKey = str("GUARDIAN_PRIVATE_KEY") as `0x${string}` | undefined;
  if (autoFreeze === "on" && !guardianKey) throw new Error("AUTO_FREEZE=on needs GUARDIAN_PRIVATE_KEY");
  const tgToken = str("TELEGRAM_BOT_TOKEN");
  const tgChat = str("TELEGRAM_CHAT_ID");
  return {
    chain,
    rpcUrls,
    indexerUrl: process.env.INDEXER_URL ?? "http://localhost:42069",
    pollMs: num("POLL_MS", 15_000),
    healthPort: num("HEALTH_PORT", 8787),
    telegram: tgToken && tgChat ? { token: tgToken, chatId: tgChat } : undefined,
    discordWebhook: str("DISCORD_WEBHOOK_URL"),
    cooldownSec: num("ALERT_COOLDOWN_SEC", 900),
    utilizationBps: num("UTILIZATION_ALERT_BPS", 9500),
    hfWarn: parseEther(String(num("HF_WARN", 1.1))),
    topBorrowers: num("TOP_BORROWERS", 20),
    largeFlowUsd: parseEther(String(num("LARGE_FLOW_USD", 250_000))),
    staleWarnRatio: num("STALE_WARN_RATIO", 0.8),
    keeperAddress: str("KEEPER_ADDRESS") as `0x${string}` | undefined,
    keeperMaxLagSec: num("KEEPER_MAX_LAG_SEC", 300),
    keeperMinBalance: parseEther(String(num("KEEPER_MIN_BALANCE_ETH", 0.01))),
    autoFreeze,
    guardianKey,
  };
}

export type Config = ReturnType<typeof loadConfig>;
