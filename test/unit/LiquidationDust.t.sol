// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";

/// @notice Liquidation dust rules and per-market deficit accounting.
contract LiquidationDustTest is BaseTest {
    uint256 internal constant DUST = 100e18; // $100

    function setUp() public override {
        super.setUp();
        _supply(alice, usdc, 100_000e6);
        vm.prank(admin);
        configurator.setDustThreshold(DUST);
    }

    /// Small underwater position ($80 debt, HF 0.96): 100% may be closed even though HF > 0.95.
    function test_smallDebtCanBeClosedInFull() public {
        _supply(bob, weth, 0.05e18); // $100
        _borrow(bob, usdc, 75e6);
        _setPrice(wethFeed, 1800e8); // HF = 90*0.8/75 = 0.96
        usdc.mint(carol, 100e6);
        vm.prank(carol);
        (uint256 repaid,) = pool.liquidate(address(weth), address(usdc), bob, type(uint256).max);
        assertEq(repaid, 75e6, "full close");
        assertEq(pool.debtOf(bob, address(usdc)), 0);
    }

    function test_withoutDustThresholdCloseFactorApplies() public {
        vm.prank(admin);
        configurator.setDustThreshold(0);
        _supply(bob, weth, 0.05e18);
        _borrow(bob, usdc, 75e6);
        _setPrice(wethFeed, 1800e8);
        usdc.mint(carol, 100e6);
        vm.prank(carol);
        (uint256 repaid,) = pool.liquidate(address(weth), address(usdc), bob, type(uint256).max);
        assertEq(repaid, 37.5e6, "50% close factor");
    }

    /// $1,500 debt: a partial liquidation that leaves $20 of debt is refused; $50+ left is fine.
    function test_partialLiquidationCannotLeaveDustDebt() public {
        _supply(bob, weth, 1e18); // $2000
        _borrow(bob, usdc, 1500e6);
        _setPrice(wethFeed, 1700e8); // HF = 1360/1500 = 0.906 -> 100% allowed
        usdc.mint(carol, 2000e6);
        vm.startPrank(carol);
        vm.expectRevert(LendingPool.DustLeftover.selector);
        pool.liquidate(address(weth), address(usdc), bob, 1480e6);
        pool.liquidate(address(weth), address(usdc), bob, 1400e6); // leaves $100
        vm.stopPrank();
        assertEq(pool.debtOf(bob, address(usdc)), 100e6);
    }

    /// Debt left, collateral left in the seized market worth < $50: refused, so no zombie collateral stays behind.
    function test_partialLiquidationCannotLeaveDustCollateral() public {
        _supply(bob, weth, 0.5e18); // $1000
        _supply(bob, wbtc, 0.11e8); // $6600
        _borrow(bob, usdc, 5000e6);
        _setPrice(wbtcFeed, 40_000e8); // 0.8*1000 + 0.75*4400 = 4100 < 5000: HF 0.82
        usdc.mint(carol, 5000e6);
        // Repay $900 against WETH: seizes $945 of $1000 WETH, leaving $55 -> fine.
        // Repay $930: seizes $976.5, leaving $23.5 of WETH while debt remains -> refused.
        vm.startPrank(carol);
        vm.expectRevert(LendingPool.DustLeftover.selector);
        pool.liquidate(address(weth), address(usdc), bob, 930e6);
        pool.liquidate(address(weth), address(usdc), bob, 900e6);
        vm.stopPrank();
    }

    function test_takingAllCollateralIsAllowed() public {
        _supply(bob, weth, 0.5e18);
        _supply(bob, wbtc, 0.11e8);
        _borrow(bob, usdc, 5000e6);
        _setPrice(wbtcFeed, 40_000e8);
        usdc.mint(carol, 5000e6);
        vm.prank(carol);
        (, uint256 seized) = pool.liquidate(address(weth), address(usdc), bob, 2000e6);
        assertEq(alWeth.balanceOf(bob), 0);
        assertGt(seized, 0);
    }

    /// Debt just above what the collateral can repay: sweeping all collateral leaves $20 of debt, which is
    /// written off instead of blocking the liquidation (otherwise the position could never be liquidated).
    function test_sweepingAllCollateralWritesOffTheRemainder() public {
        _supply(bob, weth, 1e18);
        _borrow(bob, usdc, 1500e6);
        _setPrice(wethFeed, 1554e8); // $1554 = ($1500 - $20) * 1.05; HF 0.83
        usdc.mint(carol, 2000e6);
        vm.prank(carol);
        (uint256 repaid,) = pool.liquidate(address(weth), address(usdc), bob, type(uint256).max);
        assertApproxEqAbs(repaid, 1480e6, 1e6);
        assertEq(alWeth.balanceOf(bob), 0, "all collateral taken");
        assertEq(pool.debtOf(bob, address(usdc)), 0, "remainder written off");
    }

    // ------------------------------------------------------------------ deficit

    /// Crash so the collateral can't cover the debt: uncovered bad debt lands in `deficit`.
    function _createBadDebt() internal returns (uint256 debtBefore) {
        _supply(bob, weth, 1e18);
        _borrow(bob, usdc, 1500e6);
        _setPrice(wethFeed, 1000e8); // $1000 collateral vs $1500 debt
        debtBefore = pool.debtOf(bob, address(usdc));
        usdc.mint(carol, 2000e6);
        vm.prank(carol);
        pool.liquidate(address(weth), address(usdc), bob, type(uint256).max);
    }

    function test_badDebtGoesToDeficitAfterReserves() public {
        uint256 debtBefore = _createBadDebt();
        LendingPool.MarketView memory m = pool.getMarket(address(usdc));
        assertEq(pool.debtOf(bob, address(usdc)), 0, "written off");
        // Collateral $1000 / 1.05 bonus repays ~$952.38; the rest is bad debt. Reserves were ~0.
        uint256 repaid = uint256(1000e6) * 10_000 / 10_500 + 1;
        assertApproxEqAbs(m.deficit, debtBefore - repaid, 2);
    }

    function test_coverDeficitRestoresSuppliers() public {
        _createBadDebt();
        LendingPool.MarketView memory before = pool.getMarket(address(usdc));
        uint256 deficit = before.deficit;
        address treasury = makeAddr("treasury");
        usdc.mint(treasury, deficit + 10e6);
        vm.startPrank(treasury);
        usdc.approve(address(pool), type(uint256).max);
        uint256 paid = pool.coverDeficit(address(usdc), type(uint256).max);
        vm.stopPrank();
        assertEq(paid, deficit, "never takes more than the deficit");
        LendingPool.MarketView memory afterCover = pool.getMarket(address(usdc));
        assertEq(afterCover.deficit, 0);
        assertEq(afterCover.totalSupplied, before.totalSupplied + deficit);
        assertGt(afterCover.exchangeRate, before.exchangeRate);

        vm.expectRevert(LendingPool.ZeroAmount.selector);
        pool.coverDeficit(address(usdc), 1);
    }

    function test_reservesAbsorbDeficitFirst() public {
        _createBadDebt();
        // Build reserves: borrow and let interest accrue for a year.
        address dave = makeAddr("dave");
        vm.prank(dave);
        weth.approve(address(pool), type(uint256).max);
        _supply(dave, weth, 20e18);
        _borrow(dave, usdc, 10_000e6);
        _skip(365 days);
        pool.accrueInterest(address(usdc));
        LendingPool.MarketView memory before = pool.getMarket(address(usdc));
        assertGt(before.reserves, 0);
        uint256 amount = before.reserves < before.deficit ? before.reserves : before.deficit;

        vm.prank(admin);
        configurator.absorbDeficitWithReserves(address(usdc), type(uint256).max);
        LendingPool.MarketView memory afterAbsorb = pool.getMarket(address(usdc));
        assertEq(afterAbsorb.reserves, before.reserves - amount);
        assertEq(afterAbsorb.deficit, before.deficit - amount);
        assertEq(afterAbsorb.totalSupplied, before.totalSupplied + amount, "value moves to suppliers");
        assertEq(afterAbsorb.cash, before.cash, "no tokens move");
    }
}
