import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  WAD,
  checkAdminEvents,
  checkBorrowers,
  checkDeficits,
  checkFlows,
  checkKeeper,
  checkOracles,
  checkUtilization,
  decideFreezes,
  type MarketSnap,
} from "./rules.ts";

const A = "0x00000000000000000000000000000000000000aa" as const;
const market = (o: Partial<MarketSnap> = {}): MarketSnap => ({
  asset: A,
  symbol: "WETH",
  decimals: 18,
  utilization: WAD / 2n,
  price: 3000n * WAD,
  flags: 0,
  deficit: 0n,
  primary: { ageSec: 10, heartbeat: 3600 },
  secondary: { ageSec: 10, heartbeat: 3600, maxDeviationBps: 300 },
  deviation: { ok: true, bps: 20 },
  ...o,
});

describe("oracle rules", () => {
  it("is quiet for fresh, agreeing feeds", () => assert.deepEqual(checkOracles([market()]), []));
  it("warns near the heartbeat and is critical past it", () => {
    const warn = checkOracles([market({ primary: { ageSec: 3000, heartbeat: 3600 } })]);
    assert.equal(warn.length, 1);
    assert.equal(warn[0]!.severity, "warning");
    const crit = checkOracles([market({ primary: { ageSec: 3601, heartbeat: 3600 } })]);
    assert.equal(crit[0]!.severity, "critical");
    assert.match(crit[0]!.title, /stale/);
  });
  it("flags an unreadable feed", () => {
    const a = checkOracles([market({ secondary: { heartbeat: 3600, maxDeviationBps: 300 } })]);
    assert.ok(a.some((x) => x.title.includes("secondary feed unreadable") && x.severity === "critical"));
  });
  it("alerts on deviation past the limit and warns at half of it", () => {
    assert.equal(checkOracles([market({ deviation: { ok: true, bps: 301 } })])[0]!.severity, "critical");
    assert.equal(checkOracles([market({ deviation: { ok: true, bps: 200 } })])[0]!.severity, "warning");
    assert.equal(checkOracles([market({ deviation: { ok: false, bps: 0 } })])[0]!.severity, "critical");
  });
  it("skips deviation when no secondary is configured", () => {
    assert.deepEqual(checkOracles([market({ secondary: undefined, deviation: undefined })]), []);
  });
});

describe("utilization", () => {
  it("alerts above 95% and is critical at 100%", () => {
    assert.deepEqual(checkUtilization([market({ utilization: (WAD * 95n) / 100n })]), []);
    assert.equal(checkUtilization([market({ utilization: (WAD * 96n) / 100n })])[0]!.severity, "warning");
    assert.equal(checkUtilization([market({ utilization: WAD })])[0]!.severity, "critical");
  });
});

describe("borrowers", () => {
  const b = (i: number, debt: bigint, hf: bigint) => ({ address: `0x${i.toString(16).padStart(40, "0")}` as `0x${string}`, debtUsd: debt, healthFactor: hf });
  it("keeps the 20 largest by debt and alerts on low HF among them", () => {
    const list = Array.from({ length: 30 }, (_, i) => b(i + 1, BigInt(i + 1) * WAD, 2n * WAD));
    list[29] = b(30, 30n * WAD, (WAD * 105n) / 100n); // largest, HF 1.05
    list[0] = b(1, 1n * WAD, WAD / 2n); // smallest, liquidatable but outside the top 20
    const { top, alerts } = checkBorrowers(list, 20, (WAD * 110n) / 100n);
    assert.equal(top.length, 20);
    assert.equal(top[0]!.debtUsd, 30n * WAD);
    assert.equal(alerts.length, 1);
    assert.equal(alerts[0]!.severity, "warning");
  });
  it("is critical under 1.0 and ignores debt-free accounts", () => {
    const { top, alerts } = checkBorrowers([b(1, 5n * WAD, WAD - 1n), b(2, 0n, 0n)]);
    assert.equal(top.length, 1);
    assert.equal(alerts[0]!.severity, "critical");
  });
});

describe("flows, admin events, deficits", () => {
  it("prices flows and only reports large ones", () => {
    const flows = [
      { kind: "Withdraw" as const, asset: A, amount: 100n * WAD, account: A, txHash: "0x1" }, // $300k
      { kind: "Borrow" as const, asset: A, amount: 1n * WAD, account: A, txHash: "0x2" }, // $3k
    ];
    const a = checkFlows(flows, [market()], 250_000n * WAD);
    assert.equal(a.length, 1);
    assert.match(a[0]!.title, /Large Withdraw: \$300,000/);
  });
  it("reports every admin event, role and schedule changes as critical", () => {
    const a = checkAdminEvents([
      { contract: "PoolConfigurator", name: "RoleGranted", args: { role: "0x01", account: A }, txHash: "0xa" },
      { contract: "LendingPool", name: "MarketFlagsUpdated", args: { asset: A, flags: 1 }, txHash: "0xb" },
      { contract: "TimelockController", name: "CallScheduled", args: { id: "0x02", delay: 172800n }, txHash: "0xc" },
    ]);
    assert.deepEqual(a.map((x) => x.severity), ["critical", "warning", "critical"]);
    assert.match(a[2]!.detail, /delay=172800/);
  });
  it("alerts when a deficit grows", () => {
    const prev = new Map([[A.toLowerCase(), 1n * WAD]]);
    assert.deepEqual(checkDeficits([market({ deficit: 1n * WAD })], prev), []);
    assert.equal(checkDeficits([market({ deficit: 2n * WAD })], prev).length, 1);
  });
});

describe("keeper liveness", () => {
  it("alerts when a liquidatable position outlives the lag, and forgets it once fixed", () => {
    const state = { liquidatableSince: new Map<string, number>() };
    const bad = [{ address: A, debtUsd: WAD, healthFactor: WAD / 2n }];
    assert.deepEqual(checkKeeper(bad, state, 1000, 300), []);
    assert.deepEqual(checkKeeper(bad, state, 1200, 300), []);
    assert.equal(checkKeeper(bad, state, 1300, 300)[0]!.title, "Keeper not liquidating");
    assert.deepEqual(checkKeeper([], state, 1400, 300), []);
    assert.equal(state.liquidatableSince.size, 0);
  });
  it("warns on a low keeper balance", () => {
    const a = checkKeeper([], { liquidatableSince: new Map() }, 0, 300, 1n, 10n);
    assert.equal(a[0]!.key, "keeper-balance");
  });
});

describe("auto-freeze decisions", () => {
  it("freezes on stale primary, deviation or a growing deficit, and skips frozen markets", () => {
    assert.deepEqual(decideFreezes([market()], new Map()), []);
    assert.equal(decideFreezes([market({ primary: { ageSec: 4000, heartbeat: 3600 } })], new Map())[0]!.reason, "primary feed stale");
    assert.equal(decideFreezes([market({ deviation: { ok: true, bps: 500 } })], new Map())[0]!.reason, "price sources disagree");
    assert.equal(decideFreezes([market({ deficit: 1n })], new Map())[0]!.reason, "deficit grew");
    assert.deepEqual(decideFreezes([market({ flags: 1, deviation: { ok: true, bps: 500 } })], new Map()), []);
  });
  it("does not freeze for a merely stale secondary (borrows are already blocked on-chain)", () => {
    assert.deepEqual(decideFreezes([market({ secondary: { ageSec: 9999, heartbeat: 3600, maxDeviationBps: 300 }, deviation: { ok: true, bps: 0 } })], new Map()), []);
  });
});
