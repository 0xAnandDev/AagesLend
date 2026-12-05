import { describe, expect, it } from "vitest";
import { blockedReason, statusLabel } from "./flags";

describe("market flags", () => {
  it("labels status", () => {
    expect(statusLabel(0)).toBeUndefined();
    expect(statusLabel(1)).toBe("Frozen");
    expect(statusLabel(2 | 4)).toBe("Paused: supply, borrow");
  });

  it("mirrors the pool's rules", () => {
    expect(blockedReason(1, "supply", false, false)).toMatch(/frozen/);
    expect(blockedReason(1, "borrow", true, true)).toMatch(/frozen/);
    expect(blockedReason(15, "repay", true, true)).toBeUndefined();
    expect(blockedReason(8, "withdraw", false, true)).toBeUndefined(); // no debt: never blocked
    expect(blockedReason(8, "withdraw", true, false)).toBeUndefined(); // not collateral
    expect(blockedReason(8, "withdraw", true, true)).toMatch(/paused/);
    expect(blockedReason(4, "supply", false, false)).toBeUndefined();
  });
});
