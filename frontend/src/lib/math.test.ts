import { describe, expect, it } from "vitest";
import { parseUnits } from "viem";
import { exceedsBorrowLimit, fromUsd, healthLevel, maxBorrow, maxWithdraw, MAX_UINT, previewAccount, toUsd, WAD, type AccountData } from "./math";
import { formatHealthFactor, formatPct, formatUsd } from "./format";

const weth = { decimals: 18, price: 2000n * WAD, ltv: 7500, liquidationThreshold: 8000 };
const usdc = { decimals: 6, price: WAD, ltv: 8000, liquidationThreshold: 8500 };
const empty: AccountData = {
  collateralUsd: 0n,
  debtUsd: 0n,
  borrowLimitUsd: 0n,
  liquidationLimitUsd: 0n,
  healthFactor: MAX_UINT,
};

describe("previewAccount", () => {
  it("supplying collateral raises limits but keeps HF infinite with no debt", () => {
    const a = previewAccount(empty, "supply", parseUnits("1", 18), weth, true);
    expect(a.collateralUsd).toBe(2000n * WAD);
    expect(a.borrowLimitUsd).toBe(1500n * WAD);
    expect(a.liquidationLimitUsd).toBe(1600n * WAD);
    expect(a.healthFactor).toBe(MAX_UINT);
  });

  it("borrowing computes the same HF as the contract", () => {
    const supplied = previewAccount(empty, "supply", parseUnits("1", 18), weth, true);
    const borrowed = previewAccount(supplied, "borrow", parseUnits("1500", 6), usdc, false);
    // 1600 / 1500 = 1.0666..
    expect(borrowed.healthFactor).toBe((1600n * WAD) / 1500n);
  });

  it("supplying a non-collateral asset doesn't change limits", () => {
    const a = previewAccount(empty, "supply", parseUnits("100", 6), usdc, false);
    expect(a).toEqual(empty);
  });

  it("repaying more than the debt floors at zero", () => {
    const a = previewAccount({ ...empty, debtUsd: 10n * WAD }, "repay", parseUnits("50", 6), usdc, false);
    expect(a.debtUsd).toBe(0n);
    expect(a.healthFactor).toBe(MAX_UINT);
  });
});

describe("limits", () => {
  const account = previewAccount(empty, "supply", parseUnits("1", 18), weth, true); // $1500 limit

  it("maxBorrow leaves a 0.1% buffer and respects market cash", () => {
    expect(maxBorrow(account, usdc, parseUnits("1000000", 6))).toBe(parseUnits("1498.5", 6));
    expect(maxBorrow(account, usdc, parseUnits("100", 6))).toBe(parseUnits("100", 6));
  });

  it("maxWithdraw with debt keeps the position within its LTV", () => {
    const withDebt = { ...account, debtUsd: 750n * WAD };
    const amount = maxWithdraw(withDebt, weth, parseUnits("1", 18), parseUnits("100", 18), true);
    // $750 of limit left / 75% LTV = $1000 of collateral = 0.5 WETH (minus buffer)
    expect(amount).toBeLessThan(parseUnits("0.5", 18));
    expect(amount).toBeGreaterThan(parseUnits("0.499", 18));
    const after = previewAccount(withDebt, "withdraw", amount, weth, true);
    expect(after.debtUsd <= after.borrowLimitUsd).toBe(true);
  });

  it("maxWithdraw without debt is the full balance", () => {
    expect(maxWithdraw(account, weth, parseUnits("1", 18), parseUnits("100", 18), true)).toBe(parseUnits("1", 18));
  });
});

describe("format", () => {
  it("formats values", () => {
    expect(formatUsd(toUsd(parseUnits("1.5", 18), 18, 2000n * WAD))).toBe("$3,000.00");
    expect(formatPct(WAD / 25n)).toBe("4.00%");
    expect(formatHealthFactor(MAX_UINT)).toBe("∞");
    expect(formatHealthFactor((WAD * 3n) / 2n)).toBe("1.50");
  });

  it("classifies health", () => {
    expect(healthLevel(MAX_UINT)).toBe("none");
    expect(healthLevel(WAD * 2n)).toBe("safe");
    expect(healthLevel((WAD * 11n) / 10n)).toBe("warning");
    expect(healthLevel((WAD * 9n) / 10n)).toBe("danger");
  });
});

describe("decimals and rounding (mirrors LendingPool)", () => {
  const wbtc = { decimals: 8, price: 60_000n * WAD, ltv: 7000, liquidationThreshold: 7500 };

  it("values 6, 8 and 18 decimal tokens the same way the contract does", () => {
    expect(toUsd(parseUnits("1", 6), 6, WAD)).toBe(WAD);
    expect(toUsd(parseUnits("0.5", 8), 8, 60_000n * WAD)).toBe(30_000n * WAD);
    expect(toUsd(parseUnits("0.25", 18), 18, 2000n * WAD)).toBe(500n * WAD);
    // 1 wei of WBTC is $0.0006: exact in 1e18 USD
    expect(toUsd(1n, 8, 60_000n * WAD)).toBe(600_000_000_000_000n);
  });

  it("rounds debt up and collateral down, like mulDiv Ceil/Floor in the pool", () => {
    // $1 = 1e18, price with a remainder so the division isn't exact
    const price = 1_999_999_999_999_999_999n;
    expect(toUsd(3n, 18, price)).toBe(5n); // floor(5.99..)
    expect(toUsd(3n, 18, price, true)).toBe(6n); // ceil
    const borrowed = previewAccount(empty, "borrow", 3n, { ...weth, price }, false);
    expect(borrowed.debtUsd).toBe(6n);
  });

  it("fromUsd converts back per token decimals", () => {
    expect(fromUsd(30_000n * WAD, 8, 60_000n * WAD)).toBe(parseUnits("0.5", 8));
    expect(fromUsd(1500n * WAD, 6, WAD)).toBe(parseUnits("1500", 6));
    expect(fromUsd(1n, 6, 0n)).toBe(0n);
  });

  it("a WBTC-collateral, USDC-debt account matches hand-computed contract values", () => {
    const supplied = previewAccount(empty, "supply", parseUnits("0.1", 8), wbtc, true); // $6000
    expect(supplied.borrowLimitUsd).toBe(4200n * WAD);
    expect(supplied.liquidationLimitUsd).toBe(4500n * WAD);
    const max = maxBorrow(supplied, usdc, parseUnits("1000000", 6));
    expect(max).toBe(parseUnits("4195.8", 6)); // 4200 * 0.999 buffer
    const borrowed = previewAccount(supplied, "borrow", max, usdc, false);
    expect(exceedsBorrowLimit(borrowed)).toBe(false);
    expect(exceedsBorrowLimit(previewAccount(borrowed, "borrow", parseUnits("5", 6), usdc, false))).toBe(true);
  });

  it("withdrawing collateral that would break the limit is flagged", () => {
    const supplied = previewAccount(empty, "supply", parseUnits("1", 18), weth, true); // limit $1500
    const borrowed = previewAccount(supplied, "borrow", parseUnits("1000", 6), usdc, false);
    const cap = maxWithdraw(borrowed, weth, parseUnits("1", 18), parseUnits("100", 18), true);
    expect(exceedsBorrowLimit(previewAccount(borrowed, "withdraw", cap, weth, true))).toBe(false);
    expect(exceedsBorrowLimit(previewAccount(borrowed, "withdraw", parseUnits("0.5", 18), weth, true))).toBe(true);
  });
});
