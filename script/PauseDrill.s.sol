// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {PoolConfigurator} from "../src/PoolConfigurator.sol";
import {ChainlinkOracle} from "../src/oracle/ChainlinkOracle.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";
import {MockV3Aggregator} from "../src/mocks/MockV3Aggregator.sol";
import {IAggregatorV3} from "../src/interfaces/IAggregatorV3.sol";
import {VerifyDeployment} from "./VerifyDeployment.s.sol";

/// @title PauseDrill
/// @notice Incident drill for a local (Anvil) deployment with mock feeds. Runs as a simulation on a fork of the
///         chain (no --broadcast, nothing is changed on the real chain) and walks through docs/INCIDENT_RUNBOOK.md:
///         1. A borrower and a debt-free supplier have open positions.
///         2. Incident: the WETH secondary price source jumps 25% away from the primary (oracle failure or
///            manipulation). The pool blocks new borrows against WETH by itself.
///         3. Guardian response: freeze WETH and pause USDC borrowing.
///         4. Checks: new supply / borrow are blocked; repay, liquidation and the debt-free withdrawal still work.
///         Prints the wall-clock time of each phase and the total.
/// @dev Run after `npm run deploy:local`:
///      forge script script/PauseDrill.s.sol --rpc-url localhost
contract PauseDrill is Script {
    error DrillFailed(string step);

    struct Ctx {
        LendingPool pool;
        PoolConfigurator configurator;
        ChainlinkOracle oracle;
        address guardian;
        MockERC20 usdc;
        MockERC20 weth;
        address borrower;
        address supplier;
        address liquidator;
        address attacker;
    }

    function run() external {
        VerifyDeployment v = new VerifyDeployment();
        VerifyDeployment.Deployment memory d = v.load();
        drill(d);
    }

    function drill(VerifyDeployment.Deployment memory d) public returns (uint256 totalMs) {
        Ctx memory c = Ctx({
            pool: d.pool,
            configurator: d.configurator,
            oracle: d.oracle,
            guardian: d.guardian,
            usdc: MockERC20(d.usdc),
            weth: MockERC20(d.weth),
            borrower: makeAddr("drill-borrower"),
            supplier: makeAddr("drill-supplier"),
            liquidator: makeAddr("drill-liquidator"),
            attacker: makeAddr("drill-attacker")
        });
        uint256 t0 = vm.unixTime();

        _positions(c);
        uint256 t1 = vm.unixTime();
        console.log("[drill] 1. positions opened (ms):", t1 - t0);

        _incident(c);
        uint256 t2 = vm.unixTime();
        console.log("[drill] 2. oracle deviation detected, borrowing auto-blocked (ms):", t2 - t1);

        vm.startPrank(c.guardian);
        c.configurator.guardianFreeze(address(c.weth));
        c.configurator.guardianSetFlags(address(c.usdc), c.pool.FLAG_BORROW_PAUSED());
        vm.stopPrank();
        uint256 t3 = vm.unixTime();
        console.log("[drill] 3. guardian froze WETH and paused USDC borrows (ms):", t3 - t2);

        _checks(c);
        uint256 t4 = vm.unixTime();
        console.log("[drill] 4. repay, liquidate and debt-free withdraw verified (ms):", t4 - t3);

        totalMs = t4 - t0;
        console.log("[drill] PASSED. Detection to freeze (ms):", t3 - t1);
        console.log("[drill] Total (ms):", totalMs);
    }

    function _positions(Ctx memory c) internal {
        c.weth.mint(c.borrower, 10e18);
        c.usdc.mint(c.supplier, 50_000e6);
        vm.startPrank(c.borrower);
        c.weth.approve(address(c.pool), type(uint256).max);
        c.usdc.approve(address(c.pool), type(uint256).max);
        c.pool.supply(address(c.weth), 10e18, c.borrower);
        uint256 price = c.oracle.getPrice(address(c.weth));
        uint256 borrowAmount = 10 * price * 70 / 100 / 1e12; // 70% LTV in USDC (6 decimals)
        c.pool.borrow(address(c.usdc), borrowAmount);
        vm.stopPrank();
        vm.startPrank(c.supplier);
        c.usdc.approve(address(c.pool), type(uint256).max);
        c.pool.supply(address(c.usdc), 50_000e6, c.supplier);
        vm.stopPrank();
    }

    function _incident(Ctx memory c) internal {
        (IAggregatorV3 second,,,) = c.oracle.secondaryFeeds(address(c.weth));
        if (address(second) == address(0)) revert DrillFailed("WETH has no secondary feed");
        MockV3Aggregator s = MockV3Aggregator(address(second));
        s.updateAnswer(s.answer() * 125 / 100);
        if (!c.oracle.isPriceDeviated(address(c.weth))) revert DrillFailed("deviation not detected");

        // The attacker's WETH collateral is priced off a disputed feed: the pool refuses the borrow by itself.
        c.weth.mint(c.attacker, 1e18);
        vm.startPrank(c.attacker);
        c.weth.approve(address(c.pool), type(uint256).max);
        c.pool.supply(address(c.weth), 1e18, c.attacker);
        try c.pool.borrow(address(c.usdc), 100e6) {
            revert DrillFailed("borrow went through during deviation");
        } catch (bytes memory err) {
            if (bytes4(err) != LendingPool.PriceDeviation.selector) revert DrillFailed("unexpected borrow error");
        }
        vm.stopPrank();
    }

    function _checks(Ctx memory c) internal {
        // New risk is blocked.
        c.weth.mint(c.attacker, 1e18);
        vm.startPrank(c.attacker);
        try c.pool.supply(address(c.weth), 1e18, c.attacker) {
            revert DrillFailed("supply on frozen market");
        } catch {}
        vm.stopPrank();
        vm.prank(c.supplier);
        try c.pool.borrow(address(c.usdc), 1e6) {
            revert DrillFailed("borrow while paused");
        } catch {}

        // Repay works.
        vm.prank(c.borrower);
        c.pool.repay(address(c.usdc), 1000e6, c.borrower);

        // Price falls; liquidation of the borrower works on the frozen market.
        (IAggregatorV3 primary,,,,) = c.oracle.feeds(address(c.weth));
        MockV3Aggregator p = MockV3Aggregator(address(primary));
        int256 before = p.answer();
        p.updateAnswer(before * 80 / 100);
        if (c.pool.getUserAccountData(c.borrower).healthFactor >= 1e18) {
            revert DrillFailed("borrower not liquidatable");
        }
        uint256 debt = c.pool.debtOf(c.borrower, address(c.usdc));
        c.usdc.mint(c.liquidator, debt);
        vm.startPrank(c.liquidator);
        c.usdc.approve(address(c.pool), type(uint256).max);
        (uint256 repaid,) = c.pool.liquidate(address(c.weth), address(c.usdc), c.borrower, debt / 2);
        vm.stopPrank();
        if (repaid == 0) revert DrillFailed("liquidation repaid nothing");

        // Debt-free supplier can still leave.
        vm.prank(c.supplier);
        c.pool.withdraw(address(c.usdc), 10_000e6, c.supplier);
        console.log("[drill]    liquidation repaid (USDC, 6 dec):", repaid);
    }
}
