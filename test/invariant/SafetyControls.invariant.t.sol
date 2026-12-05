// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {console} from "forge-std/console.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LendingPool} from "../../src/LendingPool.sol";
import {MockERC20} from "../../src/mocks/MockERC20.sol";
import {MockV3Aggregator} from "../../src/mocks/MockV3Aggregator.sol";
import {SafetyHandler} from "./SafetyHandler.sol";

/// @notice Stateful invariants for the production-safety controls: market freezes, liquidation dust and deficit
///         accounting, under random supply / borrow / repay / withdraw / crash / freeze / liquidate sequences.
contract SafetyControlsInvariantTest is StdInvariant, BaseTest {
    SafetyHandler internal handler;
    MockERC20[] internal tokenList;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        configurator.setDustThreshold(100e18);
        tokenList.push(usdc);
        tokenList.push(weth);
        tokenList.push(wbtc);
        MockV3Aggregator[] memory feedList = new MockV3Aggregator[](3);
        feedList[0] = usdcFeed;
        feedList[1] = wethFeed;
        feedList[2] = wbtcFeed;
        handler = new SafetyHandler(pool, configurator, guardian, tokenList, feedList);
        targetContract(address(handler));
    }

    /// Once a market is frozen, its debt principal (total scaled debt) can only go down or stay flat: no action
    /// can create new debt there. (Interest still accrues on what is owed, so debt in tokens can grow.)
    function invariant_frozenMarketDebtNeverIncreases() public view {
        assertFalse(handler.frozenDebtIncreased());
    }

    /// No supply or borrow ever succeeds on a frozen market.
    function invariant_frozenMarketRejectsNewRisk() public view {
        assertFalse(handler.frozenActionSucceeded());
    }

    /// Deficit = bad debt not covered by reserves, minus what has been paid back. Never more, never less.
    function invariant_deficitMatchesUncoveredBadDebt() public view {
        for (uint256 i; i < tokenList.length; ++i) {
            address a = address(tokenList[i]);
            assertEq(pool.getMarket(a).deficit, handler.ghostUncovered(a) - handler.ghostRepaidDeficit(a));
        }
    }

    /// No successful liquidation leaves debt, or collateral backing remaining debt, below half the dust threshold.
    function invariant_noDustLeftByLiquidations() public view {
        assertFalse(handler.dustLeft());
    }

    /// The pool always holds at least its booked cash, and reserves never exceed what the market has.
    function invariant_cashAndReservesBacked() public view {
        for (uint256 i; i < tokenList.length; ++i) {
            LendingPool.MarketView memory m = pool.getMarket(address(tokenList[i]));
            assertGe(tokenList[i].balanceOf(address(pool)), m.cash);
            assertLe(m.reserves, m.cash + m.totalDebt);
        }
    }

    /// Sanity check that the handler can reach the states the invariants are about: a liquidation, bad debt
    /// written off into the deficit, a deficit repayment and a freeze.
    function test_handlerReachesLiquidationBadDebtAndFreeze() public {
        handler.supply(0, 1, 10e18); // actor0: 10 WETH collateral
        handler.supply(1, 0, 1_000_000e6); // actor1: USDC liquidity
        handler.borrow(0, 0, 100); // actor0 borrows USDC at its limit
        handler.crash(0, 40); // WETH -60%: deep under water
        handler.liquidate(1, 0, 1, 0, 0); // actor1 repays everything it can
        assertEq(handler.liquidations(), 1);
        assertEq(handler.badDebtEvents(), 1);
        uint256 deficit = pool.getMarket(address(usdc)).deficit;
        assertGt(deficit, 0);
        assertEq(deficit, handler.ghostUncovered(address(usdc)));
        handler.coverDeficit(0, deficit / 2);
        handler.freeze(0, 0);
        handler.borrow(1, 0, 100);
        assertFalse(handler.frozenActionSucceeded());
        invariant_deficitMatchesUncoveredBadDebt();
        invariant_frozenMarketDebtNeverIncreases();
    }

    function invariant_callSummary() public view {
        console.log("freezes", handler.freezes());
        console.log("liquidations", handler.liquidations());
        console.log("bad debt events", handler.badDebtEvents());
    }
}
