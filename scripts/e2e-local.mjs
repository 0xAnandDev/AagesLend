#!/usr/bin/env node
// One-command local verification of the whole stack on a fresh Anvil chain:
//   anvil -> deploy -> VerifyDeployment -> pause drill (simulated) -> export ABIs -> Ponder indexer (+ /healthz)
//   -> Playwright UI test -> protocol e2e suite (incl. keeper bot, guardian freeze, timelock) -> monitor tick
// Usage (repo root): npm run e2e:local            (add --no-ui to skip the Playwright browser test)
// Needs: Foundry (anvil, forge) on PATH, `npm install` done in frontend/, indexer/, keeper/ and monitor/,
//        and `npx playwright install chromium` once for the UI test.
// Extra forge flags can be passed with FORGE_ARGS (e.g. FORGE_ARGS="--offline").
import { spawn, spawnSync } from "node:child_process";
import { rmSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const RPC = "http://127.0.0.1:8545";
const INDEXER = "http://127.0.0.1:42069";
const ANVIL_KEY_0 = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";
const win = process.platform === "win32";
const skipUi = process.argv.includes("--no-ui");
const children = [];

const step = (msg) => console.log(`\n\x1b[36m==> ${msg}\x1b[0m`);

function run(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { stdio: "inherit", shell: win, ...opts, env: { ...process.env, ...opts.env } });
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(" ")} exited with ${r.status}`);
}

function start(cmd, args, opts = {}) {
  // detached on POSIX = own process group, so stopAll can kill npm *and* what it started (ponder, vite).
  const child = spawn(cmd, args, {
    stdio: ["ignore", "pipe", "pipe"],
    shell: win,
    detached: !win,
    ...opts,
    env: { ...process.env, ...opts.env },
  });
  const tag = `[${cmd === "npm" ? args[args.length - 1] : cmd}]`;
  child.stdout.on("data", (b) => process.env.E2E_VERBOSE && process.stdout.write(`${tag} ${b}`));
  child.stderr.on("data", (b) => process.stderr.write(`${tag} ${b}`));
  children.push(child);
  return child;
}

function stopAll() {
  for (const c of children) {
    if (c.exitCode !== null) continue;
    if (win) spawnSync("taskkill", ["/pid", String(c.pid), "/T", "/F"], { stdio: "ignore" });
    else {
      try {
        process.kill(-c.pid, "SIGTERM");
      } catch {
        c.kill("SIGTERM");
      }
    }
  }
}

async function rpcUp() {
  try {
    const res = await fetch(RPC, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }),
    });
    return res.ok;
  } catch {
    return false;
  }
}

async function waitFor(check, what, timeoutMs = 60_000) {
  const until = Date.now() + timeoutMs;
  while (Date.now() < until) {
    if (await check()) return;
    await new Promise((r) => setTimeout(r, 500));
  }
  throw new Error(`Timed out waiting for ${what}`);
}

async function main() {
  if (await rpcUp()) {
    throw new Error("Something is already listening on 127.0.0.1:8545. Stop your anvil first: this needs a fresh chain.");
  }

  step("Starting anvil");
  start("anvil", ["--silent"]);
  await waitFor(rpcUp, "anvil");

  step("Deploying to anvil");
  const forgeExtra = (process.env.FORGE_ARGS ?? "").split(" ").filter(Boolean);
  run(
    "forge",
    ["script", "script/Deploy.s.sol:Deploy", "--rpc-url", RPC, "--private-key", ANVIL_KEY_0, "--broadcast", ...forgeExtra],
    { cwd: root },
  );

  step("VerifyDeployment: roles, timelock, feeds and parameters against script/config/RiskConfig.sol");
  run("forge", ["script", "script/VerifyDeployment.s.sol:VerifyDeployment", "--rpc-url", RPC, ...forgeExtra], {
    cwd: root,
    env: { EXPECTED_TIMELOCK_DELAY: "60", REQUIRE_SECONDARY_FEEDS: "true" },
  });

  step("Pause drill (simulated against the live chain, nothing is broadcast)");
  run("forge", ["script", "script/PauseDrill.s.sol:PauseDrill", "--rpc-url", RPC, ...forgeExtra], { cwd: root });

  run("node", ["scripts/export-abis.mjs"], { cwd: root });

  step("Starting the Ponder indexer");
  rmSync(join(root, "indexer", ".ponder"), { recursive: true, force: true }); // old chain's data
  start("npm", ["run", "dev", "--", "--disable-ui"], { cwd: join(root, "indexer"), env: { PONDER_CHAIN: "anvil" } });
  await waitFor(async () => {
    try {
      return (await fetch(`${INDEXER}/ready`)).ok;
    } catch {
      return false;
    }
  }, "the indexer", 120_000);
  const health = await (await fetch(`${INDEXER}/healthz`)).json();
  if (!health.ok) throw new Error(`indexer /healthz not ok: ${JSON.stringify(health)}`);

  if (!skipUi) {
    step("Playwright: UI flow with the dev wallet");
    run("npx", ["playwright", "test", "--trace", "off"], {
      cwd: join(root, "frontend"),
      env: { VITE_CHAINS: "local", VITE_DEV_WALLET: "true", VITE_INDEXER_URL: INDEXER },
    });
  }

  step("Protocol e2e: preview math vs chain, guardian freeze + timelock, oracle deviation, interest, ERC-4626, keeper, activity");
  run("npm", ["run", "test:anvil"], { cwd: join(root, "frontend"), env: { INDEXER_URL: INDEXER, ANVIL_RPC_URL: RPC } });

  step("Monitor: one tick over the whole run (admin events, oracles, utilization, top borrowers), auto-freeze dry run");
  run("npm", ["run", "once"], {
    cwd: join(root, "monitor"),
    env: { MONITOR_CHAIN: "anvil", MONITOR_RPC_URLS: RPC, INDEXER_URL: INDEXER, AUTO_FREEZE: "dry-run", LARGE_FLOW_USD: "100000" },
  });

  step("All local e2e checks passed");
}

main()
  .catch((err) => {
    console.error(`\n\x1b[31m${err.message}\x1b[0m`);
    process.exitCode = 1;
  })
  .finally(stopAll);
