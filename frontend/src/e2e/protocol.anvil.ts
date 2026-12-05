/**
 * Full protocol run against a local Anvil chain, using the same ABIs, addresses and preview math as the UI.
 *
 *   faucet -> supply (8 and 18 decimals) -> collateral toggle -> borrow (6 decimals) -> blocked over-borrow and
 *   over-withdraw -> interest accrual -> pause (repay still works) -> repay MAX -> withdraw MAX ->
 *   ERC-4626 vault round trip -> price drop -> keeper bot liquidation -> activity via RPC fallback (+ indexer)
 *
 * Every step that the UI previews is checked against what the contract reports afterwards.
 * Run with `npm run e2e:local` from the repo root (starts Anvil, deploys, runs this and Playwright), or
 * `npm run test:anvil` here against an Anvil that already has a fresh `npm run deploy:local && npm run export-abis`.
 */
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { beforeAll, describe, expect, it } from "vitest";
import {
  BaseError,
  ContractFunctionRevertedError,
  createPublicClient,
  createTestClient,
  createWalletClient,
  encodeFunctionData,
  http,
  maxUint256,
  parseUnits,
  zeroHash,
  type Address,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { foundry } from "viem/chains";
import {
  aLTokenVaultAbi,
  lendingPoolAbi,
  mockERC20Abi,
  mockV3AggregatorAbi,
  poolConfiguratorAbi,
  timelockControllerAbi,
} from "../contracts/abis";
import { deployments } from "../contracts/deployments";
import { fetchFromIndexer, fetchFromRpc } from "../lib/activity";
import {
  exceedsBorrowLimit,
  maxBorrow,
  maxWithdraw,
  previewAccount,
  WAD,
  type AccountData,
  type Action,
  type MarketParams,
} from "../lib/math";
import { errorAbi } from "../lib/protocol";

const RPC = process.env.ANVIL_RPC_URL ?? "http://127.0.0.1:8545";
const INDEXER = process.env.INDEXER_URL; // optional: also check the Ponder API
const local = (deployments as unknown as Record<string, Record<string, string | number | boolean>>)["31337"];
if (!local) throw new Error("No 31337 deployment. Run `npm run deploy:local && npm run export-abis` first.");
const d = local;

const pool = d.LendingPool as Address;
const USDC = d.USDC as Address;
const WETH = d.WETH as Address;
const WBTC = d.WBTC as Address;

const configurator = d.PoolConfigurator as Address;
const timelock = d.TimelockController as Address;

// Anvil's public test keys: #0 deployer (locally also the guardian and the timelock proposer), #2 keeper bot,
// #3 this test's user.
const admin = privateKeyToAccount("0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");
const keeper = privateKeyToAccount("0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a");
const user = privateKeyToAccount("0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6");

const transport = http(RPC);
const pub = createPublicClient({ chain: foundry, transport });
const test = createTestClient({ chain: foundry, mode: "anvil", transport });
const asAdmin = createWalletClient({ account: admin, chain: foundry, transport });
const asUser = createWalletClient({ account: user, chain: foundry, transport });

const poolAbi = [...lendingPoolAbi, ...errorAbi] as const;

async function send(wallet: typeof asUser, address: Address, abi: readonly unknown[], functionName: string, args: unknown[] = []) {
  const { request } = await pub.simulateContract({
    account: wallet.account,
    address,
    abi: abi as never,
    functionName: functionName as never,
    args: args as never,
  });
  // Same +25% gas headroom the app and keeper use (accrual between estimate and inclusion costs extra gas).
  const gas = await pub.estimateContractGas({ ...(request as object), account: wallet.account } as never);
  const hash = await wallet.writeContract({ ...(request as object), gas: (gas * 125n) / 100n } as never);
  const receipt = await pub.waitForTransactionReceipt({ hash });
  expect(receipt.status).toBe("success");
  return receipt;
}

/** Simulate a pool call that must revert; returns the decoded custom error name. */
async function revertName(functionName: string, args: unknown[], from = user): Promise<string | undefined> {
  try {
    await pub.simulateContract({ account: from, address: pool, abi: poolAbi, functionName: functionName as never, args: args as never });
  } catch (err) {
    if (err instanceof BaseError) {
      const r = err.walk((e) => e instanceof ContractFunctionRevertedError);
      if (r instanceof ContractFunctionRevertedError) return r.data?.errorName;
    }
    throw err;
  }
  return undefined;
}

async function accountData(who: Address = user.address): Promise<AccountData> {
  const a = await pub.readContract({ address: pool, abi: lendingPoolAbi, functionName: "getUserAccountData", args: [who] });
  return { ...a };
}

async function market(asset: Address) {
  const m = await pub.readContract({ address: pool, abi: lendingPoolAbi, functionName: "getMarket", args: [asset] });
  const params: MarketParams = {
    decimals: m.decimals,
    price: m.price,
    ltv: m.config.ltv,
    liquidationThreshold: m.config.liquidationThreshold,
  };
  return { ...m, params };
}

async function position(asset: Address, who: Address = user.address) {
  const [supplied, shares, debt, isCollateral] = await pub.readContract({
    address: pool,
    abi: lendingPoolAbi,
    functionName: "getUserPosition",
    args: [who, asset],
  });
  return { supplied, shares, debt, isCollateral };
}

const balanceOf = (token: Address, who: Address = user.address) =>
  pub.readContract({ address: token, abi: mockERC20Abi, functionName: "balanceOf", args: [who] });

/** USD values may differ by rounding: 1 wei of USD per market touched, plus 1 wei for the HF division. */
function expectClose(actual: bigint, expected: bigint, tolerance = 3n) {
  const diff = actual > expected ? actual - expected : expected - actual;
  expect(diff, `actual ${actual} vs preview ${expected}`).toBeLessThanOrEqual(tolerance);
}

/**
 * Run an action and check the UI's pre-sign preview matched the resulting on-chain account.
 * Debt can come out up to 1 base unit higher than previewed: the pool rounds scaled debt up when it is stored and
 * again when it is read (always in the protocol's favor). Collateral and limits must match to the wei of USD.
 */
async function actAndComparePreview(action: Action, asset: Address, amount: bigint, run: () => Promise<unknown>) {
  const before = await accountData();
  const m = await market(asset);
  const p = await position(asset);
  const countsAsCollateral = action === "supply" ? p.isCollateral || (p.supplied === 0n && m.params.ltv > 0) : p.isCollateral;
  const preview = previewAccount(before, action, amount, m.params, countsAsCollateral);
  await run();
  const after = await accountData();
  expectClose(after.collateralUsd, preview.collateralUsd);
  expectClose(after.borrowLimitUsd, preview.borrowLimitUsd);
  expectClose(after.liquidationLimitUsd, preview.liquidationLimitUsd);
  const unitUsd = (m.price + 10n ** BigInt(m.decimals) - 1n) / 10n ** BigInt(m.decimals); // 1 base unit in USD
  expectClose(after.debtUsd, preview.debtUsd, 2n * unitUsd + 3n);
  if (after.debtUsd > 0n) {
    // HF is a ratio, so compare to 1e-9 relative precision.
    expectClose(after.healthFactor, preview.healthFactor, preview.healthFactor / 10n ** 9n + 2n);
  }
  return { before, after, preview };
}

/** Primary feed -> its mock secondary source, so normal price moves keep both sources in agreement. */
const SECONDARY: Record<string, string | undefined> = {
  [String(d.USDC_USD_FEED)]: d.USDC_USD_FEED_2 as string | undefined,
  [String(d.ETH_USD_FEED)]: d.ETH_USD_FEED_2 as string | undefined,
  [String(d.BTC_USD_FEED)]: d.BTC_USD_FEED_2 as string | undefined,
};

async function setPrice(feed: string, usd: bigint, alsoSecondary = true) {
  await send(asAdmin, feed as Address, mockV3AggregatorAbi, "updateAnswer", [usd * 10n ** 8n]);
  const second = SECONDARY[feed];
  if (alsoSecondary && second) await send(asAdmin, second as Address, mockV3AggregatorAbi, "updateAnswer", [usd * 10n ** 8n]);
}

async function refreshFeeds(prices: { eth: bigint; btc: bigint }) {
  await setPrice(d.USDC_USD_FEED as string, 1n);
  await setPrice(d.ETH_USD_FEED as string, prices.eth);
  await setPrice(d.BTC_USD_FEED as string, prices.btc);
}

describe("AagesLend on Anvil", () => {
  beforeAll(async () => {
    // Skip the faucet's 1-day cooldown from any earlier run, and start from known prices.
    await test.increaseTime({ seconds: 86_401 });
    await test.mine({ blocks: 1 });
    await refreshFeeds({ eth: 3000n, btc: 90_000n });
    for (const asset of [USDC, WETH, WBTC]) {
      const m = await pub.readContract({ address: pool, abi: lendingPoolAbi, functionName: "getMarket", args: [asset] });
      if (m.flags !== 0) throw new Error("A market is frozen or paused; redeploy (npm run e2e:local starts fresh).");
    }
    for (const token of [USDC, WETH, WBTC]) {
      await send(asUser, token, mockERC20Abi, "approve", [pool, maxUint256]);
    }
  });

  it("faucet mints each token with its own decimals", async () => {
    const expected: [Address, bigint][] = [
      [USDC, parseUnits("10000", 6)],
      [WETH, parseUnits("5", 18)],
      [WBTC, parseUnits("1", 8)],
    ];
    for (const [token, amount] of expected) {
      const before = await balanceOf(token);
      await send(asUser, token, mockERC20Abi, "faucet");
      expect((await balanceOf(token)) - before).toBe(amount);
    }
    expect(await revertName("supply", [USDC, 0n, user.address])).toBe("ZeroAmount");
  });

  it("supplies WBTC (8 dec) and WETH (18 dec); the preview matches the chain and collateral auto-enables", async () => {
    await actAndComparePreview("supply", WBTC, parseUnits("0.5", 8), () =>
      send(asUser, pool, lendingPoolAbi, "supply", [WBTC, parseUnits("0.5", 8), user.address]),
    );
    await actAndComparePreview("supply", WETH, parseUnits("2", 18), () =>
      send(asUser, pool, lendingPoolAbi, "supply", [WETH, parseUnits("2", 18), user.address]),
    );
    expect((await position(WBTC)).isCollateral).toBe(true);
    expect((await position(WETH)).isCollateral).toBe(true);
    const a = await accountData();
    expect(a.collateralUsd).toBe(45_000n * WAD + 6000n * WAD);
    expect(a.borrowLimitUsd).toBe(31_500n * WAD + 4500n * WAD);
  });

  it("toggles WETH collateral off and on", async () => {
    await send(asUser, pool, lendingPoolAbi, "setCollateral", [WETH, false]);
    expect((await accountData()).borrowLimitUsd).toBe(31_500n * WAD);
    await send(asUser, pool, lendingPoolAbi, "setCollateral", [WETH, true]);
    expect((await accountData()).borrowLimitUsd).toBe(36_000n * WAD);
  });

  it("borrows USDC (6 dec) with the previewed HF and blocks over-borrowing in UI and on-chain", async () => {
    const m = await market(USDC);
    const max = maxBorrow(await accountData(), m.params, m.cash);
    expect(max).toBe(parseUnits("35964", 6)); // $36,000 limit minus the 0.1% safety buffer

    const tooMuch = previewAccount(await accountData(), "borrow", parseUnits("36000.01", 6), m.params, false);
    expect(exceedsBorrowLimit(tooMuch)).toBe(true);
    expect(await revertName("borrow", [USDC, parseUnits("36000.01", 6)])).toBe("ExceedsBorrowLimit");

    const { after } = await actAndComparePreview("borrow", USDC, parseUnits("5000", 6), () =>
      send(asUser, pool, lendingPoolAbi, "borrow", [USDC, parseUnits("5000", 6)]),
    );
    // HF = (0.5 BTC * 90k * 75% + 2 ETH * 3k * 80%) / 5000 = (33,750 + 4,800) / 5000 = 7.71
    // (debt may be 1 base unit over 5000 USDC from the pool's round-up, hence the 1e-9 tolerance)
    const hf = (38_550n * WAD) / 5000n;
    expectClose(after.healthFactor, hf, hf / 10n ** 9n);
  });

  it("blocks withdrawing collateral past the limit in the UI and on-chain, allows up to maxWithdraw", async () => {
    // Borrow more so WBTC becomes the binding collateral.
    await send(asUser, pool, lendingPoolAbi, "borrow", [USDC, parseUnits("25000", 6)]);
    const m = await market(WBTC);
    const p = await position(WBTC);
    const acct = await accountData();
    const cap = maxWithdraw(acct, m.params, p.supplied, m.cash, true);
    expect(cap).toBeLessThan(p.supplied);
    expect(exceedsBorrowLimit(previewAccount(acct, "withdraw", p.supplied, m.params, true))).toBe(true);
    expect(await revertName("withdraw", [WBTC, p.supplied, user.address])).toBe("ExceedsBorrowLimit");
    await actAndComparePreview("withdraw", WBTC, cap, () =>
      send(asUser, pool, lendingPoolAbi, "withdraw", [WBTC, cap, user.address]),
    );
    // Put it back so later steps have room.
    await send(asUser, pool, lendingPoolAbi, "supply", [WBTC, cap, user.address]);
    await send(asUser, pool, lendingPoolAbi, "repay", [USDC, parseUnits("25000", 6), user.address]);
  });

  it("accrues interest at the rate the market reports", async () => {
    const m = await market(USDC);
    const debt0 = (await position(USDC)).debt;
    const dt = 10n * 86_400n;
    await test.increaseTime({ seconds: Number(dt) });
    await test.mine({ blocks: 1 });
    await refreshFeeds({ eth: 3000n, btc: 90_000n });
    const debt1 = (await position(USDC)).debt;
    expect(debt1).toBeGreaterThan(debt0);
    // Linear accrual: debt * borrowRate * dt / year (the feed refresh blocks add a few seconds).
    const expected = (debt0 * m.borrowRate * dt) / (WAD * 365n * 86_400n);
    const grew = debt1 - debt0;
    expect(grew).toBeGreaterThanOrEqual(expected);
    expect(grew).toBeLessThanOrEqual((expected * 1001n) / 1000n + 2n);
  });

  it("a guardian freeze blocks new borrows but never repay; only the timelock can unfreeze, after its delay", async () => {
    await send(asAdmin, configurator, poolConfiguratorAbi, "guardianFreeze", [USDC]);
    expect(await revertName("borrow", [USDC, parseUnits("1", 6)])).toBe("MarketFrozen");
    expect(await revertName("supply", [USDC, parseUnits("1", 6), user.address])).toBe("MarketFrozen");
    await actAndComparePreview("repay", USDC, parseUnits("100", 6), () =>
      send(asUser, pool, lendingPoolAbi, "repay", [USDC, parseUnits("100", 6), user.address]),
    );

    // Unfreeze = configurator.setMarketFlags(USDC, 0), queued in the timelock.
    const data = encodeFunctionData({ abi: poolConfiguratorAbi, functionName: "setMarketFlags", args: [USDC, 0] });
    const delay = await pub.readContract({ address: timelock, abi: timelockControllerAbi, functionName: "getMinDelay" });
    const op = [configurator, 0n, data, zeroHash, zeroHash] as const;
    await send(asAdmin, timelock, timelockControllerAbi, "schedule", [...op, delay]);
    await expect(pub.simulateContract({ account: admin, address: timelock, abi: timelockControllerAbi, functionName: "execute", args: op })).rejects.toThrow();
    await test.increaseTime({ seconds: Number(delay) });
    await test.mine({ blocks: 1 });
    await send(asAdmin, timelock, timelockControllerAbi, "execute", [...op]);
    expect((await market(USDC)).flags).toBe(0);
  });

  it("borrowing stops by itself while price sources disagree, and resumes when they agree", async () => {
    await setPrice(d.ETH_USD_FEED as string, 3000n); // both sources at $3,000
    await send(asAdmin, d.ETH_USD_FEED_2 as Address, mockV3AggregatorAbi, "updateAnswer", [3300n * 10n ** 8n]);
    expect(await revertName("borrow", [USDC, parseUnits("1", 6)])).toBe("PriceDeviation"); // WETH is collateral
    await send(asUser, pool, lendingPoolAbi, "repay", [USDC, parseUnits("10", 6), user.address]); // repay still works
    await setPrice(d.ETH_USD_FEED as string, 3000n);
    expect(await revertName("borrow", [USDC, parseUnits("1", 6)])).toBeUndefined();
  });

  it("repays MAX with no interest dust left, then withdraws MAX", async () => {
    const debt = (await position(USDC)).debt;
    expect(await balanceOf(USDC)).toBeGreaterThan(debt);
    await test.mine({ blocks: 1, interval: 60 }); // interest keeps accruing after the read
    await send(asUser, pool, lendingPoolAbi, "repay", [USDC, maxUint256, user.address]);
    expect((await position(USDC)).debt).toBe(0n);
    expect((await accountData()).debtUsd).toBe(0n);

    const before = await balanceOf(WETH);
    await send(asUser, pool, lendingPoolAbi, "withdraw", [WETH, maxUint256, user.address]);
    const p = await position(WETH);
    expect(p.shares).toBe(0n);
    expect((await balanceOf(WETH)) - before).toBeGreaterThanOrEqual(parseUnits("2", 18) - 1n);
  });

  it("ERC-4626 vault: deposit and redeem through walUSDC", async () => {
    const vault = d.walUSDC as Address;
    await send(asUser, USDC, mockERC20Abi, "approve", [vault, maxUint256]);
    const amount = parseUnits("1000", 6);
    const expectedShares = await pub.readContract({ address: vault, abi: aLTokenVaultAbi, functionName: "previewDeposit", args: [amount] });
    await send(asUser, vault, aLTokenVaultAbi, "deposit", [amount, user.address]);
    const shares = await pub.readContract({ address: vault, abi: aLTokenVaultAbi, functionName: "balanceOf", args: [user.address] });
    expect(shares).toBe(expectedShares);
    const before = await balanceOf(USDC);
    await send(asUser, vault, aLTokenVaultAbi, "redeem", [shares, user.address, user.address]);
    const out = (await balanceOf(USDC)) - before;
    expect(out).toBeLessThanOrEqual(amount);
    expect(out).toBeGreaterThanOrEqual(amount - 2n);
  });

  it("a price drop makes the account liquidatable and the keeper bot liquidates it", async () => {
    // Borrow close to the limit against WBTC only, then drop BTC 20%.
    const m = await market(USDC);
    const max = maxBorrow(await accountData(), m.params, m.cash);
    const borrowAmount = (max * 95n) / 100n;
    await send(asUser, pool, lendingPoolAbi, "borrow", [USDC, borrowAmount]);
    await setPrice(d.BTC_USD_FEED as string, 72_000n);
    const hfBefore = (await accountData()).healthFactor;
    expect(hfBefore).toBeLessThan(WAD);
    expect(await revertName("liquidate", [WBTC, USDC, user.address, 1n], user)).toBe("SelfLiquidation");

    // Fund the keeper with the debt asset, then run one keeper pass. With the indexer running, wait until it has
    // seen this borrower (it polls Anvil every second); without it the keeper scans contract logs itself.
    await send(asAdmin, USDC, mockERC20Abi, "mint", [keeper.address, parseUnits("100000", 6)]);
    if (INDEXER) {
      for (let i = 0; i < 30; i++) {
        const borrowers: { address: string }[] = await fetch(new URL("/borrowers", INDEXER)).then((r) => r.json());
        if (borrowers.some((b) => b.address.toLowerCase() === user.address.toLowerCase())) break;
        await new Promise((r) => setTimeout(r, 1000));
      }
    }
    const keeperDir = fileURLToPath(new URL("../../../keeper", import.meta.url));
    const out = execFileSync(process.execPath, ["--import", "tsx", "src/index.ts", "--once"], {
      cwd: keeperDir,
      env: { ...process.env, KEEPER_CHAIN: "anvil", KEEPER_RPC_URL: RPC, INDEXER_URL: INDEXER ?? "http://127.0.0.1:9" },
      encoding: "utf8",
    });
    expect(out).toContain("liquidated");

    const after = await accountData();
    expect(after.healthFactor).toBeGreaterThan(hfBefore);
    expect(after.debtUsd).toBeLessThan((borrowAmount * WAD) / 10n ** 6n);
    // The keeper now holds the borrower's WBTC as alWBTC shares.
    expect((await position(WBTC, keeper.address)).shares).toBeGreaterThan(0n);
  });

  it("activity reads back from the RPC fallback (and the indexer when running)", async () => {
    const items = await fetchFromRpc(pub, pool, BigInt(d.startBlock as number), user.address, 200);
    const kinds = new Set(items.map((i) => i.kind));
    for (const k of ["supply", "borrow", "repay", "withdraw", "collateral", "liquidation"]) expect(kinds).toContain(k);
    expect(items.every((i) => i.user.toLowerCase() === user.address.toLowerCase())).toBe(true);
    expect(items.every((i) => Number(i.timestamp) > 0)).toBe(true);

    if (INDEXER) {
      // Ponder polls Anvil every second; give it a moment to catch up.
      let indexed: Awaited<ReturnType<typeof fetchFromIndexer>> = [];
      for (let i = 0; i < 20 && !indexed.some((x) => x.kind === "liquidation"); i++) {
        await new Promise((r) => setTimeout(r, 1000));
        indexed = await fetchFromIndexer(INDEXER, 31337, user.address, 200);
      }
      expect(indexed.map((i) => i.id).sort()).toEqual(items.map((i) => i.id).sort());
      const history = await fetch(new URL(`/markets/${USDC}/history?limit=5`, INDEXER)).then((r) => r.json());
      expect(history.length).toBeGreaterThan(0);
      // The keeper closed the only USDC loan in full, so the newest snapshot is 0% like the chain; earlier ones aren't.
      const onChain = await pub.readContract({ address: pool, abi: lendingPoolAbi, functionName: "getMarket", args: [USDC] });
      expect(BigInt(history[0].utilization)).toBe(onChain.utilization);
      expect(history.some((h: { utilization: string }) => BigInt(h.utilization) > 0n)).toBe(true);
    }
  });
});
